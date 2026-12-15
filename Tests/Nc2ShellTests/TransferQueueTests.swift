import XCTest
import AppKit
import UniformTypeIdentifiers
import Nc2ShellCore
@testable import Nc2Shell

final class TransferQueueTests: XCTestCase {
    @MainActor
    func testPreparingPathsRetainsRecoveryAndDefersCompletionUntilCancellationOrDisconnectSettles() async throws {
        for disconnect in [false, true] {
            let environment = makeTestEnvironment()
            let manager = environment.recovery
            let files = RemoteFilesModel(environment: environment)
            let profile = ConnectionProfile(name: "paths", host: "test.invalid", username: "test")
            var clients = 0, replies = 0
            files.directory.connect(profile: profile, initialDirectory: nil) {
                clients += 1
                throw ProfileError("隔离测试禁止 SFTP")
            }
            // 连接本身会先请求一次目录列表，后续不应创建用于传输的通道。
            try await eventually { !files.isLoading }
            XCTAssertEqual(clients, 1)
            let initial = clients
            let root = manager.store.directoryURL.deletingLastPathComponent()
            let paths = [RecoverableTransfer.Root(localPath: root.appendingPathComponent("local").path, remotePath: "/remote")]
            TransferPaths.queue.suspend()
            var suspended = true
            defer {
                if suspended { TransferPaths.queue.resume() }
                files.disconnect()
            }
            files.scheduler.submit(name: "paths", direction: .download, roots: paths) { error in
                XCTAssertNotNil(error)
                replies += 1
            }
            let item = try XCTUnwrap(files.transferItems.first)
            await manager.waitForUpdates()
            XCTAssertEqual(manager.activeIDs, [item.recoveryID])
            if disconnect { files.disconnect() }
            else { files.cancelQueuedTransfer(item.id) }
            XCTAssertEqual(item.state, disconnect ? .failed : .cancelled)
            XCTAssertEqual(replies, 0)
            XCTAssertEqual(clients, initial)
            XCTAssertFalse(TransferPathReservations.shared.isIdle)
            XCTAssertFalse(TransferPathReservations.shared.acquireExclusive(id: UUID()))
            XCTAssertEqual(manager.activeIDs, [item.recoveryID])
            TransferPaths.queue.resume()
            suspended = false
            try await eventually { replies == 1 && manager.activeIDs.isEmpty && TransferPathReservations.shared.isIdle }
            XCTAssertEqual(clients, initial)
            XCTAssertEqual(manager.pendingRecords.map(\.id), [item.recoveryID])
            XCTAssertEqual(replies, 1)
        }
    }

    @MainActor
    func testTransferConfirmationsRejectRefreshedDirectory() async throws {
        try await checkStaleTransferConfirmations(roundTrip: false)
    }

    @MainActor
    func testTransferConfirmationsRejectDirectoryRoundTrip() async throws {
        try await checkStaleTransferConfirmations(roundTrip: true)
    }

    @MainActor
    private func checkStaleTransferConfirmations(roundTrip: Bool) async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/upload.txt")
        try Data([1]).write(to: source)
        try Data([2]).write(to: root.appendingPathComponent("remote/download.txt"))
        model.refresh(); try await eventually { model.canEnqueue }
        let selected = try XCTUnwrap(model.files.first { $0.name == "download.txt" })
        let directory = model.path, connection = model.connectionID, revision = model.locationRevision
        if roundTrip {
            model.browse(root.appendingPathComponent("next").path)
            try await eventually { model.canEnqueue }
            model.browse(directory)
        } else { model.refresh() }
        try await eventually { model.canEnqueue }
        XCTAssertNotEqual(model.locationRevision, revision)
        XCTAssertEqual(model.path, directory)
        XCTAssertTrue(model.files.contains(selected), "文件元数据未变也必须拒绝旧选择框")
        model.upload([source], expectedPath: directory, connectionID: connection, revision: revision)
        XCTAssertTrue(model.transferItems.isEmpty)
        XCTAssertNotNil(model.error)
        var callbacks = 0
        model.download(selected, to: root.appendingPathComponent("local/single.txt"), expectedPath: directory, connectionID: connection, revision: revision) { error in
            callbacks += 1
            XCTAssertNotNil(error)
        }
        XCTAssertEqual(callbacks, 1)
        XCTAssertTrue(model.transferItems.isEmpty)
        model.download([selected], into: root.appendingPathComponent("local"), expectedPath: directory, connectionID: connection, revision: revision)
        XCTAssertTrue(model.transferItems.isEmpty)
        XCTAssertNotNil(model.error)
        model.cancelTransfer()
        try await eventually { model.transferItems.allSatisfy { $0.state.isFinished } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/upload.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("local/single.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("local/download.txt").path))
        model.upload([source], expectedPath: directory, connectionID: connection, revision: model.locationRevision)
        model.download(selected, to: root.appendingPathComponent("local/single.txt"), expectedPath: directory,
                       connectionID: connection, revision: model.locationRevision)
        model.download([selected], into: root.appendingPathComponent("local"), expectedPath: directory,
                       connectionID: connection, revision: model.locationRevision)
        try await eventually { model.transferItems.count == 3 && model.transferItems.allSatisfy { $0.state.isFinished } }
        XCTAssertTrue(model.transferItems.allSatisfy { $0.state == .completed })
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/upload.txt")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("local/single.txt")), Data([2]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("local/download.txt")), Data([2]))
    }

    @MainActor
    func testRetargetedSecondSourceInBatchIsRejectedAfterFirstConflict() async throws {
        var reply: TransferConflictPrompt.Reply?
        let (session, model, root) = try await connectedQueue(serial: true) { _, _, respond in
            reply = respond
            return {}
        }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let first = root.appendingPathComponent("local/first")
        let alias = root.appendingPathComponent("local/subfolder")
        let intended = root.appendingPathComponent("intended")
        let other = root.appendingPathComponent("other")
        for folder in [intended, other] { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
        try Data("intended".utf8).write(to: intended.appendingPathComponent("second"))
        try Data("unrelated".utf8).write(to: other.appendingPathComponent("second"))
        try manager.createSymbolicLink(at: alias, withDestinationURL: intended)
        try Data("first".utf8).write(to: first)
        let existing = root.appendingPathComponent("remote/first")
        try Data("old".utf8).write(to: existing)
        model.upload([first, alias.appendingPathComponent("second")], expectedPath: model.path,
                     connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { reply != nil }
        try manager.removeItem(at: alias)
        try manager.createSymbolicLink(at: alias, withDestinationURL: other)
        try XCTUnwrap(reply)(.skip, false)
        try await eventually { model.canTransfer }
        let item = try XCTUnwrap(model.transferItems.last)
        XCTAssertEqual(item.state, .failed)
        XCTAssertTrue(item.detail?.contains("本地路径") == true)
        XCTAssertFalse(manager.fileExists(atPath: root.appendingPathComponent("remote/second").path))
        XCTAssertEqual(try Data(contentsOf: existing), Data("old".utf8))

        // 新一轮排队会重新采集路径，仍必须依据首次执行时记录的第二项来源判断。
        model.recoverTransfer(item.recoveryID)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.transferItems.last?.state, .failed)
        XCTAssertTrue(model.transferItems.last?.detail?.contains("规范路径") == true)
        XCTAssertFalse(manager.fileExists(atPath: root.appendingPathComponent("remote/second").path))
        try manager.removeItem(at: alias)
        try manager.createSymbolicLink(at: alias, withDestinationURL: intended)
        guard model.canRecover(item) else { return XCTFail("拒绝改指后仍应允许恢复原路径") }
        model.recoverTransfer(item.recoveryID)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.transferItems.last?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/second")), Data("intended".utf8))
        XCTAssertEqual(try Data(contentsOf: existing), Data("old".utf8))
    }

    @MainActor
    func testAcceptsAnotherUploadWhileConflictWaitsAndKeepsCapturedTarget() async throws {
        var reply: TransferConflictPrompt.Reply?
        let (session, model, root) = try await connectedQueue(serial: true) { _, _, respond in reply = respond; return {} }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("local/first.txt")
        let second = root.appendingPathComponent("local/second.txt")
        try Data("first new".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        try Data("old".utf8).write(to: root.appendingPathComponent("remote/first.txt"))
        model.upload([first], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { reply != nil }
        model.upload([second], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.follow(root.appendingPathComponent("next").path)
        try XCTUnwrap(reply)(.skip, false)
        try await eventually { model.canTransfer }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/second.txt").path), "传输期间新任务必须被排队执行")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("next/second.txt").path))
    }

    @MainActor
    func testPauseResumeAndNavigationKeepQueuedPathsAndAllowNewDirectoryUploads() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("local/a.bin"), b = root.appendingPathComponent("local/b.txt"), c = root.appendingPathComponent("local/c.txt")
        try Data(repeating: 7, count: 1_048_576).write(to: a)
        try Data([2]).write(to: b); try Data([3]).write(to: c)
        model.upload([a], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let first = try XCTUnwrap(model.transferItems.first)
        model.pauseTransfer(first.id)
        model.upload([b], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        XCTAssertTrue(model.canEnqueue); XCTAssertFalse(model.canTransfer)
        XCTAssertEqual(model.transferItems.map(\.state), [.paused, .queued])
        model.browse(root.appendingPathComponent("next").path)
        try await eventually { model.canEnqueue }
        model.upload([c], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(first.bytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/a.bin").path))
        model.resumeTransfer(first.id)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.transferItems.map(\.state), [.completed, .completed, .completed])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/a.bin")), Data(repeating: 7, count: 1_048_576))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/b.txt")), Data([2]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("next/c.txt")), Data([3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("next/b.txt").path))
    }

    @MainActor
    func testRecoveryCreatesNewAttemptKeepsOriginalTargetAndCannotRunAfterSuccess() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/missing.txt")
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.canTransfer }
        let failed = try XCTUnwrap(model.transferItems.first)
        XCTAssertEqual(failed.state, .failed)
        try Data("recovered".utf8).write(to: source)
        model.browse(root.appendingPathComponent("next").path)
        try await eventually { model.canTransfer }
        let task = failed.recoveryID
        XCTAssertTrue(model.canRecover(failed))
        model.recoverTransfer(task)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.transferItems.map(\.state), [.failed, .completed])
        let attempt = try XCTUnwrap(model.transferItems.last)
        XCTAssertNotEqual(failed.id, attempt.id)
        XCTAssertEqual(attempt.recoveryID, task)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("remote/missing.txt")), "recovered")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("next/missing.txt").path))
        model.disconnect()
        model.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("remote").path)
        try await eventually { model.canTransfer }
        XCTAssertFalse(model.canRecover(failed))
        model.recoverTransfer(task)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.transferItems.count, 2)
    }

    @MainActor
    func testCancelQueuedFinderGroupCompletesEveryCallbackOnceWithoutReusingPromise() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.txt"] { try Data([1]).write(to: root.appendingPathComponent("remote/" + name)) }
        let source = root.appendingPathComponent("local/block.bin")
        try Data(repeating: 2, count: 1_048_576).write(to: source)
        model.refresh(); try await eventually { model.canTransfer }
        let promises = try model.files.map { try XCTUnwrap(model.promiseProvider(for: $0) as? RemoteDownloadPromise) }
        RemoteDownloadPromise.group(promises)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let upload = try XCTUnwrap(model.transferItems.first)
        model.pauseTransfer(upload.id)
        var callbacks = [0, 0]
        for (index, promise) in promises.enumerated() {
            promise.filePromiseProvider(promise, writePromiseTo: root.appendingPathComponent("local/finder-\(index).txt")) { error in
                XCTAssertNotNil(error); callbacks[index] += 1
            }
        }
        try await eventually { model.transferItems.count == 2 }
        let waiting = model.transferItems[1]
        model.cancelQueuedTransfer(waiting.id)
        try await eventually { callbacks == [1, 1] }
        XCTAssertEqual(waiting.state, .cancelled); XCTAssertTrue(model.canRecover(waiting))
        model.resumeTransfer(upload.id)
        try await eventually { model.canTransfer }
        XCTAssertEqual(callbacks, [1, 1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("local/finder-0.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("local/finder-1.txt").path))
    }

    @MainActor
    func testDisconnectWakesPausedTaskAndFailsWaitingTasksWithoutResumingOnReconnect() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/a.bin")
        try Data(repeating: 2, count: 1_048_576).write(to: source)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.pauseTransfer(try XCTUnwrap(model.transferItems.first).id)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.disconnect()
        try await eventually { model.transferItems.allSatisfy { $0.state.isFinished } }
        XCTAssertEqual(model.transferItems.map(\.state), [.failed, .failed])
        model.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("remote").path)
        try await eventually { model.canTransfer }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/a.bin").path))
        XCTAssertTrue(model.transferItems.allSatisfy { model.canRecover($0) })
    }

    @MainActor
    func testDropParsingRejectsDirectoryRoundTripWhileAnotherTransferIsPaused() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/drop.txt")
        try Data([2]).write(to: source)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let first = try XCTUnwrap(model.transferItems.first)
        model.pauseTransfer(first.id)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { completion(source.dataRepresentation, nil) }
            return nil
        }
        XCTAssertTrue(model.uploadDroppedItems([provider]))
        model.browse(root.appendingPathComponent("next").path)
        try await eventually { model.locationValidated }
        model.browse(root.appendingPathComponent("remote").path)
        try await eventually { model.locationValidated && !model.isPreparingUpload }
        XCTAssertEqual(model.transferItems.count, 1, "拖入解析尚未完成时目录切走再切回也必须拒绝")
        XCTAssertNotNil(model.error)
        model.cancelQueuedTransfer(first.id)
        try await eventually { model.canTransfer }
    }

    @MainActor
    func testRunningPauseStopsProgressAndCancelAllowsNextQueuedTask() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let large = root.appendingPathComponent("local/large.bin"), next = root.appendingPathComponent("local/next.txt")
        try Data(repeating: 5, count: 8 * 1_048_576).write(to: large); try Data([8]).write(to: next)
        model.upload([large], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let first = try XCTUnwrap(model.transferItems.first)
        try await eventually { first.bytes > 0 }
        model.pauseTransfer(first.id)
        model.upload([next], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await Task.sleep(nanoseconds: 200_000_000)
        let pausedBytes = first.bytes
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(first.bytes, pausedBytes); XCTAssertEqual(first.bytesPerSecond, 0)
        model.cancelQueuedTransfer(first.id)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.transferItems.map(\.state), [.cancelled, .completed])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/large.bin").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/next.txt")), Data([8]))
        XCTAssertTrue(first.detail?.contains(".nc2shell-upload-") == true)
    }

    @MainActor
    func testQueuedPauseDoesNotBlockOtherModelAndCancellingHeadStartsNext() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        let other = RemoteFilesModel(environment: makeTestEnvironment(serial: true))
        defer { other.disconnect(); model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        other.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("next").path)
        try await eventually { other.canTransfer }
        let a = root.appendingPathComponent("local/a.txt"), b = root.appendingPathComponent("local/b.txt"), c = root.appendingPathComponent("local/c.txt")
        for source in [a, b, c] { try Data([1]).write(to: source) }
        model.upload([a], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.pauseTransfer(try XCTUnwrap(model.transferItems.first).id)
        model.upload([b], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let head = model.transferItems[1]
        model.pauseTransfer(head.id)
        model.upload([c], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        other.upload([a], expectedPath: other.path, connectionID: other.connectionID, revision: other.locationRevision)
        try await eventually { other.canTransfer }
        XCTAssertEqual(other.transferItems[0].state, .completed)
        model.resumeTransfer(model.transferItems[0].id)
        try await eventually { model.transferItems[0].state == .completed }
        XCTAssertFalse(model.canTransfer)
        model.createDirectory("must-not-create", expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/must-not-create").path))
        model.cancelQueuedTransfer(head.id)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.transferItems.map(\.state), [.completed, .cancelled, .completed])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/b.txt").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/c.txt")), Data([1]))
    }

    @MainActor
    func testRelocateUsesFileOperationLockAndReportsSkippedItemsAccurately() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.txt"] { try Data([4]).write(to: root.appendingPathComponent("remote/" + name)) }
        try Data([9]).write(to: root.appendingPathComponent("next/a.txt"))
        model.refresh(); try await eventually { model.canTransfer }
        let oldRevision = model.locationRevision, selected = model.files, source = model.path
        model.refresh(); try await eventually { model.canTransfer }
        model.relocate(selected, toDirectory: root.appendingPathComponent("next").path, copy: true,
                       expectedPath: source, connectionID: model.connectionID, revision: oldRevision)
        XCTAssertFalse(model.isManagingFiles)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("next/b.txt").path))
        model.relocate(model.files, toDirectory: root.appendingPathComponent("next").path, copy: true,
                       expectedPath: source, connectionID: model.connectionID, revision: model.locationRevision)
        XCTAssertTrue(model.isManagingFiles); XCTAssertFalse(model.canEnqueue)
        model.follow(root.appendingPathComponent("next").path)
        try await eventually { model.canTransfer }
        XCTAssertTrue(model.message?.contains("已处理 2/2") == true)
        XCTAssertTrue(model.message?.contains("跳过 1") == true)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("next/a.txt")), Data([9]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("next/b.txt")), Data([4]))
        XCTAssertEqual(model.path, root.appendingPathComponent("next").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/b.txt").path))
    }

    @MainActor
    func testConflictCancelKeepsRecoveryForOrdinaryTransferAndFinderWithoutAutomaticRetry() async throws {
        let (session, model, root) = try await connectedQueue(serial: true) { _, _, reply in reply(.cancel, false); return {} }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/a.txt"), remote = root.appendingPathComponent("remote/a.txt")
        try Data([1]).write(to: source); try Data([2]).write(to: remote)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.canTransfer }
        let upload = try XCTUnwrap(model.transferItems.first)
        XCTAssertEqual(upload.state, .cancelled, "用户在冲突框取消不应显示为失败")
        XCTAssertTrue(model.canRecover(upload))
        let file = try XCTUnwrap(model.files.first { $0.name == "a.txt" })
        let promise = try XCTUnwrap(model.promiseProvider(for: file) as? RemoteDownloadPromise)
        var callbacks = 0
        promise.filePromiseProvider(promise, writePromiseTo: source) { error in
            XCTAssertNotNil(error); callbacks += 1
        }
        try await eventually { callbacks == 1 && model.canTransfer }
        XCTAssertEqual(model.transferItems.last?.state, .cancelled)
        XCTAssertTrue(model.canRecover(try XCTUnwrap(model.transferItems.last)))
        XCTAssertEqual(callbacks, 1)
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
        XCTAssertEqual(try Data(contentsOf: remote), Data([2]))
    }
}
