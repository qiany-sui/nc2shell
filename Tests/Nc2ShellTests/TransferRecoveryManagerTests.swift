import XCTest
import Combine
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
            XCTAssertEqual(json["checkpointFormat"] as? Int, 4)
            XCTAssertEqual(cp["version"] as? Int, 4)
            XCTAssertEqual(cp["sequence"] as? Int, 0)
            XCTAssertEqual(try store.checkpoint(for: task).attributes, attributes)
            try FileManager.default.removeItem(at: file)
            let restarted = TransferRecoveryManager(store: store)
            await restarted.waitForUpdates()
            await assertRejected { try await restarted.acquire(task.id, profile: profile).ready() }
            XCTAssertTrue(restarted.activeIDs.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertThrowsError(try store.save(task))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            // 用独立的历史目录模拟尚未开始的旧版任务。v4 缺字段不能降级。
            let oldID = UUID()
            let old = store.directoryURL.appendingPathComponent(oldID.uuidString)
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
            json["id"] = oldID.uuidString
            json.removeValue(forKey: "requiresCheckpoint")
            json.removeValue(forKey: "checkpointFormat")
            try JSONSerialization.data(withJSONObject: json).write(to: old.appendingPathComponent("task.json"))
            let oldFile = old.appendingPathComponent("checkpoint.json")
            let legacy = TransferRecoveryManager(store: store)
            await legacy.waitForUpdates()
            if attributes.isEnabled {
                await assertRejected { try await legacy.acquire(oldID, profile: profile).ready() }
                XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
            } else {
                let recovered = try legacy.acquire(oldID, profile: profile)
                let paths = task.roots.map { TransferCheckpoint.canonicalLocal($0.localPath) }
                _ = try await legacy.checkpoint(recovered, binding: paths)
                let initial = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: oldFile)) as? [String: Any])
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
        let file = store.checkpointURL(for: record)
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
        XCTAssertThrowsError(try store.save(replacement))
        // 模拟不遵循协作锁的外部编辑，完成时仍须核对实际描述。
        let file = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
        try JSONEncoder().encode(replacement).write(to: file, options: .atomic)
        await manager.finish(ticket, completed: true)
        XCTAssertEqual(try store.load(), [replacement])
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertNotNil(manager.error)
    }

    @MainActor
    func testUnreadableCatalogStillStopsRegistration() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Data("not a directory".utf8)
        try original.write(to: store.directoryURL)
        let manager = TransferRecoveryManager(store: store)
        await assertRejected { try await manager.register(record).ready() }
        XCTAssertNotNil(manager.error)
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.directoryURL), original)
    }

    @MainActor
    func testBadTaskAtStartupDoesNotHideOrBlockUnrelatedRecords() async throws {
        let (root, store, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        let healthy = RecoverableTransfer(account: record.account, name: "healthy", direction: .download, roots: record.roots)
        try store.save(healthy)
        let invalid = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
        let original = try Data(contentsOf: invalid)
        try Data("broken".utf8).write(to: invalid)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.pendingRecords, [healthy])
        XCTAssertEqual(manager.issues[record.id]?.path, invalid.path)
        XCTAssertThrowsError(try store.load(), "Core 的公开入口仍应严格报错")
        let resume = try manager.acquire(healthy.id, profile: profile)
        try await resume.ready()
        await manager.finish(resume, completed: false)
        let next = RecoverableTransfer(account: record.account, name: "next", direction: record.direction, roots: record.roots)
        let ticket = try manager.register(next)
        try await ticket.ready()
        await manager.finish(ticket, completed: false)
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: invalid), Data("broken".utf8))
        XCTAssertFalse(try store.orphanedMetadata().contains { $0.id == record.id })
        try original.write(to: invalid)
        manager.refresh()
        await manager.waitForUpdates()
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.pendingRecords, [record, healthy, next])
        XCTAssertTrue(manager.issues.isEmpty)
    }

    @MainActor
    func testNewDamageDuringTransferDoesNotBlockRegistrationOrCompletion() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(record)
        let manager = TransferRecoveryManager(store: store)
        let active = RecoverableTransfer(account: record.account, name: "active", direction: .download, roots: record.roots)
        let running = try manager.register(active)
        try await running.ready()
        let file = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
        // 损坏描述内的 ID 恰好等于正常任务，必须按目录 ID 隔离。
        let mismatch = try JSONEncoder().encode(active)
        try mismatch.write(to: file, options: .atomic)
        let next = RecoverableTransfer(account: record.account, name: "next", direction: .upload, roots: record.roots)
        let ticket = try manager.register(next)
        do { try await ticket.ready() } catch { XCTFail("其他任务不应受损坏记录影响") }
        await manager.finish(running, completed: true)
        await manager.finish(ticket, completed: false)
        XCTAssertNil(try store.load(id: active.id))
        XCTAssertEqual(try Data(contentsOf: file), mismatch)
        XCTAssertEqual(manager.pendingRecords, [next])
        XCTAssertEqual(Set(manager.issues.keys), [record.id])
        XCTAssertTrue(manager.issues[record.id]?.reason.contains("不匹配") == true)
        XCTAssertNil(manager.error)
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    func testDescriptorDamagedAfterClaimIsIsolatedOnCheckpointReadOrCompletion() async throws {
        for completing in [false, true] {
            let (root, store, profile, record) = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            try store.save(record)
            let manager = TransferRecoveryManager(store: store)
            await manager.waitForUpdates()
            let ticket = try manager.acquire(record.id, profile: profile)
            try await ticket.ready()
            let file = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
            try Data("broken".utf8).write(to: file)
            if !completing { await assertRejected { _ = try await manager.checkpoint(ticket) } }
            await manager.finish(ticket, completed: completing)
            await manager.waitForUpdates()
            XCTAssertEqual(manager.issues[record.id]?.path, file.path)
            XCTAssertTrue(manager.records.isEmpty)
            XCTAssertTrue(manager.activeIDs.isEmpty)
            XCTAssertNil(manager.error)
            XCTAssertEqual(try Data(contentsOf: file), Data("broken".utf8))
        }
    }

    @MainActor
    func testLinkReplacingInvalidRecordBlocksFurtherRegistration() async throws {
        for symbolic in [true, false] {
            let (root, store, _, record) = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            try store.save(record)
            let file = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
            let bad = RecoverableTransfer(id: record.id, account: record.account, name: "bad", direction: .download, roots: [])
            try JSONEncoder().encode(bad).write(to: file)
            let manager = TransferRecoveryManager(store: store)
            await manager.waitForUpdates()
            XCTAssertNotNil(manager.issues[record.id])
            let target = root.appendingPathComponent("target")
            try FileManager.default.moveItem(at: file, to: target)
            if symbolic { try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target) }
            else { try FileManager.default.linkItem(at: target, to: file) }
            let next = RecoverableTransfer(account: record.account, name: "next", direction: .upload, roots: record.roots)
            await assertRejected { try await manager.register(next).ready() }
            XCTAssertNotNil(manager.error)
            XCTAssertNil(try store.load(id: next.id))
            XCTAssertTrue(manager.activeIDs.isEmpty)
            manager.refresh()
            await manager.waitForUpdates()
            XCTAssertNotNil(manager.error)
        }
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
    func testOrphanPreviewIsolatesCorruptManifestAndSkipsBusyTasks() async throws {
        let (root, store, _, damaged) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = RecoverableTransfer(account: damaged.account, name: "可清理", direction: .upload, roots: damaged.roots)
        for task in [damaged, good] {
            try store.register(task)
            try store.remove(task.id)
        }
        let file = store.checkpointURL(for: damaged.id)
        try Data("broken".utf8).write(to: file)
        XCTAssertThrowsError(try store.orphanedMetadata())
        let manager = TransferRecoveryManager(store: store)
        let active = try manager.register(.init(account: damaged.account, name: "正在传输", direction: .upload, roots: damaged.roots))
        try await active.ready()
        let preview = try await manager.orphanedMetadata()
        XCTAssertEqual(preview.issues.map(\.id), [damaged.id])
        XCTAssertEqual(preview.issues.first?.path, file.path)
        let candidates = preview.candidates
        XCTAssertEqual(candidates.map(\.id), [good.id])
        try await manager.removeOrphanedMetadata(candidates)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.checkpointURL(for: good.id).path))
        XCTAssertEqual(try Data(contentsOf: file), Data("broken".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.checkpointURL(for: active.record.id).path))
        await manager.finish(active, completed: false)
    }

    @MainActor
    func testIndependentManagersCannotResumeRemoveOrAbandonAnActiveTask() async throws {
        let (root, store, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = TransferRecoveryManager(store: store)
        let owner = try first.register(record)
        try await owner.ready()
        let second = TransferRecoveryManager(store: .init(directoryURL: store.directoryURL))
        await second.waitForUpdates()
        await assertRejected { try await second.acquire(record.id, profile: profile).ready() }
        XCTAssertThrowsError(try store.markCleanupStarted(record.id))
        XCTAssertThrowsError(try store.remove(record.id))
        await assertRejected { try await second.removeRecord(record) }
        XCTAssertEqual(try store.load(), [record])
        await first.finish(owner, completed: false)
        let resumed = try second.acquire(record.id, profile: profile)
        try await resumed.ready()
        await assertRejected { try await first.acquire(record.id, profile: profile, allowingCleanup: true).ready() }
        XCTAssertThrowsError(try store.remove(record.id))
        await second.finish(resumed, completed: true)
        XCTAssertTrue(try store.load().isEmpty)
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
        let url = store.checkpointURL(for: record.id).deletingLastPathComponent().appendingPathComponent("task.json")
        try Data("broken".utf8).write(to: url)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        XCTAssertNil(manager.error)
        XCTAssertEqual(manager.issues[record.id]?.path, url.path)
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

    @MainActor
    func testAdjacentRegistrationsPublishOnceAndRespectAcquireAndRefreshOrder() async throws {
        let (root, store, profile, existing) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.register(existing)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        var sizes: [Int] = []
        let observation = manager.$records.dropFirst().sink { sizes.append($0.count) }
        defer { observation.cancel() }
        func submit(_ name: String) throws -> TransferRecoveryTicket {
            try manager.register(.init(account: existing.account, name: name, direction: .upload, roots: existing.roots))
        }
        let a = try submit("a"), b = try submit("b")
        XCTAssertThrowsError(try manager.register(a.record))
        let acquired = try manager.acquire(existing.id, profile: profile)
        let c = try submit("c"), d = try submit("d")
        manager.refresh()
        let e = try submit("e"), f = try submit("f")
        let cancel = Task { await manager.finish(c, completed: false) }
        for ticket in [f, e, d, acquired, b, a] { try await ticket.ready() }
        await cancel.value
        XCTAssertEqual(sizes, [3, 5, 7])
        XCTAssertEqual(manager.records, try store.load())
        XCTAssertEqual(manager.pendingRecords, [c.record])
        XCTAssertEqual(manager.activeIDs.count, 6)
        await assertRejected { try await c.ready() }
        for ticket in [a, b, acquired, d, e, f] { await manager.finish(ticket, completed: false) }
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    func testLargeAdjacentBurstPublishesBoundedGroupsInOrder() async throws {
        let (root, store, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        var sizes: [Int] = []
        let observation = manager.$records.dropFirst().sink { sizes.append($0.count) }
        defer { observation.cancel() }
        let tickets = try (0..<70).map { index in
            try manager.register(.init(account: record.account, name: "item-\(index)", direction: .upload,
                                       roots: record.roots, createdAt: Date(timeIntervalSince1970: Double(index))))
        }
        for ticket in tickets { try await ticket.ready() }
        XCTAssertEqual(sizes, [32, 64, 70])
        XCTAssertEqual(manager.records, tickets.map(\.record))
        XCTAssertEqual(manager.records, try store.load())
        for ticket in tickets { await manager.finish(ticket, completed: false) }
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    func testOneFailedCheckpointDoesNotLoseItsRegistrationNeighbors() async throws {
        let (root, store, _, blocked) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = store.checkpointURL(for: blocked)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let before = try manager.register(.init(account: blocked.account, name: "before", direction: .upload, roots: blocked.roots))
        let failure = try manager.register(blocked)
        let after = try manager.register(.init(account: blocked.account, name: "after", direction: .upload, roots: blocked.roots))
        try await before.ready()
        await assertRejected { try await failure.ready() }
        try await after.ready()
        XCTAssertEqual(manager.activeIDs, [before.record.id, after.record.id])
        XCTAssertEqual(manager.records, try store.load())
        XCTAssertNil(try store.load(id: blocked.id))
        XCTAssertNil(manager.error)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        for ticket in [before, after] { await manager.finish(ticket, completed: false) }
        XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    @MainActor
    func testChangedKnownDescriptorStopsEntireBurstAndReleasesEveryClaim() async throws {
        let (root, store, _, original) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(original)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let tickets = try (0..<4).map {
            try manager.register(.init(account: original.account, name: "new-\($0)", direction: .upload, roots: original.roots))
        }
        let replacement = RecoverableTransfer(id: original.id, account: original.account, name: "other", direction: .upload, roots: original.roots)
        try store.save(replacement)
        for ticket in tickets { await assertRejected { try await ticket.ready() } }
        await manager.waitForUpdates()
        XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertEqual(try store.load(), [replacement])
        XCTAssertEqual(manager.records, [replacement])
        XCTAssertNotNil(manager.error)
        manager.refresh()
        await manager.waitForUpdates()
        XCTAssertNil(manager.error)
    }
}
