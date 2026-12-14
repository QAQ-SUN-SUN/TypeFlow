import Foundation
import Combine

public struct SyncedLexiconEntry: Codable, Identifiable, Equatable {
    public let id: String
    public let term: String
    public let pinyin: String
    public let weight: Int
    public let source: String
    public let note: String
    public let device_id: String?
    public let version: Int
    public let updated_at: Int?
}

private struct LexiconEntriesResponse: Codable {
    let version: Int
    let entries: [SyncedLexiconEntry]
    let count: Int
}

public enum HostSyncError: LocalizedError {
    case invalidHostURL
    case httpError(Int, String)

    public var errorDescription: String? {
        switch self {
        case .invalidHostURL:
            return "主机地址无效，请检查 http(s):// 地址格式"
        case .httpError(let code, let detail):
            return "同步请求失败 (HTTP \(code))：\(detail.prefix(120))"
        }
    }
}

@MainActor
public final class HostSyncClient: ObservableObject {
    public static let shared = HostSyncClient()

    @Published public private(set) var entries: [SyncedLexiconEntry] = []
    @Published public private(set) var lexiconVersion: Int = 0
    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var lastSyncStatus: String = "尚未同步"

    private let session: URLSession
    private let storage: LearningQueueStorage
    private let reranker: LocalCandidateReranker
    private var config: TypeFlowConfig
    private var scope: String
    private var backgroundTask: Task<Void, Never>?
    private var idleRedeployTask: Task<Void, Never>?
    private var pendingEvents = LearningEventQueue<[String: Any]>(capacity: 200)
    private var learningVersion: Int = 0
    private var lastTypingUptime: TimeInterval = 0
    private var flushScheduled = false
    private var flushInFlight = false
    private var nextAutomaticFlush: TimeInterval = 0
    private var versionDefaultsKey: String { "com.local.inputmethod.TypeFlow.lexicon.\(scope)" }
    private var learningVersionKey: String { "com.local.inputmethod.TypeFlow.bundle.\(scope)" }
    private var queueScope: String { scope + config.learningQueueID.uuidString }

    // Avoid publishing the computer name or linking installations across hosts.
    private var deviceID: String {
        let key = "com.local.inputmethod.TypeFlow.learningDevice.\(scope)"
        if let id = AppEnvironment.defaults.string(forKey: key) { return id }
        let id = "macos-" + UUID().uuidString.lowercased()
        AppEnvironment.defaults.set(id, forKey: key)
        return id
    }

    init(session: URLSession? = nil, config: TypeFlowConfig = ConfigStore.shared.config,
         storage: LearningQueueStorage = LearningQueueStorage(), reranker: LocalCandidateReranker = .shared) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        self.session = session ?? URLSession(configuration: cfg, delegate: HostRedirectPolicy(), delegateQueue: nil)
        self.config = config
        self.scope = config.learningScope
        self.storage = storage
        self.reranker = reranker
        reranker.configureExclusions(config.excludedLearningTerms)
        loadVersions()
        if config.enableLearningUpload {
            do {
                for event in try storage.load(scope: queueScope).suffix(200) {
                    if config.enableAIFeedback || event["type"] as? String != "ai_fix" { pendingEvents.append(event) }
                }
            } catch {
                lastSyncStatus = "无法解密待发队列"
            }
        } else {
            persistQueue()
        }
    }

    private func loadVersions() {
        lexiconVersion = AppEnvironment.defaults.integer(forKey: versionDefaultsKey)
        learningVersion = min(reranker.currentVersion, AppEnvironment.defaults.integer(forKey: learningVersionKey))
    }

    private func isCurrent(_ snapshot: TypeFlowConfig) -> Bool {
        snapshot.learningGeneration == config.learningGeneration && snapshot.hostServerURL == config.hostServerURL
            && snapshot.hostAccessToken == config.hostAccessToken && snapshot.sameLearningSettings(as: config)
    }

    func configure(_ next: TypeFlowConfig) {
        let hostChanged = scope != next.learningScope
        let discardPrevious = hostChanged || !next.enableLearningUpload || next.learningQueueID != config.learningQueueID
            || next.excludedLearningApps != config.excludedLearningApps || next.excludedLearningTerms != config.excludedLearningTerms
        if discardPrevious {
            pendingEvents = LearningEventQueue(capacity: 200)
        } else if !next.enableAIFeedback {
            pendingEvents.removeAll { $0["type"] as? String == "ai_fix" }
        }
        config = next
        reranker.configureExclusions(next.excludedLearningTerms)
        if hostChanged {
            scope = next.learningScope
            entries = []
            nextAutomaticFlush = 0
            reranker.selectScope(scope)
            if reranker === LocalCandidateReranker.shared {
                RimeEngine.shared.selectLearningScope(scope)
                scheduleIdleRedeploy()
            }
            loadVersions()
            lastSyncStatus = "尚未同步"
        }
        persistQueue(discardPrevious: discardPrevious)
    }

    private func persistQueue(discardPrevious: Bool = false) {
        do {
            try storage.save(pendingEvents.snapshot().events, scope: queueScope, discardPrevious: discardPrevious)
        } catch {
            lastSyncStatus = "无法安全保存待发队列，仅保留在内存"
        }
    }

    public func markTypingActivity() {
        lastTypingUptime = ProcessInfo.processInfo.systemUptime
    }

    private static func isPureCJK(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func isValidLearningTerm(_ text: String) -> Bool {
        if ShortLearning.word(text) { return true }
        return !isPureCJK(text) && MixedInputHelper.isValidPersonalTerm(text)
    }

    private static func validPrevContext(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var scalars: [UnicodeScalar] = []
        for scalar in trimmed.unicodeScalars.reversed() {
            if (0x4E00...0x9FFF).contains(scalar.value) {
                scalars.append(scalar)
                if scalars.count == 12 { break }
            } else {
                break
            }
        }
        guard (2...12).contains(scalars.count) else { return "" }
        return String(String.UnicodeScalarView(scalars.reversed()))
    }

    func recordCommit(
        code: String,
        text: String,
        rank: Int,
        top1: String = "",
        prevText: String,
        prevContext: String = "",
        bundleID: String?
    ) {
        guard let compact = ShortLearning.code(code), Self.isValidLearningTerm(text),
              config.permitsLearning([code, text, top1], context: prevContext.isEmpty ? prevText : prevContext, bundleID: bundleID),
              !reranker.isBlocked(code: compact, text: text) else { return }
        if !reranker.isPinned(code: compact, text: text) && MixedInputHelper.isShortASCIIGuarded(code: compact, text: text) {
            return
        }
        let prev = ShortLearning.word(prevText, limit: 6) && !reranker.isBlocked(text: prevText) ? prevText : ""
        let rawCtx = Self.validPrevContext(prevContext)
        let ctx = !rawCtx.isEmpty && !reranker.isBlocked(text: rawCtx) ? rawCtx : ""
        let cleanTop1 = Self.isValidLearningTerm(top1) ? top1 : ""
        let category = MacAppCategory.classify(bundleID)
        if config.enableLocalLearning {
            reranker.recordLocalCommit(
                code: compact,
                text: text,
                rank: rank,
                prevText: prev,
                top1: cleanTop1,
                prevContext: ctx,
                category: category
            )
        }
        var fields: [String: Any] = [
            "type": "commit",
            "code": compact,
            "text": text,
            "rank": max(1, rank),
            "top1": cleanTop1,
            "prev_text": prev
        ]
        if !ctx.isEmpty {
            fields["prev_context"] = ctx
        }
        enqueue(fields, bundleID: bundleID)
    }

    public func recordMisselect(
        code: String,
        wrongText: String,
        rightText: String,
        wrongRank: Int,
        rightRank: Int,
        prevText: String,
        bundleID: String
    ) {
        let bundleOpt: String? = bundleID.isEmpty ? nil : bundleID
        let cleanWrong = wrongText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRight = rightText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let compact = ShortLearning.code(code),
              !cleanWrong.isEmpty, !cleanRight.isEmpty, cleanWrong != cleanRight,
              Self.isValidLearningTerm(cleanWrong), Self.isValidLearningTerm(cleanRight),
              config.permitsLearning([code, cleanWrong, cleanRight], context: prevText, bundleID: bundleOpt),
              !LocalPrivacyRedactor.shouldDropEvent(fields: [code, cleanWrong, cleanRight], contextHint: prevText, bundleID: bundleOpt) else {
            return
        }
        let prev = ShortLearning.word(prevText, limit: 6) && !reranker.isBlocked(text: prevText) ? prevText : ""
        if config.enableLocalLearning {
            reranker.recordLocalMisselect(
                code: compact,
                wrongText: cleanWrong,
                rightText: cleanRight,
                wrongRank: max(1, wrongRank),
                prevText: prev,
                category: MacAppCategory.classify(bundleOpt)
            )
        }
        enqueue([
            "type": "misselect",
            "code": compact,
            "wrong_text": cleanWrong,
            "right_text": cleanRight,
            "wrong_rank": max(1, wrongRank),
            "right_rank": max(1, rightRank),
            "prev_text": prev
        ], bundleID: bundleOpt)
    }

    public func sendControl(
        op: String,
        code: String = "",
        text: String = "",
        prevText: String = "",
        bundleID: String = "",
        completion: ((Bool) -> Void)? = nil
    ) {
        let cleanOp = op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanCode = ShortLearning.code(code) ?? ""
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleOpt: String? = bundleID.isEmpty ? nil : bundleID

        guard !cleanOp.isEmpty,
              !LocalPrivacyRedactor.shouldDropEvent(fields: [cleanCode, cleanText, cleanPrev], contextHint: cleanPrev, bundleID: bundleOpt) else {
            completion?(false)
            return
        }

        let queueableOps: Set<String> = ["pin", "unpin", "demote", "reset", "block_context", "block"]
        let enqueueFallback = { [weak self] in
            guard let self, queueableOps.contains(cleanOp) else { return }
            var event: [String: Any] = ["type": "explicit", "op": cleanOp]
            if !cleanCode.isEmpty { event["code"] = cleanCode }
            if !cleanText.isEmpty { event["text"] = cleanText }
            if !cleanPrev.isEmpty { event["prev_text"] = cleanPrev }
            self.enqueue(event, bundleID: bundleOpt)
        }

        let snapshot = config
        guard let base = HostEndpoint.base(snapshot.hostServerURL) else {
            enqueueFallback()
            completion?(false)
            return
        }

        let url = base.appendingPathComponent("v1/learning/control")
        var req = authorizedRequest(url: url, method: "POST", token: snapshot.hostAccessToken)
        let body: [String: Any] = [
            "op": cleanOp,
            "code": cleanCode,
            "text": cleanText,
            "prev_text": cleanPrev,
            "device_id": deviceID
        ]
        guard let encoded = try? JSONSerialization.data(withJSONObject: body) else {
            enqueueFallback()
            completion?(false)
            return
        }
        req.httpBody = encoded

        Task { @MainActor [weak self] in
            guard let self else {
                completion?(false)
                return
            }
            do {
                let (data, response) = try await self.session.data(for: req)
                if let http = response as? HTTPURLResponse,
                   (200...299).contains(http.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   json["ok"] as? Bool != false {
                    completion?(true)
                    return
                }
            } catch {
                // Network unreachable or offline: fall back to queuing explicit event
            }
            enqueueFallback()
            completion?(false)
        }
    }

    func recordRetype(abandonedCode: String, finalCode: String, finalText: String, prevText: String, bundleID: String?) {
        guard let wrong = ShortLearning.code(abandonedCode), let right = ShortLearning.code(finalCode),
              ShortLearning.typo(wrong, right), ShortLearning.word(finalText),
              config.permitsLearning([abandonedCode, finalCode, finalText], context: prevText, bundleID: bundleID),
              !reranker.isBlocked(code: wrong, text: finalText), !reranker.isBlocked(code: right, text: finalText) else { return }
        if config.enableLocalLearning {
            reranker.recordLocalCommit(code: wrong, text: finalText, rank: 2, prevText: "")
        }
        enqueue(["type": "retype", "abandoned_code": wrong, "final_code": right, "final_text": finalText], bundleID: bundleID)
    }

    func recordTrimCommit(originalCode: String, originalText: String, keptText: String, deletedCount: Int,
                          prevText: String, bundleID: String?, keepLast: Bool = false) {
        guard ShortLearning.code(originalCode) != nil, ShortLearning.word(originalText), ShortLearning.word(keptText),
              deletedCount > 0, deletedCount == originalText.count - keptText.count,
              keepLast ? originalText.hasSuffix(keptText) : originalText.hasPrefix(keptText),
              config.permitsLearning([originalCode, originalText, keptText], context: prevText, bundleID: bundleID),
              !reranker.isBlocked(code: originalCode, text: originalText), !reranker.isBlocked(text: keptText) else { return }
        let prev = ShortLearning.word(prevText, limit: 6) ? prevText : ""
        guard let code = Self.inferTrimmedPinyin(
            fullCode: originalCode, totalChars: originalText.count, keptChars: keptText.count, keepLast: keepLast
        ), !reranker.isBlocked(code: code, text: keptText) else { return }
        if config.enableLocalLearning {
            reranker.recordLocalCommit(code: code, text: keptText, rank: 2, prevText: prev)
        }
        enqueue(["type": "trim_commit", "original_code": originalCode, "original_text": originalText,
                 "kept_text": keptText, "deleted_count": deletedCount, "edge": keepLast ? "last" : "first",
                 "prev_text": prev], bundleID: bundleID)
    }

    func syncLocalDeletion(text: String, bundleID: String?) async {
        if ShortLearning.word(text), config.permitsLearning([text], bundleID: bundleID) {
            enqueue(["type": "delete_entry", "text": text], bundleID: bundleID)
        }
        entries.removeAll { reranker.isBlocked(code: $0.pinyin, text: $0.term) }
        let dictionaryChanged = try? await Task.detached(priority: .utility) {
            try RimeEngine.shared.removeDeletedUserDictionaryEntries()
        }.value
        if dictionaryChanged == true { scheduleIdleRedeploy() }
        if config.enableAutoLexiconSync {
            await syncNow(config: config, silent: true)
        } else if config.enableLearningUpload {
            await flushLearningEvents(config: config)
        }
    }

    private static let pinyinInitials: [String] = ["zh", "ch", "sh", "b", "p", "m", "f", "d", "t", "n", "l", "g", "k", "h", "j", "q", "x", "r", "z", "c", "s", "y", "w"]
    private static let pinyinFinals: Set<String> = [
        "a", "o", "e", "i", "u", "v", "ai", "ei", "ui", "ao", "ou", "iu", "ie", "ve", "ue", "er",
        "an", "en", "in", "un", "vn", "ang", "eng", "ing", "ong",
        "ia", "iao", "ian", "iang", "iong", "ua", "uo", "uai", "uan", "uang", "van"
    ]

    private static func inferTrimmedPinyin(fullCode: String, totalChars: Int, keptChars: Int, keepLast: Bool) -> String? {
        guard totalChars > keptChars, keptChars > 0 else { return nil }
        let tokens = fullCode.lowercased().split { $0 == " " || $0 == "'" }.map(String.init)
        if tokens.count == totalChars && tokens.allSatisfy(isValidSyllable) {
            return keepLast ? tokens.suffix(keptChars).joined() : tokens.prefix(keptChars).joined()
        }
        let clean = fullCode.lowercased().filter { $0 >= "a" && $0 <= "z" }
        guard !clean.isEmpty else { return nil }

        // Greedy syllable segmentation
        var syllables: [String] = []
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let rem = String(clean[idx...])
            var matched: String? = nil
            // Try longest valid syllable (max 6 chars)
            let maxLen = min(6, rem.count)
            for len in stride(from: maxLen, through: 1, by: -1) {
                let candidate = String(rem.prefix(len))
                if isValidSyllable(candidate) {
                    matched = candidate
                    break
                }
            }
            if let m = matched {
                syllables.append(m)
                idx = clean.index(idx, offsetBy: m.count)
            } else {
                return nil
            }
        }
        guard syllables.count == totalChars else { return nil }
        return keepLast ? syllables.suffix(keptChars).joined() : syllables.prefix(keptChars).joined()
    }

    private static func isValidSyllable(_ s: String) -> Bool {
        if pinyinFinals.contains(s) { return true }
        for ini in pinyinInitials where s.hasPrefix(ini) {
            let fin = String(s.dropFirst(ini.count))
            if pinyinFinals.contains(fin) { return true }
        }
        return false
    }

    private func enqueue(_ fields: [String: Any], bundleID: String?) {
        guard config.enableLearningUpload, HostEndpoint.base(config.hostServerURL) != nil else { return }
        var event = fields
        event["event_id"] = UUID().uuidString.lowercased()
        event["ts"] = Int(Date().timeIntervalSince1970)
        event["device"] = deviceID
        event["app_category"] = MacAppCategory.classify(bundleID)
        pendingEvents.append(event)
        persistQueue()
        if pendingEvents.count >= 15 && !flushScheduled && !flushInFlight && ProcessInfo.processInfo.systemUptime >= nextAutomaticFlush {
            flushScheduled = true
            Task { [weak self] in
                guard let self else { return }
                flushScheduled = false
                await flushLearningEvents(config: config)
            }
        }
    }

    public func flushLearningEvents(config: TypeFlowConfig) async {
        guard !flushInFlight, pendingEvents.count > 0, config.enableLearningUpload, isCurrent(config),
              let base = HostEndpoint.base(config.hostServerURL) else { return }
        nextAutomaticFlush = ProcessInfo.processInfo.systemUptime + 5
        flushInFlight = true
        defer { flushInFlight = false }
        let batch = pendingEvents.snapshot().events
        let url = base.appendingPathComponent("v1/learning/events")
        var req = authorizedRequest(url: url, method: "POST", token: config.hostAccessToken)
        let payload: [String: Any] = ["device_id": deviceID, "events": batch]
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, response) = try await session.data(for: req)
            guard isCurrent(config), let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ok"] as? Bool != false else { return }
            let ids = Set(batch.compactMap { $0["event_id"] as? String })
            // The POST version is not a download cursor. Advance since only after applying a bundle.
            if let acknowledged = json["acked_ids"] as? [String] {
                acknowledge(ids.intersection(acknowledged))
            } else if json["acked_ids"] == nil, json["ok"] as? Bool == true {
                // Legacy hosts acknowledge a whole successful batch and may need a separate deletion.
                let deletes = batch.filter { $0["type"] as? String == "delete_entry" }
                if json["supports_delete_entry"] as? Bool == true {
                    acknowledge(ids)
                } else {
                    acknowledge(ids.subtracting(deletes.compactMap { $0["event_id"] as? String }))
                    for event in deletes {
                        guard isCurrent(config), let term = event["text"] as? String, let id = event["event_id"] as? String else { return }
                        var parts = URLComponents(url: base.appendingPathComponent("v1/learning/item"), resolvingAgainstBaseURL: false)
                        parts?.queryItems = [URLQueryItem(name: "text", value: term)]
                        guard let url = parts?.url else { continue }
                        let request = authorizedRequest(url: url, method: "DELETE", token: config.hostAccessToken)
                        let (_, reply) = try await session.data(for: request)
                        if isCurrent(config), (reply as? HTTPURLResponse)?.statusCode == 200 { acknowledge([id]) }
                    }
                }
            }
            if pendingEvents.count == 0 { nextAutomaticFlush = 0 }
        } catch {
            // Retry with exactly the same IDs, including after a restart.
        }
    }

    private func acknowledge(_ ids: Set<String>) {
        pendingEvents.removeAll { ids.contains($0["event_id"] as? String ?? "") }
        persistQueue()
    }

    func scheduleIdleRedeploy() {
        idleRedeployTask?.cancel()
        idleRedeployTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let idle = ProcessInfo.processInfo.systemUptime - self.lastTypingUptime
                if idle >= 3.0 {
                    let deployed = await Task.detached(priority: .utility) {
                        RimeEngine.shared.redeploy(whenIdle: true)
                    }.value
                    if deployed || !RimeEngine.shared.isAvailable { return }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    public func startBackgroundSyncLoop() {
        guard backgroundTask == nil else { return }
        backgroundTask = Task { [weak self] in
            // Initial delayed sync after launch
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            while !Task.isCancelled {
                let config = ConfigStore.shared.config
                if config.useHostServer { try? await self?.fetchHostProfiles(config: config) }
                if config.enableLearningUpload && !config.enableAutoLexiconSync {
                    await self?.flushLearningEvents(config: config)
                }
                if config.enableAutoLexiconSync {
                    await self?.syncNow(config: config, silent: true)
                }
                try? await Task.sleep(nanoseconds: 300_000_000_000) // Every 5 minutes
            }
        }
    }

    public func syncNow(config: TypeFlowConfig, silent: Bool = false) async {
        guard isCurrent(config), !isSyncing else { return }
        guard let base = HostEndpoint.base(config.hostServerURL) else {
            if !silent { lastSyncStatus = HostSyncError.invalidHostURL.localizedDescription }
            return
        }

        isSyncing = true
        defer { isSyncing = false }

        do {
            await flushLearningEvents(config: config)

            guard isCurrent(config) else { return }
            // Prefer new unified /v1/learning/bundle endpoint; fallback gracefully to /v1/lexicon/sync
            let bundleSynced = await syncLearningBundleIfSupported(base: base, config: config)
            guard isCurrent(config) else { return }
            if !bundleSynced {
                let rimeURL = base.appendingPathComponent("v1/lexicon/sync")
                var comps = URLComponents(url: rimeURL, resolvingAgainstBaseURL: false)
                comps?.queryItems = [URLQueryItem(name: "format", value: "rime")]
                guard let finalURL = comps?.url else { throw HostSyncError.invalidHostURL }

                let req = authorizedRequest(url: finalURL, method: "GET", token: config.hostAccessToken)
                let (data, response) = try await session.data(for: req)
                guard isCurrent(config) else { return }
                guard let http = response as? HTTPURLResponse else {
                    throw HostSyncError.httpError(0, "无响应")
                }
                guard (200...299).contains(http.statusCode) else {
                    let body = String(data: data, encoding: .utf8) ?? ""
                    throw HostSyncError.httpError(http.statusCode, body)
                }

                let remoteVer = Int(http.value(forHTTPHeaderField: "X-TypeFlow-Lexicon-Version") ?? "0") ?? 0
                let yaml = String(data: data, encoding: .utf8) ?? ""

                if !yaml.isEmpty && (remoteVer > lexiconVersion || remoteVer == 0) {
                    try await Task.detached(priority: .utility) {
                        try RimeEngine.shared.writeUserLearningFiles(userDictYAML: yaml, typoPatchYAML: nil, scope: config.learningScope)
                    }.value
                    guard isCurrent(config) else { return }
                    scheduleIdleRedeploy()
                    lexiconVersion = remoteVer
                    AppEnvironment.defaults.set(remoteVer, forKey: versionDefaultsKey)
                }
            }

            guard isCurrent(config) else { return }
            try await fetchEntries(config: config)
            guard isCurrent(config) else { return }
            let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            lastSyncStatus = "已同步（词库 v\(lexiconVersion) / 学习 v\(learningVersion)，\(timeStr)）"
        } catch {
            if !silent {
                lastSyncStatus = error.localizedDescription
            }
        }
    }

    private func syncLearningBundleIfSupported(base: URL, config: TypeFlowConfig) async -> Bool {
        let bundleURL = base.appendingPathComponent("v1/learning/bundle")
        var comps = URLComponents(url: bundleURL, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "since", value: "\(learningVersion)")]
        guard let finalURL = comps?.url else { return false }

        let req = authorizedRequest(url: finalURL, method: "GET", token: config.hostAccessToken)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse else {
            return false
        }
        guard isCurrent(config) else { return false }
        if http.statusCode == 304 {
            return true
        }
        guard (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }

        guard let remoteVer = json["bundle_version"] as? Int ?? json["version"] as? Int,
              remoteVer >= learningVersion else { return false }
        if json["not_modified"] as? Bool == true { return true }
        let unigrams = json["unigram_boost"] as? [String: [[Any]]] ?? [:]
        let bigrams = json["context_bigrams"] as? [String: [[Any]]] ?? [:]
        let tombstones = (json["tombstones"] as? [[String: Any]])?.reduce(into: [String: Int]()) { result, item in
            if let id = item["id"] as? String, let deletedAt = item["deleted_at"] as? Int {
                result[id] = max(result[id] ?? 0, deletedAt)
            }
        }
        let pinnedUnigrams = json["pinned_unigrams"] as? [String: String]
        let speculativeUnigrams = json["speculative_unigrams"] as? [String: [String]]
        let demotedUnigrams = json["demoted_unigrams"] as? [String: [[Any]]]
        let resetStamps: [String: Int]? = (json["reset_stamps"] as? [String: Any])?.reduce(into: [String: Int]()) { acc, pair in
            if let num = pair.value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                acc[pair.key] = num.intValue
            }
        }
        let shortTermUnigrams = json["short_term_unigrams"] as? [String: [[Any]]]
        let contextNgrams = json["context_ngrams"] as? [String: [[Any]]]
        let sceneUnigrams = json["scene_unigrams"] as? [String: [String: [[Any]]]]
        let mixedTerms = json["mixed_terms"] as? [String: [[Any]]]

        reranker.applySyncedBundle(
            version: remoteVer,
            unigramBoost: unigrams,
            contextBigrams: bigrams,
            tombstones: tombstones,
            legacyDeletedIDs: json["deleted_ids"] as? [String],
            pinnedUnigrams: pinnedUnigrams,
            speculativeUnigrams: speculativeUnigrams,
            demotedUnigrams: demotedUnigrams,
            resetStamps: resetStamps,
            shortTermUnigrams: shortTermUnigrams,
            contextNgrams: contextNgrams,
            sceneUnigrams: sceneUnigrams,
            mixedTerms: mixedTerms
        )

        let dictYAML = json["rime_user_dict_yaml"] as? String
        let typoYAML = json["rime_typo_custom_yaml"] as? String
        if (dictYAML != nil || typoYAML != nil) && (remoteVer > learningVersion || remoteVer == 0) {
            do {
                try await Task.detached(priority: .utility) {
                    try RimeEngine.shared.writeUserLearningFiles(userDictYAML: dictYAML, typoPatchYAML: typoYAML, scope: config.learningScope)
                }.value
            } catch {
                return false
            }
            scheduleIdleRedeploy()
        }

        guard isCurrent(config) else { return false }
        learningVersion = remoteVer
        AppEnvironment.defaults.set(remoteVer, forKey: learningVersionKey)
        return true
    }

    public func fetchHostProfiles(config: TypeFlowConfig) async throws {
        guard let base = HostEndpoint.base(config.hostServerURL) else { throw HostSyncError.invalidHostURL }
        let request = authorizedRequest(url: base.appendingPathComponent("v1/profiles"), method: "GET", token: config.hostAccessToken)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw HostSyncError.httpError((response as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        let profiles = try JSONDecoder().decode(HostProfileList.self, from: data).profiles.filter { !$0.id.isEmpty && $0.configured }
        let store = ConfigStore.shared
        guard store.config.hostServerURL == config.hostServerURL, store.config.hostAccessToken == config.hostAccessToken else { return }
        store.config.cachedHostProfiles = profiles
        if !profiles.contains(where: { $0.id == store.config.hostProfileID }) { store.config.hostProfileID = "" }
    }

    func sendFeedback(result: LLMStreamResult, original: String, index: Int,
                      reverted: Bool, committedAt: TimeInterval, bundleID: String?, config: TypeFlowConfig) async {
        let candidates = result.candidates
        guard isCurrent(config), config.enableAIFeedback, let id = result.requestID, !id.isEmpty, let clock = result.timing,
              candidates.indices.contains(index), let first = candidates.first,
              (ShortLearning.code(original) != nil || ShortLearning.word(original)),
              ShortLearning.word(first), ShortLearning.word(candidates[index]),
              config.permitsLearning([original] + candidates, context: original, bundleID: bundleID),
              let base = HostEndpoint.base(config.hostServerURL) else { return }
        let accepted = reverted ? original : candidates[index]
        if !reverted, index > 0, first != accepted, let code = ShortLearning.code(original),
           accepted.count >= 2,
           !reranker.isBlocked(code: code, text: accepted) {
            enqueue(["type": "ai_fix", "raw_code": code, "accepted": accepted, "rejected": first,
                     "outcome": "accepted_other"], bundleID: bundleID)
        }
        let body: [String: Any] = [
            "request_id": id, "outcome": reverted ? "reverted" : (index == 0 ? "accepted_first" : "accepted_other"),
            "selected_index": index, "original": original, "accepted": accepted,
            "rejected": reverted ? candidates[index] : (index == 0 ? "" : first),
            "timing": clock.payload(committedAt: committedAt)
        ]
        var request = authorizedRequest(url: base.appendingPathComponent("v1/feedback"), method: "POST", token: config.hostAccessToken)
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await session.data(for: request)
    }

    public func fetchEntries(config: TypeFlowConfig) async throws {
        guard let base = HostEndpoint.base(config.hostServerURL) else {
            throw HostSyncError.invalidHostURL
        }
        let url = base.appendingPathComponent("v1/lexicon/entries")
        let req = authorizedRequest(url: url, method: "GET", token: config.hostAccessToken)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw HostSyncError.httpError(0, "无响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw HostSyncError.httpError(http.statusCode, body)
        }
        let decoded = try JSONDecoder().decode(LexiconEntriesResponse.self, from: data)
        guard isCurrent(config) else { return }
        self.entries = decoded.entries.filter {
            !reranker.isBlocked(code: $0.pinyin, text: $0.term)
        }
        self.lexiconVersion = decoded.version
    }

    public func pushTerm(
        term: String,
        pinyin: String,
        weight: Int = 300,
        source: String = "pinned",
        note: String = "",
        config: TypeFlowConfig
    ) async throws {
        guard let base = HostEndpoint.base(config.hostServerURL) else {
            throw HostSyncError.invalidHostURL
        }
        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [term, pinyin, note]) else { throw LLMError.sensitiveInput }
        let url = base.appendingPathComponent("v1/lexicon/sync")
        var req = authorizedRequest(url: url, method: "POST", token: config.hostAccessToken)
        let payload: [String: Any] = [
            "device_id": deviceID,
            "base_version": lexiconVersion,
            "upserts": [
                [
                    "term": term,
                    "pinyin": pinyin,
                    "weight": weight,
                    "source": source,
                    "note": note
                ]
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8) ?? ""
            throw HostSyncError.httpError(code, body)
        }
        await syncNow(config: config)
    }

    private func authorizedRequest(url: URL, method: String, token: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("macos-imk", forHTTPHeaderField: "X-TypeFlow-Client")
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty {
            req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        }
        return req
    }
}
