import AppKit
import Combine
import CryptoKit
import Foundation

public enum ClipboardCrypto {
    public static let version: Int = 1

    public static func deriveKey(token: String) -> SymmetricKey {
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = "typeflow-clipboard-e2ee-v1\n" + (secret.isEmpty ? "local-default" : secret)
        return SymmetricKey(data: SHA256.hash(data: Data(seed.utf8)))
    }

    public static func encrypt(_ text: String, token: String) throws -> (ciphertext: String, hash: String) {
        let key = deriveKey(token: token)
        let plainData = Data(text.utf8)
        let sealed = try AES.GCM.seal(plainData, using: key)
        guard let combined = sealed.combined else {
            throw CryptoKitError.underlyingCoreCryptoError(error: -1)
        }
        let ciphertext = combined.base64EncodedString()
        let mac = HMAC<SHA256>.authenticationCode(for: plainData, using: key)
        let hash = mac.map { String(format: "%02x", $0) }.joined()
        return (ciphertext: ciphertext, hash: hash)
    }

    public static func decrypt(_ ciphertext: String, token: String) -> String? {
        guard let raw = Data(base64Encoded: ciphertext), raw.count >= 28 else { return nil }
        let key = deriveKey(token: token)
        guard let box = try? AES.GCM.SealedBox(combined: raw),
              let plain = try? AES.GCM.open(box, using: key) else {
            return nil
        }
        return String(data: plain, encoding: .utf8)
    }

    public static func hmacHex(_ text: String, token: String) -> String {
        let key = deriveKey(token: token)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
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
        preview: String? = nil,
        hash: String = "",
        device_id: String = "",
        device_name: String = "",
        ts: Int = 0,
        expires_at: Int = 0
    ) {
        self.id = id
        self.text = text
        self.preview = preview ?? Self.makePreview(text)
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
        let id = try c.decode(String.self, forKey: .id)
        let text = try c.decode(String.self, forKey: .text)
        self.id = id
        self.text = text
        self.preview = try c.decodeIfPresent(String.self, forKey: .preview) ?? Self.makePreview(text)
        self.hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
        self.device_id = try c.decodeIfPresent(String.self, forKey: .device_id) ?? ""
        self.device_name = try c.decodeIfPresent(String.self, forKey: .device_name) ?? ""
        self.ts = try c.decodeIfPresent(Int.self, forKey: .ts) ?? 0
        self.expires_at = try c.decodeIfPresent(Int.self, forKey: .expires_at) ?? 0
    }

    public var singleLineSummary: String {
        let raw = preview.isEmpty ? text : preview
        return Self.makePreview(raw)
    }

    public func truncatedSummary(limit: Int = 28) -> String {
        let flat = singleLineSummary
        guard flat.count > limit else { return flat }
        return String(flat.prefix(max(1, limit))) + "…"
    }

    private static func makePreview(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed
    }
}

public struct EncryptedClipboardItem: Codable, Identifiable, Equatable {
    public let id: String
    public let enc_v: Int
    public let ciphertext: String
    public let hash: String
    public let device_id: String
    public let device_name: String
    public let ts: Int
    public let expires_at: Int

    enum CodingKeys: String, CodingKey {
        case id, enc_v, ciphertext, hash, device_id, device_name, ts, expires_at
    }

    public init(
        id: String,
        enc_v: Int = ClipboardCrypto.version,
        ciphertext: String,
        hash: String = "",
        device_id: String = "",
        device_name: String = "",
        ts: Int = 0,
        expires_at: Int = 0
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

    public init(from decoder: Decoder) throws {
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

    public func decrypted(token: String) -> SyncedClipboardItem? {
        guard enc_v == ClipboardCrypto.version,
              !ciphertext.isEmpty,
              let plainText = ClipboardCrypto.decrypt(ciphertext, token: token) else {
            return nil
        }
        let resolvedHash = hash.isEmpty ? ClipboardCrypto.hmacHex(plainText, token: token) : hash
        return SyncedClipboardItem(
            id: id,
            text: plainText,
            preview: nil,
            hash: resolvedHash,
            device_id: device_id,
            device_name: device_name,
            ts: ts,
            expires_at: expires_at
        )
    }
}

public struct ClipboardListResponse: Codable, Equatable {
    public let ok: Bool
    public let not_modified: Bool
    public let version: Int
    public let items: [EncryptedClipboardItem]

    enum CodingKeys: String, CodingKey {
        case ok, not_modified, version, items
    }

    public init(ok: Bool = true, not_modified: Bool = false, version: Int = 0, items: [EncryptedClipboardItem] = []) {
        self.ok = ok
        self.not_modified = not_modified
        self.version = version
        self.items = items
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.not_modified = try c.decodeIfPresent(Bool.self, forKey: .not_modified) ?? false
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        self.items = try c.decodeIfPresent([EncryptedClipboardItem].self, forKey: .items) ?? []
    }
}

public struct ClipboardPushResponse: Codable, Equatable {
    public let ok: Bool
    public let version: Int
    public let item: EncryptedClipboardItem?

    enum CodingKeys: String, CodingKey {
        case ok, version, item
    }

    public init(ok: Bool = true, version: Int = 0, item: EncryptedClipboardItem? = nil) {
        self.ok = ok
        self.version = version
        self.item = item
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        self.item = try c.decodeIfPresent(EncryptedClipboardItem.self, forKey: .item)
    }
}

private struct ClipboardDeleteResponse: Codable {
    let ok: Bool?
    let version: Int?
    let deleted_id: String?
}

private struct ClipboardClearResponse: Codable {
    let ok: Bool?
    let version: Int?
    let cleared: Int?
}

@MainActor
protocol ClipboardPasteboardAdapter: AnyObject {
    var changeCount: Int { get }
    var types: [NSPasteboard.PasteboardType] { get }
    func readString() -> String?
    @discardableResult
    func writeString(_ text: String) -> Int
}

@MainActor
private final class SystemClipboardPasteboard: ClipboardPasteboardAdapter {
    var changeCount: Int { NSPasteboard.general.changeCount }
    var types: [NSPasteboard.PasteboardType] { NSPasteboard.general.types ?? [] }
    func readString() -> String? { NSPasteboard.general.string(forType: .string) }
    @discardableResult
    func writeString(_ text: String) -> Int {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        return pb.changeCount
    }
}

@MainActor
public final class ClipboardSyncClient: ObservableObject {
    public static let shared = ClipboardSyncClient()

    @Published public private(set) var items: [SyncedClipboardItem] = []
    @Published public private(set) var lastStatus: String = "未同步"
    @Published public private(set) var isSyncing: Bool = false

    nonisolated static let transientPasteboardTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
    ]

    private let session: URLSession
    private let pasteboard: ClipboardPasteboardAdapter
    private let configProvider: () -> TypeFlowConfig
    private let nowProvider: () -> Int
    private let deviceName: String
    private var scope: String
    private var currentVersion: Int = 0
    private var hasCompletedInitialSync = false
    private var lastAppliedChangeCount: Int = 0
    private var lastSyncedHash: String = ""
    private var loopTask: Task<Void, Never>?

    var deviceID: String {
        let key = "com.local.inputmethod.TypeFlow.clipboardDevice.\(scope)"
        if let id = AppEnvironment.defaults.string(forKey: key), !id.isEmpty { return id }
        let id = "macos-" + UUID().uuidString.lowercased()
        AppEnvironment.defaults.set(id, forKey: key)
        return id
    }

    init(
        session: URLSession? = nil,
        pasteboard: ClipboardPasteboardAdapter? = nil,
        configProvider: @escaping () -> TypeFlowConfig = { ConfigStore.shared.config },
        deviceName: String? = nil,
        nowProvider: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }
    ) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        self.session = session ?? URLSession(configuration: cfg, delegate: HostRedirectPolicy(), delegateQueue: nil)
        self.pasteboard = pasteboard ?? SystemClipboardPasteboard()
        self.configProvider = configProvider
        self.deviceName = deviceName ?? Host.current().localizedName ?? "Mac"
        self.nowProvider = nowProvider
        self.scope = configProvider().learningScope
        self.lastAppliedChangeCount = self.pasteboard.changeCount
    }

    func configure(_ next: TypeFlowConfig) {
        let nextScope = next.learningScope
        if scope != nextScope {
            scope = nextScope
            items = []
            currentVersion = 0
            hasCompletedInitialSync = false
            lastSyncedHash = ""
            lastAppliedChangeCount = pasteboard.changeCount
            lastStatus = "未同步"
        } else if !next.useHostServer || !next.enableClipboardSync {
            lastAppliedChangeCount = pasteboard.changeCount
        }
    }

    public func start() {
        guard loopTask == nil else { return }
        lastAppliedChangeCount = pasteboard.changeCount
        loopTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                let cfg = self.configProvider()
                if cfg.useHostServer && cfg.enableClipboardSync {
                    await self.pollLocalClipboardIfChanged(config: cfg)
                    if tick % 2 == 0 {
                        await self.syncNow(force: false)
                    }
                } else {
                    self.lastAppliedChangeCount = self.pasteboard.changeCount
                }
                tick += 1
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    public func syncNow(force: Bool = false) async {
        let cfg = configProvider()
        guard cfg.useHostServer else {
            if force { lastStatus = "请先开启自建主机中转服务" }
            return
        }
        guard cfg.enableClipboardSync || force else { return }
        guard !isSyncing else { return }
        guard let base = HostEndpoint.base(cfg.hostServerURL) else {
            if force { lastStatus = HostSyncError.invalidHostURL.localizedDescription }
            return
        }
        let activeScope = cfg.learningScope
        if scope != activeScope {
            configure(cfg)
        }

        isSyncing = true
        defer { isSyncing = false }

        var comps = URLComponents(url: base.appendingPathComponent("v1/clipboard"), resolvingAgainstBaseURL: false)
        let sinceValue = force ? 0 : currentVersion
        comps?.queryItems = [
            URLQueryItem(name: "since", value: "\(sinceValue)"),
            URLQueryItem(name: "limit", value: "20")
        ]
        guard let url = comps?.url else {
            if force { lastStatus = HostSyncError.invalidHostURL.localizedDescription }
            return
        }

        let req = authorizedRequest(url: url, method: "GET", token: cfg.hostAccessToken)
        do {
            let (data, response) = try await session.data(for: req)
            guard scope == activeScope else { return }
            guard let http = response as? HTTPURLResponse else {
                if force { lastStatus = "同步失败：无响应" }
                return
            }
            guard (200...299).contains(http.statusCode) else {
                if force {
                    let body = String(data: data, encoding: .utf8) ?? ""
                    lastStatus = HostSyncError.httpError(http.statusCode, body).localizedDescription
                }
                return
            }
            let decoded = try JSONDecoder().decode(ClipboardListResponse.self, from: data)
            guard decoded.ok else { return }

            let wasInitial = !hasCompletedInitialSync
            let previousVersion = currentVersion
            hasCompletedInitialSync = true

            let decryptedItems = decoded.items.compactMap { $0.decrypted(token: cfg.hostAccessToken) }

            if !decoded.not_modified && (force || decoded.version > currentVersion || (wasInitial && !decryptedItems.isEmpty)) {
                items = decryptedItems
                currentVersion = max(currentVersion, decoded.version)

                if let newest = items.first, newest.device_id != deviceID {
                    let newestHash = newest.hash.isEmpty
                        ? ClipboardCrypto.hmacHex(newest.text, token: cfg.hostAccessToken)
                        : newest.hash
                    let nowTs = nowProvider()
                    let isRecentOnFirstSync = wasInitial && (nowTs - newest.ts <= 120) && (newest.ts <= nowTs + 60)
                    let isNewerAfterInit = !wasInitial && decoded.version > previousVersion
                    if newestHash != lastSyncedHash && (isRecentOnFirstSync || isNewerAfterInit) {
                        applyRemoteTextToLocalPasteboard(newest.text, hash: newestHash)
                    }
                }
                let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
                lastStatus = "已同步 \(items.count) 条（\(timeStr)）"
            } else if force {
                let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
                lastStatus = "已是最新（\(items.count) 条，\(timeStr)）"
            }
        } catch {
            if force {
                lastStatus = "同步失败：\(error.localizedDescription)"
            }
        }
    }

    public func pushCurrentClipboard() async {
        let cfg = configProvider()
        guard cfg.useHostServer else {
            lastStatus = "请先开启自建主机中转服务"
            return
        }
        lastAppliedChangeCount = pasteboard.changeCount
        await pushPasteboardContents(config: cfg, allowSameHash: true, explicit: true)
    }

    public func copyItemToLocal(_ item: SyncedClipboardItem) {
        let token = configProvider().hostAccessToken
        let hash = item.hash.isEmpty ? ClipboardCrypto.hmacHex(item.text, token: token) : item.hash
        applyRemoteTextToLocalPasteboard(item.text, hash: hash)
        lastStatus = "已复制到本地剪贴板"
    }

    public func deleteItem(_ id: String) async {
        let cfg = configProvider()
        guard cfg.useHostServer, let base = HostEndpoint.base(cfg.hostServerURL) else {
            lastStatus = HostSyncError.invalidHostURL.localizedDescription
            return
        }
        let activeScope = cfg.learningScope
        let url = base.appendingPathComponent("v1/clipboard").appendingPathComponent(id)
        let req = authorizedRequest(url: url, method: "DELETE", token: cfg.hostAccessToken)
        do {
            let (data, response) = try await session.data(for: req)
            guard scope == activeScope else { return }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(data: data, encoding: .utf8) ?? ""
                lastStatus = HostSyncError.httpError(code, body).localizedDescription
                return
            }
            if let decoded = try? JSONDecoder().decode(ClipboardDeleteResponse.self, from: data),
               let version = decoded.version {
                currentVersion = max(currentVersion, version)
            }
            items.removeAll { $0.id == id }
            lastStatus = "已删除云端记录"
        } catch {
            lastStatus = "删除失败：\(error.localizedDescription)"
        }
    }

    public func clearAll() async {
        let cfg = configProvider()
        guard cfg.useHostServer, let base = HostEndpoint.base(cfg.hostServerURL) else {
            lastStatus = HostSyncError.invalidHostURL.localizedDescription
            return
        }
        let activeScope = cfg.learningScope
        let url = base.appendingPathComponent("v1/clipboard")
        let req = authorizedRequest(url: url, method: "DELETE", token: cfg.hostAccessToken)
        do {
            let (data, response) = try await session.data(for: req)
            guard scope == activeScope else { return }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(data: data, encoding: .utf8) ?? ""
                lastStatus = HostSyncError.httpError(code, body).localizedDescription
                return
            }
            if let decoded = try? JSONDecoder().decode(ClipboardClearResponse.self, from: data),
               let version = decoded.version {
                currentVersion = max(currentVersion, version)
            }
            items = []
            lastStatus = "已清空云端剪贴板"
        } catch {
            lastStatus = "清空失败：\(error.localizedDescription)"
        }
    }

    func pollLocalClipboardIfChanged(config cfg: TypeFlowConfig) async {
        let currentCount = pasteboard.changeCount
        guard currentCount != lastAppliedChangeCount else { return }
        lastAppliedChangeCount = currentCount
        await pushPasteboardContents(config: cfg, allowSameHash: false, explicit: false)
    }

    private func pushPasteboardContents(config cfg: TypeFlowConfig, allowSameHash: Bool, explicit: Bool) async {
        if !explicit && Self.isTransientPasteboard(pasteboard.types) {
            return
        }
        guard let text = pasteboard.readString() else {
            if explicit { lastStatus = "当前剪贴板无纯文本内容" }
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4000).contains(trimmed.count), text.count <= 4000 else {
            if explicit { lastStatus = "剪贴板为空或超过 4000 字限制" }
            return
        }
        let token = cfg.hostAccessToken
        let hash = ClipboardCrypto.hmacHex(text, token: token)
        if !allowSameHash && hash == lastSyncedHash {
            return
        }

        guard let base = HostEndpoint.base(cfg.hostServerURL) else {
            if explicit { lastStatus = HostSyncError.invalidHostURL.localizedDescription }
            return
        }
        let activeScope = cfg.learningScope
        let url = base.appendingPathComponent("v1/clipboard")
        var req = authorizedRequest(url: url, method: "POST", token: token)
        do {
            let encrypted = try ClipboardCrypto.encrypt(text, token: token)
            let payload: [String: Any] = [
                "enc_v": ClipboardCrypto.version,
                "ciphertext": encrypted.ciphertext,
                "hash": encrypted.hash,
                "device_id": deviceID,
                "device_name": deviceName
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, response) = try await session.data(for: req)
            guard scope == activeScope else { return }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                if explicit {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let body = String(data: data, encoding: .utf8) ?? ""
                    lastStatus = HostSyncError.httpError(code, body).localizedDescription
                }
                return
            }
            let decoded = try JSONDecoder().decode(ClipboardPushResponse.self, from: data)
            guard decoded.ok else { return }
            let finalHash = (decoded.item?.hash.isEmpty == false ? decoded.item?.hash : nil) ?? encrypted.hash
            lastSyncedHash = finalHash
            currentVersion = max(currentVersion, decoded.version)
            hasCompletedInitialSync = true
            if let wireItem = decoded.item {
                let localItem = wireItem.decrypted(token: token) ?? SyncedClipboardItem(
                    id: wireItem.id,
                    text: text,
                    preview: nil,
                    hash: finalHash,
                    device_id: wireItem.device_id.isEmpty ? deviceID : wireItem.device_id,
                    device_name: wireItem.device_name.isEmpty ? deviceName : wireItem.device_name,
                    ts: wireItem.ts,
                    expires_at: wireItem.expires_at
                )
                items.removeAll { $0.id == localItem.id || (!localItem.hash.isEmpty && $0.hash == localItem.hash) }
                items.insert(localItem, at: 0)
                if items.count > 20 {
                    items = Array(items.prefix(20))
                }
            } else {
                await syncNow(force: true)
            }
            let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            lastStatus = "已加密推送到云端（\(timeStr)）"
        } catch {
            if explicit {
                lastStatus = "推送失败：\(error.localizedDescription)"
            }
        }
    }

    private func applyRemoteTextToLocalPasteboard(_ text: String, hash: String) {
        lastSyncedHash = hash
        lastAppliedChangeCount = pasteboard.writeString(text)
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

    nonisolated static func isTransientPasteboard(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        types.contains { transientPasteboardTypes.contains($0) }
    }
}
