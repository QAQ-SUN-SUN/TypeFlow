import CryptoKit
import Foundation
import Security

/// The key never leaves the user's login keychain in plaintext on disk.
/// The queue can exceed the size of a Keychain item, so seal the entire batch locally.
final class LearningQueueStorage {
    private let file: URL
    private var key: SymmetricKey?

    init(file: URL = URL.applicationSupportDirectory.appending(path: "TypeFlow/pending-learning.v1"), key: SymmetricKey? = nil) {
        self.file = file
        self.key = key
    }

    private func encryptionKey() throws -> SymmetricKey {
        if let key { return key }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.local.inputmethod.TypeFlow.learning",
            kSecAttrAccount as String: "offline-events-v1",
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        let loaded: SymmetricKey
        if status == errSecItemNotFound {
            loaded = SymmetricKey(size: .bits256)
            var add = query
            add.removeValue(forKey: kSecUseAuthenticationUI as String)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecValueData as String] = loaded.withUnsafeBytes { Data($0) }
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
        } else {
            guard status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 else {
                throw CocoaError(.fileReadNoPermission)
            }
            loaded = SymmetricKey(data: bytes)
        }
        key = loaded
        return loaded
    }

    func load(scope: String) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let data = try AES.GCM.open(box, using: encryptionKey(), authenticating: Data(scope.utf8))
        return try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
    }

    func save(_ events: [[String: Any]], scope: String) throws {
        if events.isEmpty {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        let data = try JSONSerialization.data(withJSONObject: events)
        let box = try AES.GCM.seal(data, using: encryptionKey(), authenticating: Data(scope.utf8))
        guard let bytes = box.combined else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }
}
