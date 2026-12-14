import XCTest
@testable import Nc2ShellCore

final class TransferCheckpointStateTests: XCTestCase {
    func testVersionOneAdmitsOriginalStatesButRejectsCrossedPhasesAndChoices() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("cp.json")
        let cp = try TransferCheckpoint(fileURL: url)
        let key = TransferCheckpoint.key(upload: true, source: "/from", requested: "/to")
        let file: [String: Any] = ["directory": false, "size": 8, "modified": 123]
        let record: [String: Any] = [
            "id": cp.identifier(for: key).uuidString, "source": "/from", "requested": "/to", "target": "/to",
            "upload": true, "canKeepBoth": true, "sourceSnapshot": file, "choice": "new", "phase": "prepared",
            "offset": 0, "bytes": 0, "skipped": 0
        ]
        func write(_ overrides: [String: Any]) throws -> Data {
            let updated = record.merging(overrides) { _, new in new }
            let document: [String: Any] = ["version": 1, "records": [key: updated], "roots": [key: ["/from", "/to"]]]
            let data = try JSONSerialization.data(withJSONObject: document)
            try data.write(to: url)
            return data
        }
        let valid: [[String: Any]] = [
            [:], ["phase": "copying"], ["phase": "installing", "previous": file, "choice": "replace"],
            ["phase": "complete", "result": file], ["phase": "skipped", "choice": "skip", "skipped": 1, "previous": file],
            ["phase": "copying", "choice": "keepBoth", "target": "/to (100001)"]
        ]
        for overrides in valid {
            let data = try write(overrides)
            XCTAssertNoThrow(try TransferCheckpoint(fileURL: url))
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
        let invalid: [[String: Any]] = [
            ["phase": "copying", "choice": "skip"], ["phase": "skipped"], ["phase": "not-a-phase"],
            ["choice": "replace"], ["phase": "complete"], ["phase": "copying", "result": file],
            ["choice": "keepBoth"], ["choice": "keepBoth", "target": "/to (100002)"],
            ["choice": "keepBoth", "target": "/to (2)", "canKeepBoth": false], ["offset": 9],
            ["phase": "merging", "choice": "merge", "previous": file]
        ]
        for overrides in invalid {
            let data = try write(overrides)
            XCTAssertThrowsError(try TransferCheckpoint(fileURL: url), "\(overrides)")
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testCopyNameUsesSingleRangeAndPreservesExtensionAndUnicodeBytes() throws {
        let copies = CopyName("caf\u{e9} (2).tar.gz", directory: false)
        XCTAssertEqual(try copies.available(in: "/a") { $0.hasSuffix(" (2).gz") }, "/a/caf\u{e9} (2).tar (3).gz")
        XCTAssertTrue(copies.matches("caf\u{e9} (2).tar (100001).gz"))
        for invalid in ["1", "02", "-2", "+2", "0", "100002", "9999999999999999999999999999999"] {
            XCTAssertFalse(copies.matches("caf\u{e9} (2).tar (\(invalid)).gz"))
        }
        XCTAssertFalse(copies.matches("cafe\u{301} (2).tar (2).gz"))
        XCTAssertTrue(CopyName("x.zip", directory: true).matches("x.zip (2)"))
        XCTAssertTrue(CopyName(".env", directory: false).matches(".env (2)"))
    }
}
