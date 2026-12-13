import Foundation
#if canImport(UIKit)
import UIKit
#endif

public struct SyncedClipboardItem: Codable, Identifiable, Equatable {
    public let id: String
    public let text: String
    public let preview: String
    public let hash: String
    public let device_id: String
    public let device_name: String
    public let ts: Int
    public let expires_at: Int

    public init(
        id: String,
        text: String,
        preview: String,
        hash: String,
        device_id: String,
        device_name: String,
        ts: Int,
        expires_at: Int
    ) {
        self.id = id
        self.text = text
        self.preview = preview
        self.hash = hash
        self.device_id = device_id
        self.device_name = device_name
        self.ts = ts
        self.expires_at = expires_at
    }

    enum CodingKeys: String, CodingKey {
        case id, text, preview, hash, device_id, device_name, ts, expires_at
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.text = try c.decode(String.self, forKey: .text)
        self.preview = try c.decodeIfPresent(String.self, forKey: .preview) ?? ""
        self.hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
        self.device_id = try c.decodeIfPresent(String.self, forKey: .device_id) ?? ""
        self.device_name = try c.decodeIfPresent(String.self, forKey: .device_name) ?? ""
        self.ts = try c.decodeIfPresent(Int.self, forKey: .ts) ?? 0
        self.expires_at = try c.decodeIfPresent(Int.self, forKey: .expires_at) ?? 0
    }

    public var displayPreview: String {
        let raw = preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : preview
        return raw.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var displayDeviceName: String {
        let name = device_name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "其他设备" : name
    }

    public var relativeTimeText: String {
        guard ts > 0 else { return "" }
        let delta = max(0, Int(Date().timeIntervalSince1970) - ts)
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(delta / 60)分钟前" }
        if delta < 86400 { return "\(delta / 3600)小时前" }
        return "\(delta / 86400)天前"
    }
}

private struct ClipboardCachePayload: Codable {
    var version: Int
    var items: [SyncedClipboardItem]
}

private struct ClipboardListResponse: Decodable {
    let ok: Bool?
    let not_modified: Bool?
    let version: Int?
    let items: [SyncedClipboardItem]?
}

private struct ClipboardPushResponse: Decodable {
    let ok: Bool?
    let dropped_sensitive: Bool?
    let version: Int?
    let item: SyncedClipboardItem?
}

private struct ClipboardDeleteResponse: Decodable {
    let ok: Bool?
    let version: Int?
    let deleted_id: String?
}

private struct ClipboardClearResponse: Decodable {
    let ok: Bool?
    let version: Int?
    let cleared: Int?
}

@MainActor
public final class ClipboardSyncManager: ObservableObject {
    public static let shared = ClipboardSyncManager()

    @Published public private(set) var items: [SyncedClipboardItem] = []
    @Published public private(set) var lastStatus: String = "未同步"
    @Published public private(set) var isSyncing: Bool = false

    private let session: URLSession
    private var scope: String
    private var version: Int = 0
    private var lastLoadedModDate: Date?

    private var cacheURL: URL {
        ConfigStore.shared.sharedDataDirectory.appendingPathComponent("clipboard-\(scope).json")
    }

    private var deviceID: String {
        let key = "com.typeflow.ios.clipboardDevice.\(scope)"
        if let existing = ConfigStore.shared.defaults.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let created = "ios-" + UUID().uuidString.lowercased()
        ConfigStore.shared.defaults.set(created, forKey: key)
        return created
    }

    private var deviceName: String {
        #if canImport(UIKit)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
        #else
        return "iPhone"
        #endif
    }

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        self.session = URLSession(configuration: cfg, delegate: HostRedirectPolicy(), delegateQueue: nil)
        self.scope = ConfigStore.shared.config.learningScope
        loadCache()
    }

    public func refreshScopeIfNeeded(config: TypeFlowConfig) {
        let nextScope = config.learningScope
        if nextScope != scope {
            scope = nextScope
            version = 0
            items = []
            lastLoadedModDate = nil
            lastStatus = "未同步"
            loadCache()
        } else {
            reloadCacheIfChanged()
        }
    }

    public func syncNow(
        config: TypeFlowConfig,
        force: Bool = false,
        silent: Bool = false,
        client: String = "ios-app"
    ) async {
        refreshScopeIfNeeded(config: config)
        guard !isSyncing else { return }
        guard let base = HostEndpoint.base(config.hostURL) else {
            if !silent { lastStatus = HostClientError.invalidHostURL.localizedDescription }
            return
        }

        let targetScope = scope
        isSyncing = true
        defer { isSyncing = false }

        var comps = URLComponents(url: base.appendingPathComponent("v1/clipboard"), resolvingAgainstBaseURL: false)
        let sinceValue = (force || items.isEmpty) ? 0 : version
        comps?.queryItems = [
            URLQueryItem(name: "since", value: "\(sinceValue)"),
            URLQueryItem(name: "limit", value: "20")
        ]
        guard let url = comps?.url else {
            if !silent { lastStatus = HostClientError.invalidHostURL.localizedDescription }
            return
        }

        let req = authorizedRequest(url: url, method: "GET", token: config.accessToken, client: client)
        do {
            let (data, response) = try await session.data(for: req)
            guard scope == targetScope else { return }
            guard let http = response as? HTTPURLResponse else {
                if !silent { lastStatus = HostClientError.emptyResponse.localizedDescription }
                return
            }
            if http.statusCode == 304 {
                pruneExpiredLocalItems()
                if !silent || lastStatus == "未同步" {
                    lastStatus = statusText(count: items.count)
                }
                return
            }
            guard (200...299).contains(http.statusCode) else {
                let body = String(data: data, encoding: .utf8) ?? ""
                if !silent {
                    lastStatus = HostClientError.httpError(code: http.statusCode, message: body).localizedDescription
                }
                return
            }

            let decoded = try JSONDecoder().decode(ClipboardListResponse.self, from: data)
            if let remoteVer = decoded.version {
                version = max(force ? 0 : version, remoteVer)
            }
            if decoded.not_modified == true {
                pruneExpiredLocalItems()
            } else if let remoteItems = decoded.items {
                items = filterUnexpired(remoteItems)
                saveCache()
            }
            lastStatus = statusText(count: items.count)
        } catch {
            if !silent {
                lastStatus = error.localizedDescription
            }
        }
    }

    public func pushText(
        _ rawText: String,
        config: TypeFlowConfig,
        client: String = "ios-app"
    ) async -> (ok: Bool, message: String) {
        refreshScopeIfNeeded(config: config)
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            lastStatus = "剪贴板为空"
            return (false, "剪贴板为空")
        }
        guard text.count <= 4000 else {
            lastStatus = "内容超过 4000 字，未上传"
            return (false, "内容超过 4000 字，未上传")
        }
        if LocalPrivacyRedactor.shouldDropEvent(fields: [text]) || !config.permitsLearning([text]) {
            lastStatus = "已拦截敏感内容"
            return (false, "已拦截敏感内容")
        }
        guard let base = HostEndpoint.base(config.hostURL) else {
            let msg = HostClientError.invalidHostURL.localizedDescription
            lastStatus = msg
            return (false, msg)
        }

        let targetScope = scope
        var req = authorizedRequest(
            url: base.appendingPathComponent("v1/clipboard"),
            method: "POST",
            token: config.accessToken,
            client: client
        )
        let payload: [String: String] = [
            "text": text,
            "device_id": deviceID,
            "device_name": deviceName
        ]
        do {
            req.httpBody = try JSONEncoder().encode(payload)
            let (data, response) = try await session.data(for: req)
            guard scope == targetScope else { return (false, "主机已切换") }
            guard let http = response as? HTTPURLResponse else {
                let msg = HostClientError.emptyResponse.localizedDescription
                lastStatus = msg
                return (false, msg)
            }
            guard (200...299).contains(http.statusCode) else {
                let body = String(data: data, encoding: .utf8) ?? ""
                let msg = HostClientError.httpError(code: http.statusCode, message: body).localizedDescription
                lastStatus = msg
                return (false, msg)
            }

            let decoded = try JSONDecoder().decode(ClipboardPushResponse.self, from: data)
            if decoded.dropped_sensitive == true {
                lastStatus = "已拦截敏感内容"
                return (false, "已拦截敏感内容")
            }
            if let remoteVer = decoded.version {
                version = max(version, remoteVer)
            }
            if let pushed = decoded.item {
                var updated = items.filter { existing in
                    if existing.id == pushed.id { return false }
                    if !pushed.hash.isEmpty && existing.hash == pushed.hash { return false }
                    return true
                }
                updated.insert(pushed, at: 0)
                items = Array(filterUnexpired(updated).prefix(20))
                saveCache()
            } else {
                await syncNow(config: config, force: true, silent: true, client: client)
            }
            lastStatus = "已推送"
            return (true, "已推送")
        } catch {
            let msg = error.localizedDescription
            lastStatus = msg
            return (false, msg)
        }
    }

    public func deleteItem(id: String, config: TypeFlowConfig, client: String = "ios-app") async {
        refreshScopeIfNeeded(config: config)
        guard !id.isEmpty, !id.contains("/"), ![".", ".."].contains(id),
              let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let base = HostEndpoint.base(config.hostURL) else {
            return
        }

        let targetScope = scope
        let url = base.appendingPathComponent("v1/clipboard").appendingPathComponent(encoded)
        let req = authorizedRequest(url: url, method: "DELETE", token: config.accessToken, client: client)
        do {
            let (data, response) = try await session.data(for: req)
            guard scope == targetScope else { return }
            guard let http = response as? HTTPURLResponse else { return }
            if (200...299).contains(http.statusCode) || http.statusCode == 404 {
                if let decoded = try? JSONDecoder().decode(ClipboardDeleteResponse.self, from: data),
                   let remoteVer = decoded.version {
                    version = max(version, remoteVer)
                }
                items.removeAll { $0.id == id }
                saveCache()
                lastStatus = "已删除"
            } else {
                let body = String(data: data, encoding: .utf8) ?? ""
                lastStatus = HostClientError.httpError(code: http.statusCode, message: body).localizedDescription
            }
        } catch {
            lastStatus = error.localizedDescription
        }
    }

    public func clearAll(config: TypeFlowConfig, client: String = "ios-app") async {
        refreshScopeIfNeeded(config: config)
        guard let base = HostEndpoint.base(config.hostURL) else {
            lastStatus = HostClientError.invalidHostURL.localizedDescription
            return
        }

        let targetScope = scope
        let req = authorizedRequest(
            url: base.appendingPathComponent("v1/clipboard"),
            method: "DELETE",
            token: config.accessToken,
            client: client
        )
        do {
            let (data, response) = try await session.data(for: req)
            guard scope == targetScope else { return }
            guard let http = response as? HTTPURLResponse else { return }
            guard (200...299).contains(http.statusCode) else {
                let body = String(data: data, encoding: .utf8) ?? ""
                lastStatus = HostClientError.httpError(code: http.statusCode, message: body).localizedDescription
                return
            }
            if let decoded = try? JSONDecoder().decode(ClipboardClearResponse.self, from: data),
               let remoteVer = decoded.version {
                version = max(version, remoteVer)
            }
            items = []
            saveCache()
            lastStatus = "已清空云端剪贴板"
        } catch {
            lastStatus = error.localizedDescription
        }
    }

    // MARK: - Helpers & Local Cache

    private func authorizedRequest(url: URL, method: String, token: String, client: String) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(client, forHTTPHeaderField: "X-TypeFlow-Client")
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty {
            req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func statusText(count: Int) -> String {
        let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
        return count == 0 ? "暂无跨端剪贴板内容（\(timeStr)）" : "已同步 \(count) 条（\(timeStr)）"
    }

    private func filterUnexpired(_ list: [SyncedClipboardItem]) -> [SyncedClipboardItem] {
        let now = Int(Date().timeIntervalSince1970)
        return list.filter { $0.expires_at <= 0 || $0.expires_at > now }
    }

    private func pruneExpiredLocalItems() {
        let filtered = filterUnexpired(items)
        if filtered.count != items.count {
            items = filtered
            saveCache()
        }
    }

    private func reloadCacheIfChanged() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
              let modDate = attrs[.modificationDate] as? Date else {
            return
        }
        if lastLoadedModDate == nil || modDate > lastLoadedModDate! {
            loadCache()
        }
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let payload = try? JSONDecoder().decode(ClipboardCachePayload.self, from: data) else {
            return
        }
        version = payload.version
        items = filterUnexpired(payload.items)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            lastLoadedModDate = modDate
        }
    }

    private func saveCache() {
        let dir = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = ClipboardCachePayload(version: version, items: items)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
               let modDate = attrs[.modificationDate] as? Date {
                lastLoadedModDate = modDate
            }
        }
    }
}
