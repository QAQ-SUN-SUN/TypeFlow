import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

public enum ClipboardCryptoError: LocalizedError {
    case sealFailed

    public var errorDescription: String? {
        switch self {
        case .sealFailed:
            return "剪贴板端到端加密失败"
        }
    }
}

public enum ClipboardCrypto {
    public static func deriveKey(token: String) -> SymmetricKey {
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = "typeflow-clipboard-e2ee-v1\n" + (secret.isEmpty ? "local-default" : secret)
        let digest = SHA256.hash(data: Data(seed.utf8))
        return SymmetricKey(data: digest)
    }

    public static func hmacHex(_ text: String, token: String) -> String {
        let key = deriveKey(token: token)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func encrypt(_ text: String, token: String) throws -> (ciphertext: String, hash: String) {
        let key = deriveKey(token: token)
        let plainData = Data(text.utf8)
        let sealed = try AES.GCM.seal(plainData, using: key)
        guard let combined = sealed.combined else {
            throw ClipboardCryptoError.sealFailed
        }
        let ciphertext = combined.base64EncodedString()
        let mac = HMAC<SHA256>.authenticationCode(for: plainData, using: key)
        let hash = mac.map { String(format: "%02x", $0) }.joined()
        return (ciphertext, hash)
    }

    public static func decrypt(_ ciphertext: String, token: String) -> String? {
        guard let raw = Data(base64Encoded: ciphertext), raw.count >= 28 else {
            return nil
        }
        let key = deriveKey(token: token)
        guard let box = try? AES.GCM.SealedBox(combined: raw),
              let plain = try? AES.GCM.open(box, using: key) else {
            return nil
        }
        return String(data: plain, encoding: .utf8)
    }
}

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

private struct WireClipboardItem: Codable, Equatable {
    let id: String
    let enc_v: Int
    let ciphertext: String
    let hash: String
    let device_id: String
    let device_name: String
    let ts: Int
    let expires_at: Int

    enum CodingKeys: String, CodingKey {
        case id, enc_v, ciphertext, hash, device_id, device_name, ts, expires_at
    }

    init(
        id: String,
        enc_v: Int,
        ciphertext: String,
        hash: String,
        device_id: String,
        device_name: String,
        ts: Int,
        expires_at: Int
    ) {
        self.id = id
        self.enc_v = enc_v
        self.ciphertext = ciphertext
        self.hash = hash
        self.device_id = device_id
        self.device_name = device_name
        self.ts = ts
        self.expires_at = expires_at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.enc_v = try c.decodeIfPresent(Int.self, forKey: .enc_v) ?? 0
        self.ciphertext = try c.decodeIfPresent(String.self, forKey: .ciphertext) ?? ""
        self.hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
        self.device_id = try c.decodeIfPresent(String.self, forKey: .device_id) ?? ""
        self.device_name = try c.decodeIfPresent(String.self, forKey: .device_name) ?? ""
        self.ts = try c.decodeIfPresent(Int.self, forKey: .ts) ?? 0
        self.expires_at = try c.decodeIfPresent(Int.self, forKey: .expires_at) ?? 0
    }
}

private struct ClipboardCachePayload: Codable {
    var version: Int
    var items: [WireClipboardItem]
}

private struct ClipboardPushRequest: Encodable {
    let enc_v: Int
    let ciphertext: String
    let hash: String
    let device_id: String
    let device_name: String
}

private struct ClipboardListResponse: Decodable {
    let ok: Bool?
    let not_modified: Bool?
    let version: Int?
    let items: [WireClipboardItem]?
}

private struct ClipboardPushResponse: Decodable {
    let ok: Bool?
    let version: Int?
    let item: WireClipboardItem?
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
    private var currentToken: String
    private var version: Int = 0
    private var wireItems: [WireClipboardItem] = []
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
        let initialConfig = ConfigStore.shared.config
        self.scope = initialConfig.learningScope
        self.currentToken = initialConfig.accessToken
        loadCache(token: initialConfig.accessToken)
    }

    public func refreshScopeIfNeeded(config: TypeFlowConfig) {
        let nextScope = config.learningScope
        let nextToken = config.accessToken
        if nextScope != scope || nextToken != currentToken {
            scope = nextScope
            currentToken = nextToken
            version = 0
            wireItems = []
            items = []
            lastLoadedModDate = nil
            lastStatus = "未同步"
            loadCache(token: nextToken)
        } else {
            reloadCacheIfChanged(token: nextToken)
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
        let token = config.accessToken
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

        let req = authorizedRequest(url: url, method: "GET", token: token, client: client)
        do {
            let (data, response) = try await session.data(for: req)
            guard scope == targetScope else { return }
            guard let http = response as? HTTPURLResponse else {
                if !silent { lastStatus = HostClientError.emptyResponse.localizedDescription }
                return
            }
            if http.statusCode == 304 {
                pruneExpiredLocalItems(token: token)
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
                pruneExpiredLocalItems(token: token)
            } else if let remoteItems = decoded.items {
                let validWire = filterUnexpiredWire(remoteItems).filter { $0.enc_v == 1 && !$0.ciphertext.isEmpty }
                wireItems = validWire
                items = decryptItems(validWire, token: token)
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
        guard let base = HostEndpoint.base(config.hostURL) else {
            let msg = HostClientError.invalidHostURL.localizedDescription
            lastStatus = msg
            return (false, msg)
        }

        let targetScope = scope
        let token = config.accessToken
        var req = authorizedRequest(
            url: base.appendingPathComponent("v1/clipboard"),
            method: "POST",
            token: token,
            client: client
        )
        do {
            let encrypted = try ClipboardCrypto.encrypt(text, token: token)
            let payload = ClipboardPushRequest(
                enc_v: 1,
                ciphertext: encrypted.ciphertext,
                hash: encrypted.hash,
                device_id: deviceID,
                device_name: deviceName
            )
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
            if let remoteVer = decoded.version {
                version = max(version, remoteVer)
            }
            if let pushed = decoded.item {
                let normalizedWire = WireClipboardItem(
                    id: pushed.id,
                    enc_v: pushed.enc_v == 0 ? 1 : pushed.enc_v,
                    ciphertext: pushed.ciphertext.isEmpty ? encrypted.ciphertext : pushed.ciphertext,
                    hash: pushed.hash.isEmpty ? encrypted.hash : pushed.hash,
                    device_id: pushed.device_id.isEmpty ? deviceID : pushed.device_id,
                    device_name: pushed.device_name.isEmpty ? deviceName : pushed.device_name,
                    ts: pushed.ts > 0 ? pushed.ts : Int(Date().timeIntervalSince1970),
                    expires_at: pushed.expires_at
                )
                var updatedWire = wireItems.filter { existing in
                    if existing.id == normalizedWire.id { return false }
                    if !normalizedWire.hash.isEmpty && existing.hash == normalizedWire.hash { return false }
                    return true
                }
                updatedWire.insert(normalizedWire, at: 0)
                wireItems = Array(filterUnexpiredWire(updatedWire).prefix(20))
                items = decryptItems(wireItems, token: token)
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
                wireItems.removeAll { $0.id == id }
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
            wireItems = []
            items = []
            saveCache()
            lastStatus = "已清空云端剪贴板"
        } catch {
            lastStatus = error.localizedDescription
        }
    }

    // MARK: - Helpers & Encrypted Local Cache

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

    private static func makePreview(_ text: String, maxLength: Int = 120) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.count <= maxLength {
            return normalized
        }
        return String(normalized.prefix(maxLength)) + "…"
    }

    private func filterUnexpiredWire(_ list: [WireClipboardItem]) -> [WireClipboardItem] {
        let now = Int(Date().timeIntervalSince1970)
        return list.filter { $0.expires_at <= 0 || $0.expires_at > now }
    }

    private func decryptItems(_ list: [WireClipboardItem], token: String) -> [SyncedClipboardItem] {
        list.compactMap { wire in
            guard wire.enc_v == 1, !wire.ciphertext.isEmpty else { return nil }
            guard let plain = ClipboardCrypto.decrypt(wire.ciphertext, token: token) else { return nil }
            return SyncedClipboardItem(
                id: wire.id,
                text: plain,
                preview: Self.makePreview(plain),
                hash: wire.hash,
                device_id: wire.device_id,
                device_name: wire.device_name,
                ts: wire.ts,
                expires_at: wire.expires_at
            )
        }
    }

    private func pruneExpiredLocalItems(token: String) {
        let filtered = filterUnexpiredWire(wireItems)
        if filtered.count != wireItems.count {
            wireItems = filtered
            items = decryptItems(filtered, token: token)
            saveCache()
        }
    }

    private func reloadCacheIfChanged(token: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
              let modDate = attrs[.modificationDate] as? Date else {
            return
        }
        if lastLoadedModDate == nil || modDate > lastLoadedModDate! {
            loadCache(token: token)
        }
    }

    private func loadCache(token: String) {
        guard let data = try? Data(contentsOf: cacheURL),
              let payload = try? JSONDecoder().decode(ClipboardCachePayload.self, from: data) else {
            return
        }
        let unexpired = filterUnexpiredWire(payload.items)
        let validWire = unexpired.filter { $0.enc_v == 1 && !$0.ciphertext.isEmpty }
        let hadLegacy = validWire.count != unexpired.count
        version = hadLegacy ? 0 : payload.version
        wireItems = validWire
        items = decryptItems(validWire, token: token)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            lastLoadedModDate = modDate
        }
    }

    private func saveCache() {
        let dir = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = ClipboardCachePayload(version: version, items: wireItems)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
               let modDate = attrs[.modificationDate] as? Date {
                lastLoadedModDate = modDate
            }
        }
    }
}
