import XCTest
import CryptoKit
@testable import Nc2ShellCore
@testable import Nc2Shell

@MainActor
final class TransferCleanupIntegrationTests: XCTestCase {
    func testControllerHoldsLeaseAndExclusiveReservationThroughPreviewAndCancel() async throws {
        let f = try await interrupted(); defer { f.close() }
        let store = TransferRecoveryStore(directoryURL: f.root.appendingPathComponent("records"))
        let fresh = RecoverableTransfer(account: f.task.account, name: "未开始任务", direction: .upload, roots: f.task.roots)
        try store.save(fresh)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let reservations = TransferPathReservations()
        let controller = TransferCleanupController(reservations: reservations)
        controller.connect(profile: f.session.profile, makeClient: { try f.client() })
        controller.prepare(fresh.id, manager: manager)
        XCTAssertFalse(reservations.isIdle); XCTAssertTrue(manager.activeIDs.contains(fresh.id))
        for _ in 0..<200 { if controller.phase == .ready { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertThrowsError(try manager.acquire(fresh.id, profile: f.session.profile))
        XCTAssertFalse(reservations.acquireExclusive(id: UUID()))
        controller.cancel()
        XCTAssertTrue(reservations.isIdle); XCTAssertTrue(manager.activeIDs.isEmpty)
        XCTAssertNil(try store.load().first { $0.id == fresh.id }?.cleanupStartedAt)
        controller.prepare(fresh.id, manager: manager)
        controller.disconnect()
        XCTAssertFalse(reservations.isIdle, "在异步检查返回前不能提前释放")
        for _ in 0..<200 { if reservations.isIdle { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(reservations.isIdle); XCTAssertTrue(manager.activeIDs.isEmpty)
    }

    func testControllerConfirmsAbandonAndRemovesOnlyCompletedCleanupMetadata() async throws {
        let f = try await interrupted(); defer { f.close() }
        let store = TransferRecoveryStore(directoryURL: f.root.appendingPathComponent("records"))
        // 这里验证从未开始的任务，实际半成品删除由同类其余测试覆盖。
        try store.save(f.task)
        let manager = TransferRecoveryManager(store: store)
        await manager.waitForUpdates()
        let reservations = TransferPathReservations()
        let controller = TransferCleanupController(reservations: reservations)
        controller.connect(profile: f.session.profile, makeClient: { try f.client() })
        controller.prepare(f.task.id, manager: manager)
        for _ in 0..<200 { if controller.phase == .ready { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(controller.phase, .ready)
        var persistedBeforeDeletion = false
        let observer = manager.$records.sink { records in
            if records.first?.cleanupStartedAt != nil {
                persistedBeforeDeletion = (try? store.load().first?.cleanupStartedAt) != nil
            }
        }
        defer { observer.cancel() }
        controller.confirm()
        for _ in 0..<200 { if !controller.isWorking { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(controller.phase, .done, controller.error ?? "")
        XCTAssertTrue(persistedBeforeDeletion)
        XCTAssertTrue(try store.load().isEmpty); XCTAssertTrue(reservations.isIdle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.checkpointURL(for: f.task.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.source.path))
    }

    func testCleanupFailureAtEachMetadataRemovalCanBeRecoveredAfterRestart() async throws {
        for failingFile in ["task.json", "log", "checkpoint.json"] {
            let (session, client, root) = try await connectedSFTP()
            defer { client.cancel(); session.disconnect() }
            let records = root.appendingPathComponent("records")
            let store = TransferRecoveryStore(directoryURL: records) { url in
                if url.lastPathComponent == failingFile || (failingFile == "log" && url.pathExtension == "log") {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: url)
            }
            let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
            let data = Data(repeating: 5, count: 98_304)
            try data.write(to: source)
            let task = RecoverableTransfer(account: .init(profile: session.profile), name: "收尾", direction: .download,
                                           roots: [.init(localPath: target.path, remotePath: source.path)])
            try store.register(task)
            let cp = try store.checkpoint(for: task)
            do {
                try await client.download(remote: source.path, local: target, resolveConflict: { _ in .cancel }, checkpoint: cp) {
                    if $0 >= 32_768 { client.cancel() }
                }
                XCTFail("应产生真实半成品")
            } catch {}
            let partial = try XCTUnwrap(cp.records.first?.temporary)
            XCTAssertTrue(FileManager.default.fileExists(atPath: partial))
            let reservations = TransferPathReservations()
            let controller = TransferCleanupController(reservations: reservations)
            controller.connect(profile: session.profile) { try SFTPClient(profile: session.profile, controlPath: XCTUnwrap(session.controlPath)) }
            func clean(_ manager: TransferRecoveryManager) async throws {
                await manager.waitForUpdates()
                controller.prepare(task.id, manager: manager)
                try await eventually { !controller.isWorking }
                XCTAssertEqual(controller.phase, .ready, controller.error ?? "")
                controller.confirm()
                try await eventually { !controller.isWorking }
                XCTAssertTrue(reservations.isIdle && manager.activeIDs.isEmpty)
            }
            let manager = TransferRecoveryManager(store: store)
            try await clean(manager)
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial))
            XCTAssertTrue(FileManager.default.fileExists(atPath: cp.fileURL.path))
            let restarted = TransferRecoveryManager(store: TransferRecoveryStore(directoryURL: records))
            await restarted.waitForUpdates()
            XCTAssertEqual(manager.records, restarted.records)
            if failingFile == "task.json" {
                XCTAssertEqual(controller.phase, .failed)
                XCTAssertNotNil(restarted.records.first?.cleanupStartedAt)
                try await clean(restarted)
                XCTAssertEqual(controller.phase, .done, controller.error ?? "")
            } else {
                XCTAssertEqual(controller.phase, .checkpointRetained)
                XCTAssertTrue(manager.records.isEmpty)
                XCTAssertTrue(controller.error?.contains("传输管理") == true)
                XCTAssertTrue(controller.error?.contains("清理本地恢复资料") == true)
                let candidates = try await restarted.orphanedMetadata().candidates
                XCTAssertEqual(candidates.map(\.id), [task.id])
                XCTAssertEqual(candidates.first?.details.count, failingFile == "log" ? 2 : 1)
                try await restarted.removeOrphanedMetadata(candidates)
            }
            XCTAssertTrue(try store.load().isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cp.fileURL.path))
            let remaining = try FileManager.default.contentsOfDirectory(atPath: cp.fileURL.deletingLastPathComponent().path)
            XCTAssertFalse(remaining.contains { $0.hasSuffix(".log") })
            XCTAssertEqual(try Data(contentsOf: source), data)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testControllerDoesNotTreatMissingCheckpointAsCompletedCleanup() async throws {
        let (session, client, root) = try await connectedSFTP()
        defer { client.cancel(); session.disconnect() }
        let store = TransferRecoveryStore(directoryURL: root.appendingPathComponent("records"))
        for attributes in [TransferAttributeOptions(), .init(preserveModificationTime: true)] {
            let task = RecoverableTransfer(account: .init(profile: session.profile), name: "已中断的清理", direction: .download,
                                           roots: [.init(localPath: root.appendingPathComponent("file").path, remotePath: "/file")],
                                           attributes: attributes)
            try store.register(task)
            try store.markCleanupStarted(task.id)
            let file = store.checkpointURL(for: task.id)
            try FileManager.default.removeItem(at: file)
            let manager = TransferRecoveryManager(store: store)
            await manager.waitForUpdates()
            let reservations = TransferPathReservations()
            let controller = TransferCleanupController(reservations: reservations)
            controller.connect(profile: session.profile) { try SFTPClient(profile: session.profile, controlPath: XCTUnwrap(session.controlPath)) }
            controller.prepare(task.id, manager: manager)
            try await eventually { !controller.isWorking }
            XCTAssertEqual(controller.phase, .failed)
            let message = try XCTUnwrap(controller.error)
            XCTAssertTrue(message.contains("检查点已丢失") && message.contains("移除记录"), message)
            XCTAssertTrue(reservations.isIdle && manager.activeIDs.isEmpty)
            XCTAssertFalse(manager.canRecover(task.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            let remaining = try XCTUnwrap(manager.pendingRecords.first)
            XCTAssertNotNil(remaining.cleanupStartedAt)
            try await manager.removeRecord(remaining)
            XCTAssertTrue(try store.load().isEmpty)
        }
    }

    @MainActor private struct Fixture {
        let session: TerminalSession
        let root: URL
        let source: URL
        let target: URL
        let task: RecoverableTransfer
        let checkpoint: TransferCheckpoint
        func client() throws -> SFTPClient { try SFTPClient(profile: session.profile, controlPath: XCTUnwrap(session.controlPath)) }
        func close() { session.disconnect(); try? FileManager.default.removeItem(at: root) }
    }

    private func interrupted(upload: Bool = true, directory: Bool = false, merge: Bool = false, completedName: String = "完成.txt") async throws -> Fixture {
        let server = try loopbackFixture()
        let profile = server.profile("清理测试")
        let session = TerminalSession(profile: profile, environment: makeTestEnvironment(), argumentBuilder: server.arguments)
        session.start()
        for _ in 0..<150 {
            if session.state == .connected { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(session.state, .connected)
        let root = URL(fileURLWithPath: server.directory).appendingPathComponent("cleanup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        let data = Data(repeating: 7, count: 150_000)
        if directory {
            try FileManager.default.createDirectory(at: source.appendingPathComponent("a/子目录"), withIntermediateDirectories: true)
            try Data("保留来源".utf8).write(to: source.appendingPathComponent("a/子目录").appendingPathComponent(completedName))
            try data.write(to: source.appendingPathComponent("z.bin"))
            if merge {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                try Data("目标独有".utf8).write(to: target.appendingPathComponent("独有.txt"))
            }
        } else { try data.write(to: source) }
        let task = RecoverableTransfer(account: .init(profile: profile), name: "清理测试", direction: upload ? .upload : .download,
                                      roots: [.init(localPath: (upload ? source : target).path, remotePath: (upload ? target : source).path)])
        let checkpoint = try TransferCheckpoint(fileURL: root.appendingPathComponent("checkpoint.json"))
        let fixture = Fixture(session: session, root: root, source: source, target: target, task: task, checkpoint: checkpoint)
        let client = try fixture.client(); defer { client.cancel() }
        do {
            let stop: SFTPClient.Progress = { bytes in if bytes >= 32_768 { client.cancel() } }
            if upload { _ = try await client.upload(local: source, remote: target.path, resolveConflict: { _ in merge ? .merge : .cancel }, checkpoint: checkpoint, progress: stop) }
            else { _ = try await client.download(remote: source.path, local: target, resolveConflict: { _ in merge ? .merge : .cancel }, checkpoint: checkpoint, progress: stop) }
            XCTFail("应产生真实半成品")
        } catch {}
        return fixture
    }

    func testFilesAndNestedDirectoriesCleanOnlyStagingInBothDirections() async throws {
        for upload in [true, false] {
            for directory in [false, true] {
                let f = try await interrupted(upload: upload, directory: directory); defer { f.close() }
                let client = try f.client(); defer { client.cancel() }
                let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
                XCTAssertFalse(plan.items.isEmpty); XCTAssertGreaterThan(plan.bytes, 0)
                for item in plan.items { XCTAssertTrue(FileManager.default.fileExists(atPath: item.path)) }
                XCTAssertTrue(FileManager.default.fileExists(atPath: f.source.path))
                try await client.executeCleanup(task: f.task, checkpoint: f.checkpoint, expectedPlan: plan)
                for item in plan.items { XCTAssertFalse(FileManager.default.fileExists(atPath: item.path)) }
                XCTAssertTrue(FileManager.default.fileExists(atPath: f.source.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.target.path))
                let restored = try TransferCheckpoint(fileURL: f.checkpoint.fileURL)
                do {
                    if upload { _ = try await client.upload(local: f.source, remote: f.target.path, resolveConflict: { _ in .cancel }, checkpoint: restored) }
                    else { _ = try await client.download(remote: f.source.path, local: f.target, resolveConflict: { _ in .cancel }, checkpoint: restored) }
                    XCTFail("清理后禁止续传")
                } catch { XCTAssertTrue(error.localizedDescription.contains("放弃续传"), error.localizedDescription) }
            }
        }
    }

    // 保持成员内容和 inode 不变，只更换暂存目录自身。
    private nonisolated static func replaceParent(_ path: String, keepingOriginalAt aside: URL) throws {
        let files = FileManager.default, directory = URL(fileURLWithPath: path)
        try files.moveItem(at: directory, to: aside)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        for child in try files.contentsOfDirectory(at: aside, includingPropertiesForKeys: nil) {
            try files.moveItem(at: child, to: directory.appendingPathComponent(child.lastPathComponent))
        }
    }

    func testDownloadDirectoryRejectsReplacementAndLegacyMissingIdentity() async throws {
        for legacy in [false, true] {
            let f = try await interrupted(upload: false, directory: true); defer { f.close() }
            let client = try f.client(); defer { client.cancel() }
            var parent = try XCTUnwrap(f.checkpoint.records.first { $0.source == f.source.path })
            let file = try XCTUnwrap(f.checkpoint.records.first { $0.phase == .copying && !$0.sourceSnapshot.directory })
            let temporary = URL(fileURLWithPath: file.temporary)
            let prefix = try Data(contentsOf: temporary)
            XCTAssertNotNil(parent.localTemporaryIdentity)
            if legacy {
                parent.localTemporaryIdentity = nil
                try f.checkpoint.save(parent, key: TransferCheckpoint.key(upload: false, source: parent.source, requested: parent.requested))
            } else {
                try Self.replaceParent(parent.temporary, keepingOriginalAt: f.root.appendingPathComponent("held"))
            }
            let restored = try TransferCheckpoint(fileURL: f.checkpoint.fileURL)
            let before = try Data(contentsOf: restored.fileURL)
            do {
                _ = try await client.inspectCleanup(task: f.task, checkpoint: restored)
                XCTFail("不能在预览时认领缺少原始身份证据的目录")
            } catch { XCTAssertTrue(error.localizedDescription.contains("身份"), error.localizedDescription) }
            do {
                try await client.download(remote: f.source.path, local: f.target, resolveConflict: { _ in .cancel }, checkpoint: restored)
                XCTFail("不能在未知目录中继续下载")
            } catch { XCTAssertTrue(error.localizedDescription.contains("身份"), error.localizedDescription) }
            XCTAssertEqual(try? Data(contentsOf: temporary), prefix)
            XCTAssertEqual(try Data(contentsOf: restored.fileURL), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.target.path))
        }
    }

    func testDownloadDirectoryCleanupBindsPreviewAndSavedIntentToCreation() async throws {
        let f = try await interrupted(upload: false, directory: true); defer { f.close() }
        let client = try f.client(); defer { client.cancel() }
        let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
        let parent = try XCTUnwrap(f.checkpoint.records.first { $0.source == f.source.path })
        let folder = try XCTUnwrap(plan.items.first { $0.path == parent.temporary })
        try Self.replaceParent(folder.path, keepingOriginalAt: f.root.appendingPathComponent("held"))
        do {
            try await client.executeCleanup(task: f.task, checkpoint: f.checkpoint, expectedPlan: plan)
            XCTFail("预览后替换的目录不能删除")
        } catch {}
        XCTAssertNil(f.checkpoint.cleanupPlan)
        let attrs = try FileManager.default.attributesOfItem(atPath: folder.path)
        var changed = folder.snapshot
        changed.inode = try XCTUnwrap(attrs[.systemFileNumber] as? NSNumber).uint64Value
        XCTAssertNotEqual(changed.inode, folder.snapshot.inode)
        let forged = plan.items.map { item in
            item.path == folder.path ? TransferCleanupPlan.Item(path: item.path, remote: false, snapshot: changed,
                                                               localDevice: item.localDevice) : item
        }
        try f.checkpoint.markCleanupStarted(.init(taskID: f.task.id, items: forged))
        let restored = try TransferCheckpoint(fileURL: f.checkpoint.fileURL)
        do {
            _ = try await client.inspectCleanup(task: f.task, checkpoint: restored)
            XCTFail("仅凭清理清单不能更改暂存目录的原始身份")
        } catch {}
        for item in plan.items { XCTAssertTrue(FileManager.default.fileExists(atPath: item.path)) }
    }

    func testDownloadDirectoryRechecksParentBeforeWritingOrDiscarding() async throws {
        for attributes in [nil, TransferAttributeOptions(), .init(preserveModificationTime: true)] {
            let (session, client, root) = try await connectedSFTP()
            defer { client.cancel(); session.disconnect() }
            let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            let data = Data(repeating: 1, count: 98_304)
            try data.write(to: source.appendingPathComponent("file"))
            let checkpoint = try attributes.map { try TransferCheckpoint(fileURL: root.appendingPathComponent("checkpoint.json"), attributes: $0) }
            @Sendable func staging() throws -> URL {
                let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                return try XCTUnwrap(entries.first { $0.lastPathComponent.hasPrefix(".nc2shell-download-") })
            }
            do {
                try await client.download(remote: source.path, local: target, resolveConflict: { _ in .cancel }, checkpoint: checkpoint) { bytes in
                    guard bytes == 32_768 else { return }
                    do { try Self.replaceParent(staging().path, keepingOriginalAt: root.appendingPathComponent("held")) }
                    catch { XCTFail("未能更换暂存目录：\(error)") }
                }
                XCTFail("父目录被换后不能继续写入子项")
            } catch { XCTAssertTrue(error.localizedDescription.contains("身份"), error.localizedDescription) }
            if let checkpoint {
                let file = try XCTUnwrap(checkpoint.records.first { !$0.sourceSnapshot.directory })
                XCTAssertEqual(file.offset, 32_768)
            }
            let children = try FileManager.default.contentsOfDirectory(at: staging(), includingPropertiesForKeys: nil)
            XCTAssertEqual(children.count, 1, "失败收尾不能删除已移到新目录中的文件")
            if let child = children.first { XCTAssertEqual(try Data(contentsOf: child), data.prefix(32_768)) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testMergePreservesCompletedChildrenAndTargetOnlyContents() async throws {
        for upload in [true, false] {
            let f = try await interrupted(upload: upload, directory: true, merge: true); defer { f.close() }
            let client = try f.client(); defer { client.cancel() }
            let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
            XCTAssertEqual(plan.items.count, 1)
            try await client.executeCleanup(task: f.task, checkpoint: f.checkpoint, expectedPlan: plan)
            XCTAssertEqual(try String(contentsOf: f.target.appendingPathComponent("独有.txt"), encoding: .utf8), "目标独有")
            XCTAssertEqual(try String(contentsOf: f.target.appendingPathComponent("a/子目录/完成.txt"), encoding: .utf8), "保留来源")
        }
    }

    func testChangedSourceTemporaryBackupAndUnknownInstallingArePreserved() async throws {
        for change in ["source", "temporary", "backup", "installing"] {
            let f = try await interrupted(); defer { f.close() }
            let record = try XCTUnwrap(f.checkpoint.records.first)
            if change == "source" { try Data([99]).write(to: f.source) }
            if change == "temporary" { try Data([99]).write(to: URL(fileURLWithPath: record.temporary)) }
            if change == "backup" { try Data([99]).write(to: URL(fileURLWithPath: record.backup)) }
            if change == "installing" { var changed = record; changed.phase = .installing; try f.checkpoint.save(changed, key: TransferCheckpoint.key(upload: true, source: record.source, requested: record.requested)) }
            let client = try f.client(); defer { client.cancel() }
            do { _ = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint); XCTFail(change) }
            catch {}
            XCTAssertTrue(FileManager.default.fileExists(atPath: record.temporary), change)
        }
    }

    func testPreviewChangeOrLocalHardlinkRefusesDeletion() async throws {
        for hardlink in [false, true] {
            let f = try await interrupted(upload: false); defer { f.close() }
            let client = try f.client(); defer { client.cancel() }
            let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
            let item = try XCTUnwrap(plan.items.first)
            if hardlink { try FileManager.default.linkItem(atPath: item.path, toPath: f.root.appendingPathComponent("other-link").path) }
            else { let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: item.path)); try handle.write(contentsOf: Data([99])); try handle.close() }
            do { try await client.executeCleanup(task: f.task, checkpoint: f.checkpoint, expectedPlan: plan); XCTFail("变化后不能删除") } catch {}
            XCTAssertTrue(FileManager.default.fileExists(atPath: item.path))
            XCTAssertNil(f.checkpoint.cleanupPlan)
        }
    }

    func testPersistedIntentAllowsMissingMembersAfterCrashButRejectsNewMembers() async throws {
        let f = try await interrupted(upload: false, directory: true); defer { f.close() }
        let client = try f.client(); defer { client.cancel() }
        let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
        try f.checkpoint.markCleanupStarted(plan)
        let file = try XCTUnwrap(plan.items.first { !$0.isDirectory })
        try FileManager.default.removeItem(atPath: file.path)
        let restored = try TransferCheckpoint(fileURL: f.checkpoint.fileURL)
        let remaining = try await client.inspectCleanup(task: f.task, checkpoint: restored)
        XCTAssertEqual(remaining.items.count, plan.items.count - 1)
        let directory = try XCTUnwrap(remaining.items.first { $0.isDirectory })
        let unrelated = URL(fileURLWithPath: directory.path).appendingPathComponent("新增内容")
        try Data([1]).write(to: unrelated)
        do { try await client.executeCleanup(task: f.task, checkpoint: restored, expectedPlan: remaining); XCTFail("新增内容保留") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        try FileManager.default.removeItem(at: unrelated)
        try await client.executeCleanup(task: f.task, checkpoint: restored, expectedPlan: remaining)
        for item in plan.items { XCTAssertFalse(FileManager.default.fileExists(atPath: item.path)) }
    }

    func testNewBackupAfterPersistedIntentStopsCleanup() async throws {
        let f = try await interrupted(); defer { f.close() }
        let client = try f.client(); defer { client.cancel() }
        let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
        try f.checkpoint.markCleanupStarted(plan)
        let record = try XCTUnwrap(f.checkpoint.records.first)
        try Data("结果不明".utf8).write(to: URL(fileURLWithPath: record.backup))
        do { _ = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint); XCTFail("新备份说明状态变化，必须停止") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.temporary))
    }

    func testActualRemovalWithLostReplyCanContinueAfterCancelOrDisconnect() async throws {
        for disconnect in [false, true] {
            let f = try await interrupted(directory: true, completedName: "nc2-delay-delete.txt"); defer { f.close() }
            let client = try f.client(); defer { client.cancel() }
            let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
            let delayed = try XCTUnwrap(plan.items.first { $0.path.hasSuffix("/nc2-delay-delete.txt") })
            let work = Task { try await client.executeCleanup(task: f.task, checkpoint: f.checkpoint, expectedPlan: plan) }
            for _ in 0..<1000 {
                if !FileManager.default.fileExists(atPath: delayed.path) { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: delayed.path))
            if disconnect { f.session.disconnect() } else { client.cancel() }
            do { try await work.value; XCTFail("回复丢失不能报完成") } catch {}
            if disconnect {
                for _ in 0..<200 { if !f.session.isRunning { break }; try await Task.sleep(nanoseconds: 20_000_000) }
                f.session.start()
                for _ in 0..<200 { if f.session.state == .connected { break }; try await Task.sleep(nanoseconds: 20_000_000) }
            }
            let resumed = try f.client(); defer { resumed.cancel() }
            let restored = try TransferCheckpoint(fileURL: f.checkpoint.fileURL)
            let remaining = try await resumed.inspectCleanup(task: f.task, checkpoint: restored)
            XCTAssertLessThan(remaining.items.count, plan.items.count)
            try await resumed.executeCleanup(task: f.task, checkpoint: restored, expectedPlan: remaining)
            for item in plan.items { XCTAssertFalse(FileManager.default.fileExists(atPath: item.path)) }
            XCTAssertEqual(try String(contentsOf: f.source.appendingPathComponent("a/子目录/nc2-delay-delete.txt")), "保留来源")
        }
    }

    func testChangingOnlyPersistedManifestCannotAuthorizeReplacementContentOrIdentity() async throws {
        for mode in ["downloadIdentity", "uploadContent", "completedChild"] {
            let upload = mode != "downloadIdentity"
            let f = try await interrupted(upload: upload, directory: mode == "completedChild"); defer { f.close() }
            let client = try f.client(); defer { client.cancel() }
            let plan = try await client.inspectCleanup(task: f.task, checkpoint: f.checkpoint)
            try f.checkpoint.markCleanupStarted(plan)
            let selected = try XCTUnwrap(plan.items.first { !$0.isDirectory && (mode != "completedChild" || $0.path.hasSuffix("/完成.txt")) })
            let path = URL(fileURLWithPath: selected.path)
            let old = try Data(contentsOf: path)
            if mode == "downloadIdentity" {
                try FileManager.default.moveItem(at: path, to: f.root.appendingPathComponent("old-inode"))
                try old.write(to: path)
            } else { try Data(repeating: 99, count: old.count).write(to: path) }
            let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
            var snapshot = selected.snapshot
            let modified = try XCTUnwrap(attrs[.modificationDate] as? Date).timeIntervalSince1970
            snapshot.modified = upload ? floor(modified) : modified
            snapshot.inode = upload ? nil : (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
            snapshot.digest = SHA256.hash(data: try Data(contentsOf: path)).map { String(format: "%02x", $0) }.joined()
            if !upload { XCTAssertNotEqual(snapshot.inode, selected.snapshot.inode) }
            let changed = TransferCleanupPlan(taskID: plan.taskID, items: plan.items.map { item in
                item.path == path.path ? .init(path: item.path, remote: item.remote, snapshot: snapshot, localDevice: item.localDevice) : item
            })
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.checkpoint.fileURL)) as? [String: Any])
            json["cleanupPlan"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(changed))
            try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: f.checkpoint.fileURL)
            let restored = try TransferCheckpoint(fileURL: f.checkpoint.fileURL)
            do {
                let accepted = try await client.inspectCleanup(task: f.task, checkpoint: restored)
                try await client.executeCleanup(task: f.task, checkpoint: restored, expectedPlan: accepted)
                XCTFail("仅改manifest不能松绑原Record证据：\(mode)")
            } catch {}
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), mode)
        }
    }
}
