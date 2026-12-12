import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The key never leaves the user's login keychain in plaintext on disk.
/// The queue can exceed the size of a Keychain item, so seal the entire batch locally.
final class LearningQueueStorage {
    private let file: URL
    private var key: SymmetricKey?
    private let keyProvider: () throws -> SymmetricKey
    private var keyUnavailable = false
    private static let interactionLock = NSLock()

    init(file: URL = AppEnvironment.dataDirectory.appending(path: "pending-learning.v1"), key: SymmetricKey? = nil,
         keyProvider: @escaping () throws -> SymmetricKey = LearningQueueStorage.readOrCreateKey) {
        self.file = file
        self.key = key
        self.keyProvider = keyProvider
    }

    private func encryptionKey() throws -> SymmetricKey {
        if let key { return key }
        guard !keyUnavailable else { throw CocoaError(.fileReadNoPermission) }
        do {
            let loaded = try Self.withoutKeychainUI(keyProvider)
            key = loaded
            return loaded
        } catch {
            // Do not repeat a failed request on every keystroke.
            keyUnavailable = true
            throw error
        }
    }

    // Existing queues use the file-based login keychain. Its ACL prompts can
    // ignore LAContext, especially after an ad-hoc build changes identity.
    // Restrict UI only during this synchronous operation, never change an ACL.
    private static func withoutKeychainUI<T>(_ operation: () throws -> T) throws -> T {
        interactionLock.lock()
        defer { interactionLock.unlock() }
        var previous = DarwinBoolean(false)
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
            throw CocoaError(.fileReadNoPermission)
        }
        defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try operation()
    }

    private static func readOrCreateKey() throws -> SymmetricKey {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.local.inputmethod.TypeFlow.learning",
            kSecAttrAccount as String: "offline-events-v1",
            kSecUseAuthenticationContext as String: context
        ]
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        let loaded: SymmetricKey
        if status == errSecItemNotFound {
            loaded = SymmetricKey(size: .bits256)
            var add = query
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecValueData as String] = loaded.withUnsafeBytes { Data($0) }
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
        } else {
            guard status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 else {
                throw CocoaError(.fileReadNoPermission)
            }
            loaded = SymmetricKey(data: bytes)
        }
        return loaded
    }

    func load(scope: String) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let data = try AES.GCM.open(box, using: encryptionKey(), authenticating: Data(scope.utf8))
        return try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
    }

    func save(_ events: [[String: Any]], scope: String, discardPrevious: Bool = false) throws {
        // Acknowledging an in-memory batch cannot acknowledge a sealed batch we
        // never managed to load. Explicit revocation still clears the old file.
        if keyUnavailable && !discardPrevious { throw CocoaError(.fileReadNoPermission) }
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
