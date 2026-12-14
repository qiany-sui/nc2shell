import XCTest
@testable import Nc2ShellCore

final class SavedConnectionTests: XCTestCase {
    func testSavingDuplicateProfileIDsLeavesOriginalConfigurationIntact() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let profile = ConnectionProfile(name: "fixture", host: "example.test")
        try store.save([profile])
        let original = try Data(contentsOf: store.fileURL)
        XCTAssertThrowsError(try store.save([profile, profile]))
        XCTAssertEqual(try Data(contentsOf: store.fileURL), original)
    }

    func testAccountsUseSSHUsernameBytesAndKeepFlatStorageKeys() throws {
        let profile = ConnectionProfile(name: "fixture", host: "fixture.test", username: "\u{e9}")
        var other = profile
        other.username = "e\u{301}"
        XCTAssertFalse(profile.hasSameCredentialAccount(as: other))
        let account = TransferRecoveryAccount(profile: profile)
        XCTAssertFalse(account.matches(other))
        let bookmark = RemoteDirectoryBookmark(path: "/folder", profile: profile)
        XCTAssertFalse(bookmark.belongs(to: other))
        let keys = Set(["profileID", "host", "port", "username"])
        let encoded = try JSONEncoder().encode(account)
        XCTAssertEqual(Set(try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any]).keys), keys)
        let raw = try JSONEncoder().encode(bookmark)
        XCTAssertEqual(Set(try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any]).keys), keys.union(["path"]))
        XCTAssertEqual(try JSONDecoder().decode(RemoteDirectoryBookmark.self, from: raw), bookmark)
    }

    func testLegacyProfileExplicitlyDefaultsToNotRememberingPassword() throws {
        let data = Data(#"{"id":"11111111-1111-1111-1111-111111111111","name":"旧连接","host":"example.test","port":22,"username":"nc","identityFile":""}"#.utf8)
        let profile = try JSONDecoder().decode(ConnectionProfile.self, from: data)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        XCTAssertEqual(object["rememberPassword"] as? Bool, false)
    }

    func testRememberingPasswordRequiresExplicitAccount() throws {
        let data = Data(#"{"id":"11111111-1111-1111-1111-111111111111","name":"连接","host":"example.test","port":22,"username":"","identityFile":"","rememberPassword":true}"#.utf8)
        let profile = try JSONDecoder().decode(ConnectionProfile.self, from: data)
        XCTAssertThrowsError(try profile.validated())
    }
}
