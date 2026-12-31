import CryptoKit
import Security
import XCTest
@testable import LocalType

final class KeyStoreTests: XCTestCase {
    func testLockedOrInvalidHistoryKeyIsNeverReplaced() {
        let failures: [(OSStatus, Data?)] = [
            (errSecInteractionNotAllowed, nil), (errSecAuthFailed, nil),
            (errSecSuccess, nil), (errSecSuccess, Data(repeating: 0, count: 10)),
        ]
        for result in failures {
            let store = Vault.KeyStore(
                read: { _ in result },
                add: { _ in XCTFail("Attempted to replace the key"); return errSecParam },
                update: { _, _ in XCTFail("Attempted to update the key"); return errSecParam }
            )
            XCTAssertNil(store.historyKey())
            XCTAssertNil(store.syncKey)
        }
    }

    func testCreatingAHistoryKeyRequiresSuccessfulStorage() throws {
        var stored: Data?
        let store = Vault.KeyStore(
            read: { _ in (stored == nil ? errSecItemNotFound : errSecSuccess, stored) },
            add: { fields in
                XCTAssertEqual(fields[kSecAttrAccount as String] as? String, "history-key")
                stored = fields[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { _, _ in XCTFail("Unexpected update"); return errSecParam }
        )
        let first = try XCTUnwrap(store.historyKey())
        XCTAssertEqual(first.bitCount, 256)
        XCTAssertEqual(store.historyKey(), first)

        let locked = Vault.KeyStore(read: { _ in (errSecItemNotFound, nil) },
                                    add: { _ in errSecInteractionNotAllowed }, update: store.update)
        XCTAssertNil(locked.historyKey())
    }

    func testConcurrentFirstLaunchUsesTheKeyAlreadySaved() {
        let bytes = Data(repeating: 42, count: 32)
        var found = false
        let store = Vault.KeyStore(
            read: { _ in found ? (errSecSuccess, bytes) : (errSecItemNotFound, nil) },
            add: { _ in found = true; return errSecDuplicateItem },
            update: { _, _ in XCTFail("Unexpected update"); return errSecParam }
        )
        XCTAssertEqual(store.historyKey(), SymmetricKey(data: bytes))
    }

    func testChangingSyncKeyKeepsThePreviousKeyOnFailure() throws {
        var data: Data?, reject = false, additions = 0
        let store = Vault.KeyStore(
            read: { _ in (data == nil ? errSecItemNotFound : errSecSuccess, data) },
            add: { fields in
                additions += 1
                guard !reject else { return errSecAuthFailed }
                data = fields[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { query, fields in
                XCTAssertEqual(query[kSecAttrAccount as String] as? String, "sync-key")
                guard data != nil else { return errSecItemNotFound }
                guard !reject else { return errSecInteractionNotAllowed }
                data = fields[kSecValueData as String] as? Data
                return errSecSuccess
            }
        )
        let original = SymmetricKey(size: .bits256)
        let replacement = SymmetricKey(size: .bits256)
        reject = true
        XCTAssertFalse(store.setSyncKey(original))
        XCTAssertNil(store.syncKey)
        reject = false
        XCTAssertTrue(store.setSyncKey(original))
        reject = true
        XCTAssertFalse(store.setSyncKey(replacement))
        XCTAssertEqual(store.syncKey, original)
        XCTAssertEqual(additions, 2)
        reject = false
        XCTAssertTrue(store.setSyncKey(replacement))
        XCTAssertEqual(store.syncKey, replacement)
        XCTAssertEqual(additions, 2)
    }

    func testPassphraseReportsLengthAndStorageFailuresSeparately() throws {
        XCTAssertThrowsError(try Sync.setPassphrase("short") { _ in XCTFail("Unexpected write"); return false }) {
            XCTAssertEqual($0 as? Sync.PassphraseError, .tooShort)
        }
        XCTAssertThrowsError(try Sync.setPassphrase("sample text") { _ in false }) {
            XCTAssertEqual($0 as? Sync.PassphraseError, .keychain)
        }
        try Sync.setPassphrase("sample text") { $0.bitCount == 256 }
    }

    func testHasSyncKeyUsesMetadataOnlyAndNewItemsStayOnThisDevice() {
        var sawReturnData = false
        var sawReturnAttributes = false
        var accessibilityValues: [String] = []
        var stored: Data?
        var duplicateOnce = true
        let store = Vault.KeyStore(
            read: { query in
                if (query[kSecReturnData as String] as? Bool) == true { sawReturnData = true }
                if (query[kSecReturnAttributes as String] as? Bool) == true { sawReturnAttributes = true }
                return (stored == nil ? errSecItemNotFound : errSecSuccess, stored)
            },
            add: { fields in
                if let acc = fields[kSecAttrAccessible as String] as? String {
                    accessibilityValues.append(acc)
                }
                if duplicateOnce {
                    duplicateOnce = false
                    stored = Data(repeating: 1, count: 32)
                    return errSecDuplicateItem
                }
                stored = fields[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { _, fields in
                guard stored != nil else { return errSecItemNotFound }
                stored = fields[kSecValueData as String] as? Data
                return errSecSuccess
            }
        )
        XCTAssertFalse(store.hasSyncKey)
        XCTAssertTrue(sawReturnAttributes)
        XCTAssertFalse(sawReturnData)

        let replacement = SymmetricKey(size: .bits256)
        XCTAssertTrue(store.setSyncKey(replacement))
        XCTAssertTrue(store.hasSyncKey)
        XCTAssertFalse(sawReturnData)
        XCTAssertEqual(accessibilityValues, [kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String])
        XCTAssertEqual(store.syncKey, replacement)
        XCTAssertTrue(sawReturnData)
    }
}
