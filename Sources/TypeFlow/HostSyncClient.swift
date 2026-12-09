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
    private var backgroundTask: Task<Void, Never>?

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        self.session = URLSession(configuration: cfg)
        self.lexiconVersion = UserDefaults.standard.integer(forKey: versionDefaultsKey)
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

            var redeployed = false
            if !yaml.isEmpty && (remoteVer > lexiconVersion || remoteVer == 0) {
                redeployed = try await Task.detached(priority: .utility) {
                    try RimeEngine.shared.updateUserDictionary(yamlContent: yaml)
                }.value
                lexiconVersion = remoteVer
                UserDefaults.standard.set(remoteVer, forKey: versionDefaultsKey)
            }

            try await fetchEntries(config: config)
            let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            lastSyncStatus = redeployed
                ? "已同步 v\(remoteVer) 并更新本地词库（\(timeStr)）"
                : "词库已是最新 v\(remoteVer)（\(timeStr)）"
        } catch {
            if !silent {
                lastSyncStatus = error.localizedDescription
            }
        }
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
        self.entries = decoded.entries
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
