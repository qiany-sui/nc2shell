import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class TransferRecoveryManagerTests: XCTestCase {
    @MainActor
    func testAbandonedTaskCannotBeAcquiredForResume() async throws {
        let (root, store, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        try store.markCleanupStarted(record.id)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        await assertRejected { try await manager.acquire(record.id, profile: profile).ready() }
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    private func assertRejected(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("应在登记或领取阶段拒绝任务", file: file, line: line)
        } catch {}
    }

    private func fixture() throws -> (URL, TransferRecoveryStore, ConnectionProfile, RecoverableTransfer) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2-recovery-manager-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let profile = ConnectionProfile(name: "恢复测试", host: "example.test", username: "nc")
        let record = RecoverableTransfer(account: TransferRecoveryAccount(profile: profile), name: "资料", direction: .upload,
                                        roots: [.init(localPath: root.appendingPathComponent("资料").path, remotePath: "/srv/资料")])
        return (root, TransferRecoveryStore(directoryURL: root.appendingPathComponent("records")), profile, record)
    }

    @MainActor
    func testInterruptedRecordReloadsWithoutAutomaticallyClaimingOrExecuting() async throws {
        let (root, store, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = TransferRecoveryManager(store: store)
        await first.waitForUpdates()
        let ticket = try first.register(record)
        XCTAssertEqual(first.activeIDs, [record.id])
        XCTAssertTrue(first.pendingRecords.isEmpty)
        await first.finish(ticket, completed: false)
        let relaunched = TransferRecoveryManager(store: store)
        await relaunched.waitForUpdates()
        XCTAssertEqual(relaunched.pendingRecords, [record])
        XCTAssertTrue(relaunched.activeIDs.isEmpty)
        let resumed = try relaunched.acquire(record.id, profile: profile)
        try await resumed.ready()
        await relaunched.finish(resumed, completed: true)
        XCTAssertTrue(try store.load().isEmpty)
    }

    @MainActor
    func testRegisteredTasksRequireTheirCheckpointButLegacyQueueCanStartWithoutOne() async throws {
        for attributes in [TransferAttributeOptions(), .init(preservePermissions: true)] {
            let (root, store, _, template) = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let task = RecoverableTransfer(account: template.account, name: template.name, direction: .upload,
                                           roots: template.roots, attributes: attributes)
            let profile = ConnectionProfile(id: task.account.profileID, name: "fixture", host: task.account.host, username: task.account.username)
            let manager = TransferRecoveryManager(store: store)
            await manager.waitForUpdates()
            let ticket = try manager.register(task)
            await manager.finish(ticket, completed: false)
            let file = store.checkpointURL(for: task.id)
            let descriptor = file.deletingLastPathComponent().appendingPathComponent("task.json")
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: descriptor)) as? [String: Any])
            XCTAssertEqual(json["requiresCheckpoint"] as? Bool, true)
            let cp = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual(cp["version"] as? Int, attributes.isEnabled ? 3 : 1)
            XCTAssertEqual((cp["roots"] as? [String: Any])?.count, 0)
            XCTAssertEqual((cp["records"] as? [String: Any])?.count, 0)
            try FileManager.default.removeItem(at: file)
            let restarted = TransferRecoveryManager(store: store)
            await restarted.waitForUpdates()
            await assertRejected { try await restarted.acquire(task.id, profile: profile).ready() }
            XCTAssertTrue(restarted.activeIDs.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertThrowsError(try store.save(task))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            json.removeValue(forKey: "requiresCheckpoint")
            try JSONSerialization.data(withJSONObject: json).write(to: descriptor)
            let legacy = TransferRecoveryManager(store: store)
            await legacy.waitForUpdates()
            if attributes.isEnabled {
                await assertRejected { try await legacy.acquire(task.id, profile: profile).ready() }
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            } else {
                let recovered = try legacy.acquire(task.id, profile: profile)
                let paths = task.roots.map { TransferCheckpoint.canonicalLocal($0.localPath) }
                _ = try await legacy.checkpoint(recovered, binding: paths)
                let initial = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                XCTAssertEqual(initial["version"] as? Int, 1)
                XCTAssertEqual((initial["roots"] as? [String: Any])?.count, 1)
                await legacy.finish(recovered, completed: false)
            }
        }
    }

    @MainActor
    func testRegistrationStopsBeforeTaskPublicationWhenCheckpointCannotBeCreated() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = store.checkpointURL(for: record.id)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        await assertRejected { try await manager.register(record).ready() }
        XCTAssertTrue(try store.load().isEmpty)
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    func testAcquireRejectsReplacementOfDisplayedTaskWithSameIdentifier() async throws {
        let (root, store, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let replacement = RecoverableTransfer(id: record.id, account: record.account, name: record.name,
                                              direction: record.direction,
                                              roots: [.init(localPath: record.roots[0].localPath, remotePath: "/different")])
        try store.save(replacement)
        await assertRejected { try await manager.acquire(record.id, profile: profile).ready() }
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertEqual(try store.load(), [replacement])
    }

    @MainActor
    func testCompletionCannotDeleteDescriptorReplacedWhileRunning() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let ticket = try manager.register(record)
        try await ticket.ready()
        let replacement = RecoverableTransfer(id: record.id, account: record.account, name: "other", direction: record.direction,
                                              roots: [.init(localPath: record.roots[0].localPath, remotePath: "/different")])
        try store.save(replacement)
        await manager.finish(ticket, completed: true)
        XCTAssertEqual(try store.load(), [replacement])
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertNotNil(manager.error)
    }

    @MainActor
    func testStartupReadErrorStopsNewRegistrationsUntilTheCatalogCanBeVerified() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        let invalid = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
        let original = try Data(contentsOf: invalid)
        try Data("broken".utf8).write(to: invalid)
        let manager = TransferRecoveryManager(store: store)
        let next = RecoverableTransfer(account: record.account, name: "next", direction: record.direction, roots: record.roots)
        await assertRejected { try await manager.register(next).ready() }
        XCTAssertNotNil(manager.error)
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.checkpointURL(for: next.id).path))
        try original.write(to: invalid)
        manager.refresh()
        await manager.waitForUpdates()
        XCTAssertNil(manager.error)
        let ticket = try manager.register(next)
        try await ticket.ready()
        await manager.finish(ticket, completed: false)
        XCTAssertEqual(manager.pendingRecords, [record, next])
    }

    @MainActor
    func testRegisterChecksBytesOfPreviouslyVerifiedDescriptorsEvenWhenSizeAndDateMatch() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        let manager = TransferRecoveryManager(store: store)
        let another = RecoverableTransfer(account: record.account, name: "another", direction: .upload, roots: record.roots)
        let ticket = try manager.register(another)
        try await ticket.ready()
        await manager.finish(ticket, completed: false)
        let descriptor = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
        let before = try Data(contentsOf: descriptor)
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: descriptor.path)[.modificationDate] as? Date)
        let after = Data(String(decoding: before, as: UTF8.self).replacingOccurrences(of: "资料", with: "其他").utf8)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(before.count, after.count)
        let handle = try FileHandle(forWritingTo: descriptor)
        try handle.write(contentsOf: after)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: descriptor.path)

        let next = RecoverableTransfer(account: record.account, name: "next", direction: .upload, roots: record.roots)
        await assertRejected { try await manager.register(next).ready() }
        XCTAssertNil(try store.load(id: next.id))
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: descriptor), after)
    }

    @MainActor
    func testRegistrationCannotOverwriteExistingDescriptorWithSameID() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let other = RecoverableTransfer(id: record.id, account: record.account, name: "replacement", direction: record.direction,
                                        roots: [.init(localPath: record.roots[0].localPath, remotePath: "/different")])
        await assertRejected { try await manager.register(other).ready() }
        XCTAssertEqual(try store.load(), [record])
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    func testAccountAndLeasePreventDuplicateOrStaleRecovery() async throws {
        let (root, store, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let first = try manager.register(record)
        try await first.ready()
        await assertRejected { try await manager.acquire(record.id, profile: profile).ready() }
        await assertRejected { try await manager.removeRecord(record) }
        await manager.finish(first, completed: false)
        var other = profile; other.username = "different"
        await assertRejected { try await manager.acquire(record.id, profile: other).ready() }
        let second = try manager.acquire(record.id, profile: profile)
        try await second.ready()
        await manager.finish(first, completed: true)
        XCTAssertEqual(manager.activeIDs, [record.id], "旧回调不能释放新任务的占用或删除记录")
        XCTAssertEqual(try store.load(), [record])
        await manager.finish(second, completed: true)
        XCTAssertTrue(manager.records.isEmpty)
    }

    @MainActor
    func testCorruptRecordIsVisibleAsErrorAndCannotBeClaimedOrOverwritten() async throws {
        let (root, store, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        let url = store.directoryURL.appendingPathComponent(record.id.uuidString).appendingPathComponent("task.json")
        try Data("broken".utf8).write(to: url)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        XCTAssertNotNil(manager.error)
        await assertRejected { try await manager.acquire(record.id, profile: profile).ready() }
        await assertRejected { try await manager.register(record).ready() }
        XCTAssertEqual(try String(contentsOf: url), "broken")
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    func testRemoveRecoveryDescriptionKeepsUserFilesAndCheckpoint() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let ticket = try manager.register(record)
        await manager.finish(ticket, completed: false)
        let source = URL(fileURLWithPath: record.roots[0].localPath)
        try Data("source".utf8).write(to: source)
        let checkpoint = store.checkpointURL(for: record.id)
        try Data("checkpoint".utf8).write(to: checkpoint)
        try await manager.removeRecord(record)
        XCTAssertTrue(manager.pendingRecords.isEmpty)
        XCTAssertEqual(try String(contentsOf: source), "source")
        XCTAssertEqual(try String(contentsOf: checkpoint), "checkpoint")
    }
}
