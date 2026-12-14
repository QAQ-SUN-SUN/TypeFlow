import Foundation
import SwiftUI

enum LearningSection: String, CaseIterable {
    case word = "选词习惯", context = "上下文搭配", typo = "手滑纠错", entry = "个人词库"
    case memory = "AI 记忆", blocked = "屏蔽记录", device = "同步设备", metrics = "输入体验统计"

    var endpoint: String {
        switch self {
        case .memory: return "v1/memory"
        case .entry: return "v1/lexicon/entries"
        case .metrics: return ""
        default: return "v1/learning/overview"
        }
    }
}

struct LearningCenterRow: Identifiable {
    let id = UUID()
    let section: LearningSection
    let text, code, previous, source, remoteID: String
    let count: Int?
    let score: Double?
    let time: Date?
    let kind: String
    let pinned: Bool

    init(
        section: LearningSection,
        text: String,
        code: String,
        previous: String,
        source: String,
        remoteID: String,
        count: Int?,
        score: Double?,
        time: Date?,
        kind: String = "",
        pinned: Bool = false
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
        self.kind = kind
        self.pinned = pinned
    }

    var isDemoted: Bool { kind == "demoted" }
    var detail: String { previous.isEmpty ? code : "\(previous) → \(text)" }
    var action: String? {
        switch section {
        case .device, .metrics: return nil
        case .blocked: return "解除屏蔽"
        case .memory: return remoteID.isEmpty ? nil : "删除记忆"
        default: return code.isEmpty ? "屏蔽整词" : "屏蔽此编码"
        }
    }
    var canPin: Bool {
        section == .word || section == .entry || (section == .memory && source == "自动学习" && !remoteID.isEmpty)
    }

    static func decode(_ data: Data, section: LearningSection) throws -> [LearningCenterRow] {
        guard section != .metrics else { return [] }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        let sections: [String: LearningSection] = [
            "word": .word, "demoted": .word, "context": .context, "typo": .typo, "blocked": .blocked
        ]
        let sources = ["commit_learned": "选词", "retype_learned": "重打", "trim_learned": "以词定字",
                       "ai_learned": "AI 改选", "client_sync": "手动添加", "pinned": "手动置顶", "user": "手动添加",
                       "demoted": "已降权", "misselect": "回删纠错"]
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
                let pinned = (item["pinned"] as? Bool) ?? false
                var source = sources[field("source")] ?? field("source")
                switch key {
                case "pinned": source = "手动置顶"
                case "learned": source = "自动学习"
                case "devices": source = "最近上报"
                default: break
                }
                if kind == "demoted" && source.isEmpty { source = "已降权" }
                if section == .blocked { source = code.isEmpty ? "整词" : "指定读音" }
                rows.append(Self(section: section, text: text, code: code, previous: previous, source: source,
                                 remoteID: field("id"), count: count?.intValue, score: score?.doubleValue,
                                 time: timestamp.flatMap { $0.doubleValue > 0 ? Date(timeIntervalSince1970: $0.doubleValue) : nil },
                                 kind: kind, pinned: pinned))
            }
        }
        return rows.sorted { ($0.time ?? .distantPast) > ($1.time ?? .distantPast) }
    }
}

struct LearningCenterAPI {
    let config: TypeFlowConfig
    let session: URLSession

    func request(_ endpoint: String, method: String = "GET", fields: [String: String] = [:]) async throws -> Data {
        let host = config.hostServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = HostEndpoint.base(host), var parts = URLComponents(url: base.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false)
        else { throw HostSyncError.invalidHostURL }
        if method == "DELETE" && !fields.isEmpty {
            parts.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw HostSyncError.invalidHostURL }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("macos-imk", forHTTPHeaderField: "X-TypeFlow-Client")
        let token = config.hostAccessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if method == "POST" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(fields)
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else {
            throw HostSyncError.httpError(http.statusCode, http.statusCode == 404 ? "请更新主机或刷新记录" : "请检查主机及访问令牌")
        }
        return data
    }

    func deleteAndBlock(_ entry: SyncedLexiconEntry) async throws {
        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [entry.term, entry.pinyin]) else { throw LLMError.sensitiveInput }
        guard !entry.id.isEmpty, !entry.id.contains("/"), ![".", ".."].contains(entry.id) else { throw URLError(.badURL) }
        do {
            _ = try await request("v1/lexicon/entries/" + entry.id, method: "DELETE")
        } catch HostSyncError.httpError(404, _) {
            // A different device may already have removed the entry.
        }
        let code = entry.pinyin.filter { $0 != " " && $0 != "'" }
        _ = try await request("v1/learning/item", method: "DELETE", fields: ["text": entry.term, "code": code])
    }

    func control(
        op: String,
        code: String = "",
        text: String = "",
        prevText: String = "",
        reranker: LocalCandidateReranker = .shared
    ) async throws {
        let cleanOp = op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanCode = code.lowercased().filter { $0 != " " && $0 != "'" }
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOp.isEmpty,
              !LocalPrivacyRedactor.shouldDropEvent(fields: [cleanCode, cleanText, cleanPrev]) else {
            throw LLMError.sensitiveInput
        }
        _ = try await request("v1/learning/control", method: "POST", fields: [
            "op": cleanOp,
            "code": cleanCode,
            "text": cleanText,
            "prev_text": cleanPrev
        ])
        switch cleanOp {
        case "pin":
            if !cleanCode.isEmpty && !cleanText.isEmpty { reranker.pinLocal(code: cleanCode, text: cleanText) }
        case "unpin":
            if !cleanCode.isEmpty { reranker.unpinLocal(code: cleanCode) }
        case "demote":
            if !cleanCode.isEmpty && !cleanText.isEmpty { reranker.demoteLocal(code: cleanCode, text: cleanText) }
        case "reset":
            if !cleanText.isEmpty { reranker.resetLocal(code: cleanCode, text: cleanText) }
        case "block_context":
            if !cleanPrev.isEmpty && !cleanText.isEmpty { reranker.blockLocalContext(prevText: cleanPrev, text: cleanText) }
        case "block":
            if cleanCode.isEmpty && !cleanText.isEmpty {
                reranker.blockLocalTerm(cleanText)
            } else if !cleanCode.isEmpty && !cleanText.isEmpty {
                reranker.resetLocal(code: cleanCode, text: cleanText)
                reranker.demoteLocal(code: cleanCode, text: cleanText)
            }
        default:
            break
        }
    }

    func change(_ row: LearningCenterRow, pin: Bool) async throws {
        if LocalPrivacyRedactor.shouldDropEvent(fields: [row.text, row.code]) { throw LLMError.sensitiveInput }
        if pin && row.canPin {
            let fields = row.section == .memory ? ["promote_id": row.remoteID, "pinyin": row.code] :
                                                  ["term": row.text, "pinyin": row.code]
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
}
