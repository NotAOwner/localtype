import CryptoKit
import Foundation
import Security

/// Encryption for data LocalType keeps on disk (the typing history). AES-GCM with a 256-bit key that is created on
/// first use and stored in the login Keychain, so the file on disk is unreadable without this Mac's Keychain.
enum Vault {
    private static let service = "io.github.ramirobuisan.localtype"
    private static let account = "history-key"
    private static let syncAccount = "sync-key"
    private static let cacheLock = NSLock()
    private static var cached: SymmetricKey?

    // Keep Security framework calls at the boundary. Tests use an in-memory store.
    struct KeyStore {
        typealias Fields = [String: Any]
        let read: (Fields) -> (OSStatus, Data?)
        let add: (Fields) -> OSStatus
        let update: (Fields, Fields) -> OSStatus

        private func query(_ name: String) -> Fields {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
             kSecAttrAccount as String: name]
        }

        private func lookup(_ name: String) -> (OSStatus, SymmetricKey?) {
            var request = query(name)
            request[kSecReturnData as String] = true
            let (status, data) = read(request)
            guard status == errSecSuccess, let data, data.count == 32 else { return (status, nil) }
            return (status, SymmetricKey(data: data))
        }

        private func insert(_ name: String, data: Data, label: String) -> OSStatus {
            var fields = query(name)
            fields[kSecValueData as String] = data
            fields[kSecAttrLabel as String] = label
            fields[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return add(fields)
        }

        func historyKey() -> SymmetricKey? {
            let (status, key) = lookup(account)
            // A locked or unreadable key must never be treated as a missing key.
            guard status == errSecItemNotFound else { return key }
            let created = SymmetricKey(size: .bits256)
            let result = insert(account, data: created.withUnsafeBytes { Data($0) }, label: "LocalType typing history key")
            if result == errSecDuplicateItem { return lookup(account).1 }
            return result == errSecSuccess ? created : nil
        }

        var syncKey: SymmetricKey? { lookup(syncAccount).1 }

        /// Checks Keychain metadata only, avoiding secret reads and authorization prompts during UI refreshes.
        var hasSyncKey: Bool {
            var request = query(syncAccount)
            request[kSecReturnAttributes as String] = true
            return read(request).0 == errSecSuccess
        }

        func setSyncKey(_ key: SymmetricKey) -> Bool {
            let data = key.withUnsafeBytes { Data($0) }
            // Update in place. If Keychain refuses the write, the previous key remains available.
            let status = update(query(syncAccount), [kSecValueData as String: data])
            guard status == errSecItemNotFound else { return status == errSecSuccess }
            let inserted = insert(syncAccount, data: data, label: "LocalType sync key")
            if inserted == errSecDuplicateItem {
                return update(query(syncAccount), [kSecValueData as String: data]) == errSecSuccess
            }
            return inserted == errSecSuccess
        }
    }

    private static let keychain = KeyStore(
        read: { query in
            var out: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &out)
            return (status, out as? Data)
        },
        add: { SecItemAdd($0 as CFDictionary, nil) },
        update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) }
    )

    static func key() -> SymmetricKey? {
        cacheLock.lock()
        if let cached {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        guard let loaded = keychain.historyKey() else { return nil }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached { return cached }
        cached = loaded
        return loaded
    }

    static var hasSyncKey: Bool { keychain.hasSyncKey }
    static var syncKey: SymmetricKey? { keychain.syncKey }
    static func setSyncKey(_ key: SymmetricKey) -> Bool { keychain.setSyncKey(key) }

    static func seal(_ data: Data, with key: SymmetricKey) -> Data? { try? AES.GCM.seal(data, using: key).combined }
    static func open(_ data: Data, with key: SymmetricKey) -> Data? {
        guard let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }
}
