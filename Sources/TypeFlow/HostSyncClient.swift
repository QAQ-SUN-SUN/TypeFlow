import Foundation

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
    private let versionDefaultsKey = "com.local.inputmethod.TypeFlow.lexiconVersion.v1"
    private let learningVersionKey = "com.local.inputmethod.TypeFlow.learningVersion.v2"
    private var backgroundTask: Task<Void, Never>?
    private var idleRedeployTask: Task<Void, Never>?
    private var pendingEvents: [[String: Any]] = []
    private var flushingLearning = false
    private var learningVersion: Int = 0
    private var lastTypingUptime: TimeInterval = 0
    private let maxPendingEvents = 200

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        self.session = URLSession(configuration: cfg)
        self.lexiconVersion = UserDefaults.standard.integer(forKey: versionDefaultsKey)
        self.learningVersion = UserDefaults.standard.integer(forKey: learningVersionKey)
    }

    public func markTypingActivity() {
        lastTypingUptime = ProcessInfo.processInfo.systemUptime
    }

    public func recordCommit(
        code: String,
        text: String,
        rank: Int,
        top1: String,
        prevText: String,
        bundleID: String?
    ) {
        if LocalPrivacyRedactor.shouldDropEvent(
            fields: [code, text, top1, prevText],
            contextHint: prevText,
            bundleID: bundleID
        ) {
            return
        }
        LocalCandidateReranker.shared.recordLocalCommit(code: code, text: text, rank: rank, prevText: prevText)
        let ev: [String: Any] = [
            "type": "commit",
            "ts": Int(Date().timeIntervalSince1970),
            "device": "macos-\(Host.current().localizedName ?? "mac")",
            "code": code,
            "text": text,
            "rank": rank,
            "top1": top1,
            "prev_text": prevText
        ]
        enqueueLearningEvent(ev)
    }

    public func recordRetype(
        abandonedCode: String,
        finalCode: String,
        finalText: String,
        prevText: String,
        bundleID: String?
    ) {
        if LocalPrivacyRedactor.shouldDropEvent(
            fields: [abandonedCode, finalCode, finalText, prevText],
            contextHint: prevText,
            bundleID: bundleID
        ) {
            return
        }
        let ev: [String: Any] = [
            "type": "retype",
            "ts": Int(Date().timeIntervalSince1970),
            "device": "macos-\(Host.current().localizedName ?? "mac")",
            "abandoned_code": abandonedCode,
            "final_code": finalCode,
            "final_text": finalText
        ]
        enqueueLearningEvent(ev)
    }

    public func recordAIFix(
        rawCode: String,
        rejected: String,
        accepted: String,
        bundleID: String?
    ) {
        if LocalPrivacyRedactor.shouldDropEvent(
            fields: [rawCode, rejected, accepted],
            contextHint: rawCode,
            bundleID: bundleID
        ) {
            return
        }
        let ev: [String: Any] = [
            "type": "ai_fix",
            "ts": Int(Date().timeIntervalSince1970),
            "device": "macos-\(Host.current().localizedName ?? "mac")",
            "raw_code": rawCode,
            "rejected": rejected,
            "accepted": accepted
        ]
        enqueueLearningEvent(ev)
    }

    /// Records a character kept by the bracket shortcut or by trimming a committed word.
    public func recordTrimCommit(
        originalCode: String,
        originalText: String,
        keptText: String,
        deletedCount: Int,
        prevText: String,
        bundleID: String?,
        keepLast: Bool = false
    ) {
        if LocalPrivacyRedactor.shouldDropEvent(
            fields: [originalCode, originalText, keptText, prevText],
            contextHint: prevText,
            bundleID: bundleID
        ) {
            return
        }
        if let keptCode = Self.inferTrimmedPinyin(
            fullCode: originalCode, totalChars: originalText.count, keptChars: keptText.count, keepLast: keepLast
        ) {
            LocalCandidateReranker.shared.recordLocalCommit(
                code: keptCode,
                text: keptText,
                rank: 2,
                prevText: prevText
            )
        }
        let ev: [String: Any] = [
            "type": "trim_commit",
            "ts": Int(Date().timeIntervalSince1970),
            "device": "macos-\(Host.current().localizedName ?? "mac")",
            "original_code": originalCode,
            "original_text": originalText,
            "kept_text": keptText,
            "deleted_count": deletedCount,
            "edge": keepLast ? "last" : "first",
            "prev_text": prevText
        ]
        enqueueLearningEvent(ev)
    }

    func recordMultiRetype(drafts: [RetypeDraft], final: RetypeDraft, prevText: String, bundleID: String?) {
        let fields = [final.text, final.code, prevText] + drafts.flatMap { [$0.text, $0.code] }
        guard drafts.count >= 2,
              !LocalPrivacyRedactor.shouldDropEvent(fields: fields, contextHint: prevText, bundleID: bundleID) else {
            return
        }
        enqueueLearningEvent([
            "type": "multi_retype",
            "ts": Int(Date().timeIntervalSince1970),
            "prev_text": prevText,
            "drafts": drafts.map { ["text": $0.text, "code": $0.code] },
            "final_text": final.text,
            "final_code": final.code
        ])
    }

    func syncLocalDeletion() async {
        entries.removeAll { LocalCandidateReranker.shared.isBlocked(code: $0.pinyin, text: $0.term) }
        let dictionaryChanged = try? await Task.detached(priority: .utility) {
            try RimeEngine.shared.removeDeletedUserDictionaryEntries()
        }.value
        if dictionaryChanged == true {
            scheduleIdleRedeploy()
        }
        let config = ConfigStore.shared.config
        if config.enableAutoLexiconSync {
            await syncNow(config: config, silent: true)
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

    private func enqueueLearningEvent(_ event: [String: Any]) {
        if pendingEvents.count >= maxPendingEvents {
            pendingEvents.removeFirst(pendingEvents.count - maxPendingEvents + 1)
        }
        pendingEvents.append(event)
        if pendingEvents.count >= 15 {
            let cfg = ConfigStore.shared.config
            Task { [weak self] in
                await self?.flushLearningEvents(config: cfg)
            }
        }
    }

    public func flushLearningEvents(config: TypeFlowConfig) async {
        let reranker = LocalCandidateReranker.shared
        let deletions = reranker.pendingTermDeletions()
        guard !flushingLearning, !pendingEvents.isEmpty || !deletions.isEmpty,
              config.enableAutoLexiconSync,
              let base = normalizedBaseURL(from: config.hostServerURL) else {
            return
        }
        flushingLearning = true
        defer { flushingLearning = false }
        let batch = pendingEvents
        pendingEvents.removeAll()
        let deleteEvents: [[String: Any]] = deletions.map { term, timestamp in
            ["type": "delete_entry", "text": term, "ts": timestamp]
        }

        let url = base.appendingPathComponent("v1/learning/events")
        var req = authorizedRequest(url: url, method: "POST", token: config.hostAccessToken)
        let payload: [String: Any] = [
            "device_id": "macos-\(Host.current().localizedName ?? "mac")",
            "events": deleteEvents + batch
        ]
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw HostSyncError.httpError((response as? HTTPURLResponse)?.statusCode ?? 0, "")
            }
            if !deletions.isEmpty,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["supports_delete_entry"] as? Bool == true {
                reranker.acknowledgeDeletions(deletions)
            }
        } catch {
            if pendingEvents.count + batch.count <= maxPendingEvents {
                pendingEvents.insert(contentsOf: batch, at: 0)
            }
        }
    }

    private func scheduleIdleRedeploy() {
        idleRedeployTask?.cancel()
        idleRedeployTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let idle = ProcessInfo.processInfo.systemUptime - self.lastTypingUptime
                if idle >= 3.0 {
                    await Task.detached(priority: .utility) {
                        _ = RimeEngine.shared.redeploy()
                    }.value
                    return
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
                if config.enableAutoLexiconSync && !config.hostServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await self?.syncNow(config: config, silent: true)
                }
                try? await Task.sleep(nanoseconds: 300_000_000_000) // Every 5 minutes
            }
        }
    }

    public func syncNow(config: TypeFlowConfig, silent: Bool = false) async {
        guard !isSyncing else { return }
        guard let base = normalizedBaseURL(from: config.hostServerURL) else {
            if !silent { lastSyncStatus = HostSyncError.invalidHostURL.localizedDescription }
            return
        }

        isSyncing = true
        defer { isSyncing = false }

        do {
            await flushLearningEvents(config: config)

            // Prefer new unified /v1/learning/bundle endpoint; fallback gracefully to /v1/lexicon/sync
            let bundleSynced = await syncLearningBundleIfSupported(base: base, config: config)
            if !bundleSynced {
                let rimeURL = base.appendingPathComponent("v1/lexicon/sync")
                var comps = URLComponents(url: rimeURL, resolvingAgainstBaseURL: false)
                comps?.queryItems = [URLQueryItem(name: "format", value: "rime")]
                guard let finalURL = comps?.url else { throw HostSyncError.invalidHostURL }

                let req = authorizedRequest(url: finalURL, method: "GET", token: config.hostAccessToken)
                let (data, response) = try await session.data(for: req)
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
                        try RimeEngine.shared.writeUserLearningFiles(userDictYAML: yaml, typoPatchYAML: nil)
                    }.value
                    scheduleIdleRedeploy()
                    lexiconVersion = remoteVer
                    UserDefaults.standard.set(remoteVer, forKey: versionDefaultsKey)
                }
            }

            try await fetchEntries(config: config)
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
        if http.statusCode == 304 {
            return true
        }
        guard (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }

        let remoteVer = json["version"] as? Int ?? learningVersion
        let unigrams = json["unigram_boost"] as? [String: [[Any]]] ?? [:]
        let bigrams = json["context_bigrams"] as? [String: [[Any]]] ?? [:]
        let tombstones = (json["tombstones"] as? [[String: Any]])?.reduce(into: [String: Int]()) { result, item in
            if let id = item["id"] as? String, let deletedAt = item["deleted_at"] as? Int {
                result[id] = max(result[id] ?? 0, deletedAt)
            }
        }
        LocalCandidateReranker.shared.applySyncedBundle(
            version: remoteVer,
            unigramBoost: unigrams,
            contextBigrams: bigrams,
            tombstones: tombstones
        )

        let dictYAML = json["rime_user_dict_yaml"] as? String
        let typoYAML = json["rime_typo_custom_yaml"] as? String
        if (dictYAML != nil || typoYAML != nil) && (remoteVer > learningVersion || remoteVer == 0) {
            do {
                try await Task.detached(priority: .utility) {
                    try RimeEngine.shared.writeUserLearningFiles(userDictYAML: dictYAML, typoPatchYAML: typoYAML)
                }.value
            } catch {
                return false
            }
            scheduleIdleRedeploy()
        }

        learningVersion = remoteVer
        UserDefaults.standard.set(remoteVer, forKey: learningVersionKey)
        return true
    }

    public func fetchEntries(config: TypeFlowConfig) async throws {
        guard let base = normalizedBaseURL(from: config.hostServerURL) else {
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
        self.entries = decoded.entries.filter {
            !LocalCandidateReranker.shared.isBlocked(code: $0.pinyin, text: $0.term)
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
        guard let base = normalizedBaseURL(from: config.hostServerURL) else {
            throw HostSyncError.invalidHostURL
        }
        let url = base.appendingPathComponent("v1/lexicon/sync")
        var req = authorizedRequest(url: url, method: "POST", token: config.hostAccessToken)
        let payload: [String: Any] = [
            "device_id": "macos-\(Host.current().localizedName ?? "mac")",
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

    public func deleteEntry(id: String, config: TypeFlowConfig) async throws {
        guard let base = normalizedBaseURL(from: config.hostServerURL) else {
            throw HostSyncError.invalidHostURL
        }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let url = base.appendingPathComponent("v1/lexicon/entries/\(encoded)")
        let req = authorizedRequest(url: url, method: "DELETE", token: config.hostAccessToken)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8) ?? ""
            throw HostSyncError.httpError(code, body)
        }
        entries.removeAll(where: { $0.id == id })
        await syncNow(config: config)
    }

    private func normalizedBaseURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let scheme = url.scheme,
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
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
