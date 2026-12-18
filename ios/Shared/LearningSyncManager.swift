import Foundation

public enum LearningSection: String, CaseIterable, Identifiable {
    case word = "选词习惯"
    case context = "上下文搭配"
    case typo = "手滑纠错"
    case entry = "个人词库"
    case memory = "AI 记忆"
    case blocked = "屏蔽记录"
    case device = "同步设备"
    case metrics = "输入体验统计"

    public var id: String { rawValue }

    public var endpoint: String {
        switch self {
        case .memory: return "v1/memory"
        case .entry: return "v1/lexicon/entries"
        default: return "v1/learning/overview"
        }
    }
}

public struct LearningCenterRow: Identifiable {
    public let id = UUID()
    public let section: LearningSection
    public let text: String
    public let code: String
    public let previous: String
    public let source: String
    public let remoteID: String
    public let count: Int?
    public let score: Double?
    public let time: Date?
    public let pinned: Bool
    public let isDemoted: Bool

    public init(
        section: LearningSection,
        text: String,
        code: String,
        previous: String,
        source: String,
        remoteID: String,
        count: Int?,
        score: Double?,
        time: Date?,
        pinned: Bool = false,
        isDemoted: Bool = false
    ) {
        self.section = section
        self.text = text
        self.code = code
        self.previous = previous
        self.source = source
        self.remoteID = remoteID
        self.count = count
        self.score = score
        self.time = time
        self.pinned = pinned
        self.isDemoted = isDemoted
    }

    public var detail: String { previous.isEmpty ? code : "\(previous) → \(text)" }

    public var action: String? {
        switch section {
        case .device, .metrics: return nil
        case .blocked: return "解除屏蔽"
        case .memory: return remoteID.isEmpty ? nil : "删除记忆"
        default: return code.isEmpty ? "屏蔽整词" : "屏蔽此编码"
        }
    }

    public var canPin: Bool {
        section == .word || section == .entry || (section == .memory && source == "自动学习" && !remoteID.isEmpty)
    }

    public static func decode(_ data: Data, section: LearningSection) throws -> [LearningCenterRow] {
        if section == .metrics { return [] }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        let sections: [String: LearningSection] = [
            "word": .word, "demoted": .word, "context": .context, "typo": .typo, "blocked": .blocked
        ]
        let sources = [
            "commit_learned": "选词", "retype_learned": "重打", "trim_learned": "以词定字",
            "ai_learned": "AI 改选", "client_sync": "手动添加", "pinned": "手动置顶", "user": "手动添加",
            "demoted": "已降权", "misselect": "纠错降权"
        ]
        let keys: [String]
        switch section {
        case .entry: keys = ["entries"]
        case .memory: keys = ["pinned", "learned"]
        case .device: keys = ["devices"]
        default: keys = ["items"]
        }
        var rows: [LearningCenterRow] = []
        for key in keys {
            guard let values = root[key] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
            for item in values {
                func field(_ name: String) -> String { item[name] as? String ?? "" }
                let kind = field("kind")
                if key == "items" && sections[kind] != section { continue }
                let text = field(section == .device ? "id" : key == "items" ? "text" : "term")
                guard !text.isEmpty else { continue }
                let code = field(key == "items" ? "code" : "pinyin")
                let previous = field(section == .memory ? "wrong" : "previous")
                let timestamp = (item["expires_at"] ?? item["last_ts"] ?? item["last_used"] ?? item["updated_at"]) as? NSNumber
                let count = (item["count"] ?? item["hits"]) as? NSNumber
                let score = (item["score"] ?? item["weight"]) as? NSNumber
                let isDemoted = (kind == "demoted")
                let isPinned = (item["pinned"] as? Bool) ?? (key == "pinned" || field("source") == "pinned")
                var source = sources[field("source")] ?? field("source")
                switch key {
                case "pinned": source = "手动置顶"
                case "learned": source = "自动学习"
                case "devices": source = "最近上报"
                default: break
                }
                if isDemoted { source = "已降权" }
                if isPinned && section == .word { source = "已置顶" }
                if section == .blocked { source = code.isEmpty ? "整词" : "指定读音" }
                rows.append(Self(
                    section: section, text: text, code: code, previous: previous, source: source,
                    remoteID: field("id"), count: count?.intValue, score: score?.doubleValue,
                    time: timestamp.flatMap { $0.doubleValue > 0 ? Date(timeIntervalSince1970: $0.doubleValue) : nil },
                    pinned: isPinned,
                    isDemoted: isDemoted
                ))
            }
        }
        return rows.sorted { ($0.time ?? .distantPast) > ($1.time ?? .distantPast) }
    }
}

public struct LearningCenterAPI {
    public let config: TypeFlowConfig
    public let session: URLSession

    public init(config: TypeFlowConfig, session: URLSession) {
        self.config = config
        self.session = session
    }

    public func request(_ endpoint: String, method: String = "GET", fields: [String: String] = [:]) async throws -> Data {
        guard let base = HostEndpoint.base(config.hostURL),
              var parts = URLComponents(url: base.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false) else {
            throw HostClientError.invalidHostURL
        }
        if method == "DELETE" && !fields.isEmpty {
            parts.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw HostClientError.invalidHostURL }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("ios-app", forHTTPHeaderField: "X-TypeFlow-Client")
        let token = config.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if method == "POST" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(fields)
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else {
            throw HostClientError.httpError(
                code: http.statusCode,
                message: http.statusCode == 404 ? "请更新主机或刷新记录" : "请检查主机及访问令牌"
            )
        }
        return data
    }

    public func deleteAndBlock(_ entry: SyncedLexiconEntry) async throws {
        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [entry.term, entry.pinyin]) else {
            throw HostClientError.sensitiveInput
        }
        guard !entry.id.isEmpty, !entry.id.contains("/"), ![".", ".."].contains(entry.id) else {
            throw URLError(.badURL)
        }
        do {
            _ = try await request("v1/lexicon/entries/" + entry.id, method: "DELETE")
        } catch HostClientError.httpError(code: 404, message: _) {
            // Entry may already have been deleted by another device
        }
        let code = entry.pinyin.filter { $0 != " " && $0 != "'" }
        _ = try await request("v1/learning/item", method: "DELETE", fields: ["text": entry.term, "code": code])
    }

    public func change(_ row: LearningCenterRow, pin: Bool) async throws {
        if LocalPrivacyRedactor.shouldDropEvent(fields: [row.text, row.code]) {
            throw HostClientError.sensitiveInput
        }
        if pin && row.canPin {
            let fields = row.section == .memory
                ? ["promote_id": row.remoteID, "pinyin": row.code]
                : ["term": row.text, "pinyin": row.code]
            _ = try await request("v1/memory", method: "POST", fields: fields)
        } else if row.section == .blocked {
            _ = try await request("v1/learning/unblock", method: "POST", fields: ["text": row.text, "code": row.code])
        } else if row.section == .memory && !row.remoteID.isEmpty {
            _ = try await request("v1/memory/" + row.remoteID, method: "DELETE")
        } else if row.action != nil {
            let code = row.code.filter { $0 != " " && $0 != "'" }
            _ = try await request("v1/learning/item", method: "DELETE", fields: ["text": row.text, "code": code])
        }
    }

    public func control(
        op: String,
        code: String = "",
        text: String = "",
        prevText: String = "",
        deviceID: String = ""
    ) async throws {
        let cleanOp = op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanCode = code.lowercased().filter { $0 != " " && $0 != "'" }
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOp.isEmpty else { throw URLError(.badURL) }
        if LocalPrivacyRedactor.shouldDropEvent(fields: [cleanCode, cleanText, cleanPrev], contextHint: cleanPrev) {
            throw HostClientError.sensitiveInput
        }
        var fields: [String: String] = [
            "op": cleanOp,
            "code": cleanCode,
            "text": cleanText,
            "prev_text": cleanPrev
        ]
        if !deviceID.isEmpty {
            fields["device_id"] = deviceID
        }
        _ = try await request("v1/learning/control", method: "POST", fields: fields)
    }

    public func pin(code: String, text: String, deviceID: String = "") async throws {
        try await control(op: "pin", code: code, text: text, deviceID: deviceID)
    }

    public func unpin(code: String, text: String = "", deviceID: String = "") async throws {
        try await control(op: "unpin", code: code, text: text, deviceID: deviceID)
    }

    public func demote(code: String, text: String, deviceID: String = "") async throws {
        try await control(op: "demote", code: code, text: text, deviceID: deviceID)
    }

    public func reset(code: String = "", text: String, deviceID: String = "") async throws {
        try await control(op: "reset", code: code, text: text, deviceID: deviceID)
    }

    public func blockContext(prevText: String, text: String, deviceID: String = "") async throws {
        try await control(op: "block_context", text: text, prevText: prevText, deviceID: deviceID)
    }
}

private struct LexiconEntriesResponse: Codable {
    let version: Int
    let entries: [SyncedLexiconEntry]
    let count: Int
}

@MainActor
public final class LearningSyncManager: ObservableObject {
    public static let shared = LearningSyncManager()

    @Published public private(set) var entries: [SyncedLexiconEntry] = []
    @Published public private(set) var lexiconVersion: Int = 0
    @Published public private(set) var learningVersion: Int = 0
    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var lastSyncStatus: String = "尚未同步"

    private let session: URLSession
    private let store = LocalLearningStore.shared
    private var pendingEvents: [[String: Any]] = []
    private var flushInFlight = false
    private var scope: String
    private var nextAutomaticFlush: TimeInterval = 0

    private var versionKey: String { "com.typeflow.ios.lexicon.\(scope)" }
    private var learningVersionKey: String { "com.typeflow.ios.bundle.\(scope)" }
    private var queueURL: URL {
        ConfigStore.shared.sharedDataDirectory.appendingPathComponent("events-\(scope).json")
    }

    private var deviceID: String {
        let key = "com.typeflow.ios.learningDevice.\(scope)"
        if let existing = ConfigStore.shared.defaults.string(forKey: key) { return existing }
        let created = "ios-" + UUID().uuidString.lowercased()
        ConfigStore.shared.defaults.set(created, forKey: key)
        return created
    }

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        self.session = URLSession(configuration: cfg, delegate: HostRedirectPolicy(), delegateQueue: nil)
        let config = ConfigStore.shared.config
        self.scope = config.learningScope
        store.selectScope(scope)
        self.entries = store.cachedPersonalEntries
        loadVersions()
        if config.enableLearningUpload {
            loadPendingQueue()
        } else {
            clearPendingQueue()
        }
    }

    public func refreshScopeIfNeeded(config: TypeFlowConfig) {
        store.configureLearning(config)
        let nextScope = config.learningScope
        if nextScope != scope {
            scope = nextScope
            store.selectScope(scope)
            entries = store.cachedPersonalEntries
            pendingEvents = []
            nextAutomaticFlush = 0
            loadVersions()
            if config.enableLearningUpload { loadPendingQueue() }
            lastSyncStatus = "尚未同步"
        } else if !config.enableLearningUpload && !pendingEvents.isEmpty {
            clearPendingQueue()
        }
    }

    // A queued keyboard task can begin after an account or learning-setting change.
    private func isCurrent(_ config: TypeFlowConfig) -> Bool {
        let current = ConfigStore.shared.config
        return current.learningScope == config.learningScope && current.sameLearningSettings(as: config)
    }

    public func recordCommit(
        code: String,
        text: String,
        rank: Int,
        top1: String = "",
        prevText: String,
        prevContext: String = "",
        config: TypeFlowConfig
    ) {
        guard isCurrent(config) else { return }
        refreshScopeIfNeeded(config: config)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let compact = ShortLearning.code(code),
              (ShortLearning.word(cleanText) || MixedInputHelper.isValidPersonalTerm(cleanText)),
              config.permitsLearning([code, cleanText, top1], context: prevContext.isEmpty ? prevText : prevContext),
              !store.isBlocked(code: compact, text: cleanText) else { return }
        let prev = ShortLearning.word(prevText, limit: 6) && !store.isBlocked(text: prevText) ? prevText : ""
        let rawCtx = prevContext.isEmpty ? prevText : prevContext
        let cleanCtx = LocalLearningStore.trailingHan(rawCtx, maxLength: 12)
        let validCtx = (2...12).contains(cleanCtx.unicodeScalars.count) && !store.isBlocked(text: cleanCtx) ? cleanCtx : ""
        let cleanTop1 = (ShortLearning.word(top1) || MixedInputHelper.isValidPersonalTerm(top1)) ? top1.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if config.enableLocalLearning {
            store.recordLocalCommit(
                code: compact,
                text: cleanText,
                rank: rank,
                prevText: prev,
                top1: cleanTop1,
                prevContext: validCtx
            )
        }
        var event: [String: Any] = [
            "type": "commit",
            "code": compact,
            "text": cleanText,
            "rank": max(1, rank),
            "top1": cleanTop1,
            "prev_text": prev
        ]
        if !validCtx.isEmpty {
            event["prev_context"] = validCtx
        }
        enqueue(event, config: config)
    }

    public func recordMisselect(
        code: String,
        wrongText: String,
        rightText: String,
        wrongRank: Int = 1,
        rightRank: Int = 1,
        prevText: String = "",
        config: TypeFlowConfig
    ) {
        guard isCurrent(config) else { return }
        refreshScopeIfNeeded(config: config)
        let cleanWrong = wrongText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRight = rightText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let compact = ShortLearning.code(code),
              !cleanWrong.isEmpty, !cleanRight.isEmpty, cleanWrong != cleanRight,
              (ShortLearning.word(cleanWrong) || MixedInputHelper.isValidPersonalTerm(cleanWrong)),
              (ShortLearning.word(cleanRight) || MixedInputHelper.isValidPersonalTerm(cleanRight)),
              config.permitsLearning([code, cleanWrong, cleanRight], context: prevText) else { return }
        let prev = ShortLearning.word(prevText, limit: 6) && !store.isBlocked(text: prevText) ? prevText : ""
        if config.enableLocalLearning {
            store.recordLocalMisselect(
                code: compact,
                wrongText: cleanWrong,
                rightText: cleanRight,
                wrongRank: max(1, wrongRank),
                prevText: prev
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
        ], config: config)
    }

    @discardableResult
    public func sendControl(
        op: String,
        code: String = "",
        text: String = "",
        prevText: String = "",
        config: TypeFlowConfig
    ) async -> Bool {
        guard isCurrent(config) else { return false }
        refreshScopeIfNeeded(config: config)
        let cleanOp = op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanCode = ShortLearning.code(code) ?? ""
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOp.isEmpty,
              !LocalPrivacyRedactor.shouldDropEvent(fields: [cleanCode, cleanText, cleanPrev], contextHint: cleanPrev) else {
            return false
        }

        let queueableOps: Set<String> = ["pin", "unpin", "demote", "reset", "block_context", "block"]
        func enqueueFallback() {
            guard queueableOps.contains(cleanOp) else { return }
            var event: [String: Any] = ["type": "explicit", "op": cleanOp]
            if !cleanCode.isEmpty { event["code"] = cleanCode }
            if !cleanText.isEmpty { event["text"] = cleanText }
            if !cleanPrev.isEmpty { event["prev_text"] = cleanPrev }
            enqueue(event, config: config)
        }

        guard let base = HostEndpoint.base(config.hostURL) else {
            enqueueFallback()
            return false
        }

        let url = base.appendingPathComponent("v1/learning/control")
        var req = authorizedRequest(url: url, method: "POST", token: config.accessToken)
        let body: [String: Any] = [
            "op": cleanOp,
            "code": cleanCode,
            "text": cleanText,
            "prev_text": cleanPrev,
            "device_id": deviceID
        ]
        guard let encoded = try? JSONSerialization.data(withJSONObject: body) else {
            enqueueFallback()
            return false
        }
        req.httpBody = encoded

        do {
            let (_, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                enqueueFallback()
                return false
            }
            return true
        } catch {
            enqueueFallback()
            return false
        }
    }

    public func sendFeedback(
        result: HostStreamResult,
        original: String,
        index: Int,
        reverted: Bool,
        committedAt: TimeInterval,
        config: TypeFlowConfig
    ) async {
        guard isCurrent(config) else { return }
        refreshScopeIfNeeded(config: config)
        let candidates = result.candidates
        guard config.enableAIFeedback,
              let requestID = result.requestID, !requestID.isEmpty,
              candidates.indices.contains(index),
              let first = candidates.first,
              (ShortLearning.code(original) != nil || ShortLearning.word(original)),
              ShortLearning.word(first),
              ShortLearning.word(candidates[index]),
              config.permitsLearning([original] + candidates, context: original),
              let base = HostEndpoint.base(config.hostURL) else { return }

        let accepted = reverted ? original : candidates[index]
        if !reverted, index > 0, first != accepted,
           let code = ShortLearning.code(original),
           accepted.count >= 2,
           !store.isBlocked(code: code, text: accepted) {
            if config.enableLocalLearning {
                store.recordLocalCommit(code: code, text: accepted, rank: index + 1, prevText: "")
            }
            enqueue([
                "type": "ai_fix",
                "raw_code": code,
                "accepted": accepted,
                "rejected": first,
                "outcome": "accepted_other"
            ], config: config)
        }

        let body: [String: Any] = [
            "request_id": requestID,
            "outcome": reverted ? "reverted" : (index == 0 ? "accepted_first" : "accepted_other"),
            "selected_index": index,
            "original": original,
            "accepted": accepted,
            "rejected": reverted ? candidates[index] : (index == 0 ? "" : first),
            "timing": result.timing.payload(committedAt: committedAt)
        ]
        var req = authorizedRequest(url: base.appendingPathComponent("v1/feedback"), method: "POST", token: config.accessToken, client: "ios-keyboard")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await session.data(for: req)
        if scope == config.learningScope && config.enableLearningUpload && !pendingEvents.isEmpty {
            await flushLearningEvents(config: config)
        }
    }

    public func syncNow(config: TypeFlowConfig, silent: Bool = false) async {
        guard isCurrent(config) else { return }
        refreshScopeIfNeeded(config: config)
        guard !isSyncing else { return }
        guard let base = HostEndpoint.base(config.hostURL) else {
            if !silent { lastSyncStatus = HostClientError.invalidHostURL.localizedDescription }
            return
        }

        isSyncing = true
        defer { isSyncing = false }

        do {
            await flushLearningEvents(config: config)
            guard scope == config.learningScope else { return }
            _ = await syncLearningBundle(base: base, config: config)
            guard scope == config.learningScope else { return }
            try await fetchEntries(base: base, config: config)
            guard scope == config.learningScope else { return }
            let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            lastSyncStatus = "已同步（词库 v\(lexiconVersion) / 学习 v\(learningVersion)，\(timeStr)）"
        } catch {
            if !silent && scope == config.learningScope { lastSyncStatus = error.localizedDescription }
        }
    }

    public func pushTerm(term: String, pinyin: String, weight: Int = 300, source: String = "client_sync", note: String = "", config: TypeFlowConfig) async throws {
        guard isCurrent(config) else { throw CancellationError() }
        refreshScopeIfNeeded(config: config)
        guard let base = HostEndpoint.base(config.hostURL) else { throw HostClientError.invalidHostURL }
        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [term, pinyin, note]) else {
            throw HostClientError.sensitiveInput
        }
        var req = authorizedRequest(url: base.appendingPathComponent("v1/lexicon/sync"), method: "POST", token: config.accessToken)
        let payload: [String: Any] = [
            "device_id": deviceID,
            "base_version": lexiconVersion,
            "upserts": [[
                "term": term,
                "pinyin": pinyin,
                "weight": weight,
                "source": source,
                "note": note
            ]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8) ?? ""
            throw HostClientError.httpError(code: code, message: body)
        }
        guard scope == config.learningScope else { return }
        await syncNow(config: config)
    }

    public func flushLearningEvents(config: TypeFlowConfig) async {
        guard scope == config.learningScope, isCurrent(config),
              !flushInFlight, !pendingEvents.isEmpty, config.enableLearningUpload,
              let base = HostEndpoint.base(config.hostURL) else { return }
        nextAutomaticFlush = ProcessInfo.processInfo.systemUptime + 5
        flushInFlight = true
        defer { flushInFlight = false }

        let batch = pendingEvents
        var req = authorizedRequest(url: base.appendingPathComponent("v1/learning/events"), method: "POST", token: config.accessToken)
        let payload: [String: Any] = ["device_id": deviceID, "events": batch]
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, response) = try await session.data(for: req)
            guard scope == config.learningScope else { return }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ok"] as? Bool != false else { return }
            let ids = Set(batch.compactMap { $0["event_id"] as? String })
            if let acked = json["acked_ids"] as? [String] {
                acknowledge(ids.intersection(acked))
            } else if json["acked_ids"] == nil, json["ok"] as? Bool == true {
                acknowledge(ids)
            }
            if pendingEvents.isEmpty { nextAutomaticFlush = 0 }
        } catch {
            // Keep events in queue to retry later with identical event_ids
        }
    }

    private func syncLearningBundle(base: URL, config: TypeFlowConfig) async -> Bool {
        var comps = URLComponents(url: base.appendingPathComponent("v1/learning/bundle"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "since", value: "\(learningVersion)")]
        guard let url = comps?.url else { return false }

        let req = authorizedRequest(url: url, method: "GET", token: config.accessToken)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse else { return false }
        if http.statusCode == 304 { return true }
        guard (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        guard let remoteVer = (json["bundle_version"] as? Int) ?? (json["version"] as? Int),
              remoteVer >= learningVersion else { return false }
        if json["not_modified"] as? Bool == true { return true }

        let unigrams = json["unigram_boost"] as? [String: [[Any]]] ?? [:]
        let bigrams = json["context_bigrams"] as? [String: [[Any]]] ?? [:]
        let tombstones = (json["tombstones"] as? [[String: Any]])?.reduce(into: [String: Int]()) { acc, item in
            if let id = item["id"] as? String, let deletedAt = (item["deleted_at"] as? NSNumber)?.intValue {
                acc[id] = max(acc[id] ?? 0, deletedAt)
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

        guard !Task.isCancelled, scope == config.learningScope, isCurrent(config) else { return false }
        store.applySyncedBundle(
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
        learningVersion = remoteVer
        ConfigStore.shared.defaults.set(remoteVer, forKey: learningVersionKey)
        return true
    }

    private func fetchEntries(base: URL, config: TypeFlowConfig) async throws {
        let req = authorizedRequest(url: base.appendingPathComponent("v1/lexicon/entries"), method: "GET", token: config.accessToken)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw HostClientError.httpError(code: 0, message: "无响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw HostClientError.httpError(code: http.statusCode, message: body)
        }
        guard !Task.isCancelled, scope == config.learningScope, isCurrent(config) else { return }
        let decoded = try JSONDecoder().decode(LexiconEntriesResponse.self, from: data)
        let filtered = decoded.entries.filter { !store.isBlocked(code: $0.pinyin, text: $0.term) }
        self.entries = filtered
        self.lexiconVersion = decoded.version
        ConfigStore.shared.defaults.set(decoded.version, forKey: versionKey)
        store.updatePersonalEntries(filtered)
    }

    private func enqueue(_ fields: [String: Any], config: TypeFlowConfig) {
        guard config.enableLearningUpload, HostEndpoint.base(config.hostURL) != nil else { return }
        var event = fields
        event["event_id"] = UUID().uuidString.lowercased()
        event["ts"] = Int(Date().timeIntervalSince1970)
        event["device"] = deviceID
        event["app_category"] = "other"
        pendingEvents.append(event)
        if pendingEvents.count > 200 {
            pendingEvents = Array(pendingEvents.suffix(200))
        }
        savePendingQueue()
        if pendingEvents.count >= 10 && !flushInFlight && ProcessInfo.processInfo.systemUptime >= nextAutomaticFlush {
            Task { [weak self] in
                await self?.flushLearningEvents(config: config)
            }
        }
    }

    private func acknowledge(_ ids: Set<String>) {
        pendingEvents.removeAll { ids.contains($0["event_id"] as? String ?? "") }
        savePendingQueue()
    }

    private func loadVersions() {
        lexiconVersion = ConfigStore.shared.defaults.integer(forKey: versionKey)
        learningVersion = min(store.currentVersion, ConfigStore.shared.defaults.integer(forKey: learningVersionKey))
    }

    private func loadPendingQueue() {
        guard let data = try? Data(contentsOf: queueURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            pendingEvents = []
            return
        }
        pendingEvents = Array(arr.suffix(200))
    }

    private func savePendingQueue() {
        guard let data = try? JSONSerialization.data(withJSONObject: pendingEvents) else { return }
        try? data.write(to: queueURL, options: .atomic)
    }

    private func clearPendingQueue() {
        pendingEvents = []
        try? FileManager.default.removeItem(at: queueURL)
    }

    private func authorizedRequest(url: URL, method: String, token: String, client: String = "ios-app") -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(client, forHTTPHeaderField: "X-TypeFlow-Client")
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty {
            req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        }
        return req
    }
}
