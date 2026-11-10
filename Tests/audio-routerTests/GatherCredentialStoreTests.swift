import XCTest
import Security
@testable import audio_router

final class GatherCredentialStoreTests: XCTestCase {
    private var query: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "test.gather",
        kSecAttrAccount as String: "test-account",
    ] }

    func testExistingCredentialUpdatesWithoutAddingOrDeleting() {
        var writes = 0
        let status = GatherSecretStore.upsert("replacement", query: query, update: { query, attributes in
            writes += 1
            XCTAssertEqual((query as NSDictionary)[kSecAttrService] as? String, "test.gather")
            XCTAssertEqual((attributes as NSDictionary)[kSecValueData] as? Data, Data("replacement".utf8))
            XCTAssertNil((attributes as NSDictionary)[kSecAttrAccessible]) // Preserve existing access policy.
            return errSecSuccess
        }, add: { _ in XCTFail("Must update the existing item"); return errSecDuplicateItem })
        XCTAssertEqual(status, errSecSuccess); XCTAssertEqual(writes, 1)
    }

    func testNewCredentialIsAddedOnlyWhenNotFound() {
        var added = false
        let status = GatherSecretStore.upsert("new", query: query, update: { _, _ in errSecItemNotFound }, add: { item in
            added = true
            XCTAssertEqual((item as NSDictionary)[kSecValueData] as? Data, Data("new".utf8))
            XCTAssertEqual((item as NSDictionary)[kSecAttrAccessible] as? String, kSecAttrAccessibleAfterFirstUnlock as String)
            return errSecSuccess
        })
        XCTAssertEqual(status, errSecSuccess); XCTAssertTrue(added)
    }

    func testDeniedOrLockedCredentialIsNotReplaced() {
        for failure in [errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled] {
            let status = GatherSecretStore.upsert("new", query: query, update: { _, _ in failure }, add: { _ in
                XCTFail("Must preserve the credential when access is denied"); return errSecSuccess
            })
            XCTAssertEqual(status, failure)
        }
    }

    func testConcurrentInsertRetriesUpdateOnce() {
        var updates = 0
        let status = GatherSecretStore.upsert("replacement", query: query, update: { _, _ in
            updates += 1; return updates == 1 ? errSecItemNotFound : errSecSuccess
        }, add: { _ in errSecDuplicateItem })
        XCTAssertEqual(status, errSecSuccess); XCTAssertEqual(updates, 2)
    }

    func testConcurrentInsertStillPreservesAnUpdateFailure() {
        var updates = 0
        let status = GatherSecretStore.upsert("replacement", query: query, update: { _, _ in
            updates += 1; return updates == 1 ? errSecItemNotFound : errSecAuthFailed
        }, add: { _ in errSecDuplicateItem })
        XCTAssertEqual(status, errSecAuthFailed); XCTAssertEqual(updates, 2)
    }
}
