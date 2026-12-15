import XCTest
import Combine
import Nc2ShellCore
@testable import Nc2Shell

final class ParallelTransferIntegrationTests: XCTestCase {
    @MainActor
    private func connected(conflictPresenter: TransferConflictPrompt.Presenter? = nil) async throws -> (TerminalSession, RemoteFilesModel, TransferSettingsController, TransferRecoveryManager, URL) {
        let fixture = try loopbackFixture()
        let profile = fixture.profile("并行验收")
        let session = TerminalSession(profile: profile, environment: makeTestEnvironment(), argumentBuilder: fixture.arguments)
        session.start(); try await eventually { session.state == .connected }
        let root = URL(fileURLWithPath: fixture.directory).appendingPathComponent("parallel-app-\(UUID())")
        for name in ["local", "remote", "downloads", "second"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let settings = TransferSettingsController(store: .init(fileURL: root.appendingPathComponent("settings.json")))
        var preferences = settings.preferences; preferences.uploadLimitKiB = 512
        settings.applyPreferences(preferences)
        let recovery = TransferRecoveryManager(store: .init(directoryURL: root.appendingPathComponent("recovery")))
        let model = RemoteFilesModel(environment: makeTestEnvironment(recovery: recovery, transferSettings: settings), conflictPresenter: conflictPresenter ?? { _, _, reply in reply(.skip, false); return {} })
        model.connect(profile: profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("remote").path)
        try await eventually { model.canTransfer }
        return (session, model, settings, recovery, root)
    }

    @MainActor
    func testOneThroughFourSlotsRetainPausedJobsAndAdmitOnlyOneSuccessor() async throws {
        let (session, model, settings, recovery, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for limit in 1...4 {
            var preferences = settings.preferences
            preferences.maxConcurrentTransfers = limit
            settings.applyPreferences(preferences)
            for index in 0...limit {
                let url = root.appendingPathComponent("local/slot-\(limit)-\(index)")
                try Data([UInt8(index)]).write(to: url)
                model.upload([url], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
                if index < limit { model.pauseTransfer(try XCTUnwrap(model.transferItems.last).id) }
            }
            let items = model.transferItems
            XCTAssertEqual(items.map(\.state), Array(repeating: .paused, count: limit) + [.queued])
            XCTAssertEqual(recovery.activeIDs.count, limit + 1)
            model.resumeTransfer(try XCTUnwrap(items.first).id)
            try await eventually { items.last?.state == .completed }
            XCTAssertEqual(items.first?.state, .completed)
            XCTAssertTrue(items.dropFirst().dropLast().allSatisfy { $0.state == .paused && $0.bytes == 0 })
            for item in items where item.state == .paused { model.resumeTransfer(item.id) }
            try await eventually { model.canTransfer && recovery.activeIDs.isEmpty }
            XCTAssertTrue(items.allSatisfy { $0.state == .completed })
            for index in 0...limit {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/slot-\(limit)-\(index)")), Data([UInt8(index)]))
            }
            model.clearFinishedTransfers()
        }
    }

    @MainActor
    func testTwoUploadsAdvanceAndCancellingOneDoesNotStopOther() async throws {
        let (session, model, _, recovery, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("local/a.bin"), b = root.appendingPathComponent("local/b.bin")
        let data = Data(repeating: 7, count: 1_048_576)
        try data.write(to: a); try data.write(to: b)
        model.upload([a], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.upload([b], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let first = model.transferItems[0], second = model.transferItems[1]
        try await eventually { first.bytes > 0 && second.bytes > 0 && !first.state.isFinished && !second.state.isFinished }
        model.cancelQueuedTransfer(first.id)
        try await eventually { first.state == .cancelled && second.state == .completed && recovery.activeIDs.isEmpty }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/b.bin")), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/a.bin").path))
        XCTAssertEqual(recovery.pendingRecords.count, 1)
    }

    @MainActor
    func testConcurrencyChangeKeepsRunningSlotsAndPausedTask() async throws {
        let (session, model, settings, _, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b", "c"] {
            let source = root.appendingPathComponent("local/" + name)
            try Data([1, 2, 3]).write(to: source)
            model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
            if name != "c" { model.pauseTransfer(try XCTUnwrap(model.transferItems.last).id) }
        }
        XCTAssertEqual(model.transferItems.map(\.state), [.paused, .paused, .queued])
        var preferences = settings.preferences; preferences.maxConcurrentTransfers = 1
        settings.applyPreferences(preferences)
        model.resumeTransfer(model.transferItems[0].id)
        try await eventually { model.transferItems[0].state == .completed }
        XCTAssertEqual(model.transferItems[1].state, .paused)
        XCTAssertEqual(model.transferItems[2].state, .queued)
        preferences.maxConcurrentTransfers = 2; settings.applyPreferences(preferences)
        try await eventually { model.transferItems[2].state == .completed }
        XCTAssertEqual(model.transferItems[1].state, .paused)
        model.cancelQueuedTransfer(model.transferItems[1].id)
        try await eventually { model.canTransfer }
    }

    @MainActor
    func testAnotherModelCannotWriteSameTargetUntilFirstStops() async throws {
        let (session, model, settings, recovery, root) = try await connected()
        let other = RemoteFilesModel(environment: makeTestEnvironment(recovery: recovery, transferSettings: settings), conflictPresenter: { _, _, reply in reply(.skip, false); return {} })
        other.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: model.path)
        defer { other.disconnect(); model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        try await eventually { other.canTransfer }
        let a = root.appendingPathComponent("local/same.txt"), b = root.appendingPathComponent("second/same.txt")
        try Data([1]).write(to: a); try Data([2]).write(to: b)
        model.upload([a], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.pauseTransfer(model.transferItems[0].id)
        other.upload([b], expectedPath: other.path, connectionID: other.connectionID, revision: other.locationRevision)
        XCTAssertEqual(other.transferItems[0].state, .queued)
        model.cancelQueuedTransfer(model.transferItems[0].id)
        try await eventually { other.transferItems[0].state == .completed }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/same.txt")), Data([2]))
    }

    @MainActor
    func testFinderBatchCanFinishWhileIndependentUploadIsPaused() async throws {
        let (session, model, _, recovery, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.txt"] { try Data(name.utf8).write(to: root.appendingPathComponent("remote/" + name)) }
        model.refresh(); try await eventually { model.canTransfer }
        let promises = try model.files.map { try XCTUnwrap(model.promiseProvider(for: $0) as? RemoteDownloadPromise) }
        RemoteDownloadPromise.group(promises)
        let source = root.appendingPathComponent("local/block.bin"); try Data([4]).write(to: source)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.pauseTransfer(model.transferItems[0].id)
        var callbacks = [0, 0]
        for (index, promise) in promises.enumerated() {
            promise.filePromiseProvider(promise, writePromiseTo: root.appendingPathComponent("downloads/\(index).txt")) { error in
                XCTAssertNil(error); callbacks[index] += 1
            }
        }
        try await eventually { callbacks == [1, 1] }
        XCTAssertEqual(model.transferItems[0].state, .paused)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("downloads/0.txt")), Data("a.txt".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("downloads/1.txt")), Data("b.txt".utf8))
        model.cancelQueuedTransfer(model.transferItems[0].id)
        try await eventually { recovery.activeIDs.isEmpty }
        XCTAssertEqual(callbacks, [1, 1])
    }

    @MainActor
    func testDisconnectCancelsBothAndLateCompletionDoesNotCancelNewTask() async throws {
        let (session, model, _, recovery, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a.bin", "b.bin"] {
            let source = root.appendingPathComponent("local/" + name)
            try Data(repeating: 5, count: 1_048_576).write(to: source)
            model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        }
        try await eventually { model.transferItems.allSatisfy { $0.bytes > 0 && !$0.state.isFinished } }
        model.disconnect()
        model.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("remote").path)
        try await eventually { model.canEnqueue }
        let source = root.appendingPathComponent("local/new.txt"); try Data([9]).write(to: source)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.transferItems.last?.state == .completed && recovery.activeIDs.isEmpty }
        XCTAssertEqual(Array(model.transferItems.prefix(2)).map(\.state), [.failed, .failed])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/new.txt")), Data([9]))
    }

    @MainActor
    func testFileManagementWaitsForAnotherModelsWriterToFinish() async throws {
        let (session, model, settings, _, root) = try await connected()
        let other = RemoteFilesModel(environment: makeTestEnvironment(transferSettings: settings))
        other.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: model.path)
        defer { other.disconnect(); model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        try await eventually { other.canManageFiles }
        let source = root.appendingPathComponent("local/a.txt"); try Data([1]).write(to: source)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        model.pauseTransfer(model.transferItems[0].id)
        XCTAssertFalse(other.canManageFiles)
        other.createDirectory("blocked", expectedPath: other.path, connectionID: other.connectionID, revision: other.locationRevision)
        XCTAssertNotNil(other.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/blocked").path))
        model.cancelQueuedTransfer(model.transferItems[0].id)
        try await eventually { other.canManageFiles }
        other.createDirectory("allowed", expectedPath: other.path, connectionID: other.connectionID, revision: other.locationRevision)
        try await eventually { other.canManageFiles }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/allowed").path))
    }

    @MainActor
    func testParallelConflictsPresentInOrderAndCancelOnlyTheirOwnTask() async throws {
        var presented: [TransferConflict] = []
        var replies: [(TransferConflictChoice, Bool) -> Void] = []
        let (session, model, _, recovery, root) = try await connected(conflictPresenter: { _, conflict, reply in
            presented.append(conflict); replies.append(reply); return {}
        })
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.txt"] {
            let source = root.appendingPathComponent("local/" + name)
            try Data("new".utf8).write(to: source)
            try Data("old".utf8).write(to: root.appendingPathComponent("remote/" + name))
            model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        }
        try await eventually { model.transferItems.allSatisfy(\.isWaitingForConflict) }
        XCTAssertEqual(presented.count, 1)
        let firstName = URL(fileURLWithPath: try XCTUnwrap(presented.first).sourcePath).lastPathComponent
        let first = try XCTUnwrap(model.transferItems.first { $0.name == firstName })
        model.cancelQueuedTransfer(first.id)
        try await eventually { presented.count == 2 && first.state == .cancelled }
        replies[1](.keepBoth, false)
        try await eventually { model.transferItems.allSatisfy { $0.state.isFinished } && recovery.activeIDs.isEmpty }
        let secondName = URL(fileURLWithPath: presented[1].sourcePath).lastPathComponent
        XCTAssertEqual(model.transferItems.first { $0.name == secondName }?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/" + firstName)), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/" + secondName)), Data("old".utf8))
        let kept = (secondName as NSString).deletingPathExtension + " (2).txt"
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/" + kept)), Data("new".utf8))
    }

    @MainActor
    func testDisconnectedRowsCannotReleaseRecoveryOrFinderBeforeWritersFinish() async throws {
        let (session, model, settings, recovery, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        var preferences = settings.preferences; preferences.uploadLimitKiB = 64; preferences.downloadLimitKiB = 64
        settings.applyPreferences(preferences)
        let data = Data(repeating: 1, count: 1_048_576)
        try data.write(to: root.appendingPathComponent("local/upload.bin"))
        try data.write(to: root.appendingPathComponent("remote/download.bin"))
        model.refresh(); try await eventually { model.canTransfer }
        let file = try XCTUnwrap(model.files.first { $0.name == "download.bin" })
        let promise = try XCTUnwrap(model.promiseProvider(for: file) as? RemoteDownloadPromise)
        var callbacks = 0
        promise.filePromiseProvider(promise, writePromiseTo: root.appendingPathComponent("downloads/download.bin")) { error in
            XCTAssertNotNil(error); callbacks += 1
        }
        model.upload([root.appendingPathComponent("local/upload.bin")], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.transferItems.count == 2 && model.transferItems.allSatisfy { $0.bytes > 0 && !$0.state.isFinished } }
        let items = model.transferItems
        let recoveryIDs = Set(items.map(\.recoveryID))
        XCTAssertEqual(recovery.activeIDs, recoveryIDs)
        model.disconnect()
        for item in items {
            model.pauseTransfer(item.id)
            model.resumeTransfer(item.id)
            model.cancelQueuedTransfer(item.id)
        }
        // 同一个主线程回合尚未归还异步操作，任何行操作都不能提前宣告清理结束。
        XCTAssertEqual(recovery.activeIDs, recoveryIDs)
        XCTAssertEqual(callbacks, 0)
        try await eventually { recovery.activeIDs.isEmpty && callbacks == 1 && items.allSatisfy { $0.state.isFinished } }
        XCTAssertEqual(items.map(\.state), [.failed, .failed])
    }

    @MainActor
    private func waitForPaths(_ recovery: TransferRecoveryManager) async {
        await recovery.waitForUpdates()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            TransferPaths.queue.async { DispatchQueue.main.async { done.resume() } }
        }
    }

    @MainActor
    func testOnlyIndependentJobCanPassBlockedMultiRootAndItsWaitingSuccessors() async throws {
        var held: TransferConflictPrompt.Reply?
        var asks = 0
        let (session, model, _, recovery, root) = try await connected { _, _, reply in
            asks += 1
            if asks == 1 { held = reply } else { reply(.skip, false) }
            return {}
        }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let names = ["x", "y", "y (2)", "z", "z (2)", "free"]
        let local = names.map { root.appendingPathComponent("local/\($0).txt") }
        let remote = names.map { root.appendingPathComponent("remote/\($0).txt") }
        for (index, url) in local.enumerated() { try Data([UInt8(index)]).write(to: url) }
        try Data([42]).write(to: remote[0])
        func send(_ indices: [Int]) {
            model.upload(indices.map { local[$0] }, expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        }
        send([0])
        try await eventually { held != nil }
        send([0, 1])
        send([2, 3])
        send([4])
        send([5])
        let items = model.transferItems
        XCTAssertEqual(items.count, 5)
        await waitForPaths(recovery)
        XCTAssertNotEqual(items.last?.state, .queued)
        if items.last?.state != .queued {
            try await eventually { items.last?.state == .completed }
            XCTAssertEqual(try Data(contentsOf: remote[5]), Data([5]))
            XCTAssertEqual(recovery.activeIDs.count, 4)
        }
        XCTAssertTrue(items[0].isWaitingForConflict)
        XCTAssertTrue(items[1...3].allSatisfy { $0.state == .queued })
        XCTAssertTrue(remote[1...4].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(asks, 1)
        try XCTUnwrap(held)(.skip, false)
        try await eventually { model.canTransfer && recovery.activeIDs.isEmpty }
        XCTAssertEqual(model.transferItems.map(\.id), items.map(\.id))
        XCTAssertTrue(items.allSatisfy { $0.state == .completed })
        XCTAssertEqual(try Data(contentsOf: remote[0]), Data([42]))
        for i in 1..<names.count { XCTAssertEqual(try Data(contentsOf: remote[i]), Data([UInt8(i)])) }
        XCTAssertTrue(TransferPathReservations.shared.isIdle)
    }

    @MainActor
    func testSerialLimitAndQueuedPauseBlockPassingUntilResumeAndCancelReleasesWaitingPaths() async throws {
        let (session, model, settings, recovery, root) = try await connected()
        let reservations = TransferPathReservations.shared, id = UUID()
        defer {
            reservations.release(id: id)
            model.disconnect(); session.disconnect()
            try? FileManager.default.removeItem(at: root)
        }
        let x = root.appendingPathComponent("local/x"), y = root.appendingPathComponent("local/y")
        let free = root.appendingPathComponent("local/free")
        for file in [x, y, free] { try Data([1]).write(to: file) }
        let held = try TransferPathReservations.Scope.capture(roots: [.init(localPath: x.path, remotePath: model.path + "/x")], upload: true)
        XCTAssertTrue(reservations.acquire(id: id, scopes: .init(held)))
        var preferences = settings.preferences
        preferences.maxConcurrentTransfers = 1
        settings.applyPreferences(preferences)
        for files in [[x, y], [y], [free]] {
            model.upload(files, expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        }
        let items = model.transferItems
        await waitForPaths(recovery)
        XCTAssertEqual(items.map(\.state), [.queued, .queued, .queued])
        model.pauseTransfer(items[0].id)
        preferences.maxConcurrentTransfers = 2
        settings.applyPreferences(preferences)
        await waitForPaths(recovery)
        XCTAssertEqual(items.map(\.state), [.paused, .queued, .queued])
        model.resumeTransfer(items[0].id)
        XCTAssertNotEqual(items[2].state, .queued)
        if items[2].state != .queued { try await eventually { items[2].state == .completed } }
        XCTAssertEqual(items[1].state, .queued)
        model.cancelQueuedTransfer(items[0].id)
        try await eventually { items[1].state == .completed && items[2].state == .completed && recovery.activeIDs.isEmpty }
        XCTAssertEqual(items[0].state, .cancelled)
        XCTAssertEqual(recovery.pendingRecords.map(\.id), [items[0].recoveryID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/x").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/y")), Data([1]))
    }

    @MainActor
    func testPausingAnAlreadyBlockedBatchStopsPassingAndCancellationFreesItsOtherRoot() async throws {
        let (session, model, _, recovery, root) = try await connected()
        let reservations = TransferPathReservations.shared, owner = UUID()
        defer {
            reservations.release(id: owner)
            model.disconnect(); session.disconnect()
            try? FileManager.default.removeItem(at: root)
        }
        let files = ["x", "y", "free"].map { root.appendingPathComponent("local/\($0)") }
        for file in files { try Data([7]).write(to: file) }
        let scopes = try TransferPathReservations.Scope.capture(roots: [.init(localPath: files[0].path, remotePath: model.path + "/x")], upload: true)
        XCTAssertTrue(reservations.acquire(id: owner, scopes: .init(scopes)))
        func send(_ urls: [URL]) {
            model.upload(urls, expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        }
        send([files[0]])
        send([files[0], files[1]])
        send([files[1]])
        await waitForPaths(recovery)
        XCTAssertEqual(model.transferItems.map(\.state), [.queued, .queued, .queued])
        model.pauseTransfer(model.transferItems[1].id)
        send([files[2]])
        await waitForPaths(recovery)
        let items = model.transferItems
        XCTAssertEqual(items.map(\.state), [.queued, .paused, .queued, .queued])
        model.cancelQueuedTransfer(items[1].id)
        try await eventually { items[2].state == .completed && items[3].state == .completed }
        XCTAssertEqual(items[0].state, .queued)
        reservations.release(id: owner)
        try await eventually { items[0].state == .completed && recovery.activeIDs.isEmpty }
        XCTAssertEqual(recovery.pendingRecords.map(\.id), [items[1].recoveryID])
        XCTAssertTrue(reservations.isIdle)
    }
}
