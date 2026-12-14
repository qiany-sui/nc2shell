import XCTest
import AppKit
import Combine
import Nc2ShellCore
@testable import Nc2Shell

final class TransferQueueFeedbackIntegrationTests: XCTestCase {
    @MainActor
    func testCompactTransferBadgeTracksOtherUnfinishedTasksAfterQueuedCancellation() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/source")
        try Data([1]).write(to: source)
        func enqueue() throws -> TransferQueueItem {
            model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
            return try XCTUnwrap(model.transferItems.last)
        }
        let completed = try enqueue()
        try await eventually { model.canTransfer }
        XCTAssertEqual(completed.state, .completed)
        let first = try enqueue()
        model.pauseTransfer(first.id)
        let queued = try enqueue()
        let other = try enqueue()
        let card = CompactTransferView(item: first, model: model, summary: nil, showTransfers: {})
        XCTAssertEqual(card.additionalTransferLabel, "+2 项进行中/排队")

        var changed = false
        let observation = model.objectWillChange.sink { changed = true }
        defer { observation.cancel() }
        model.cancelQueuedTransfer(queued.id)
        XCTAssertTrue(changed, "只取消后台排队项也必须通知紧凑卡片刷新")
        XCTAssertEqual(card.additionalTransferLabel, "+1 项进行中/排队")
        model.cancelQueuedTransfer(other.id)
        XCTAssertNil(card.additionalTransferLabel)
        model.cancelQueuedTransfer(first.id)
        try await eventually { first.state.isFinished }
    }

    @MainActor
    func testMixedUploadEstimateWaitAndSkipFinishWithActualBytesThenDownloadEstimatesDirectories() async throws {
        var reply: TransferConflictPrompt.Reply?
        let (session, model, root) = try await connectedQueue(serial: true) { _, _, respond in reply = respond; return {} }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("local/目录"), file = root.appendingPathComponent("local/skip.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4, 5]).write(to: folder.appendingPathComponent("nested"))
        try Data([6, 7, 8]).write(to: file)
        try Data([9, 9, 9]).write(to: root.appendingPathComponent("remote/skip.txt"))
        model.upload([folder, file], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let upload = try XCTUnwrap(model.transferItems.first)
        XCTAssertTrue(upload.isEstimating)
        try await eventually { reply != nil }
        XCTAssertEqual(upload.estimatedTotalBytes, 8)
        XCTAssertTrue(upload.isWaitingForConflict)
        XCTAssertEqual(upload.position, .init(name: "skip.txt", index: 2, count: 2))
        XCTAssertNil(upload.remainingTime())
        try XCTUnwrap(reply)(.skip, false)
        try await eventually { model.canTransfer }
        XCTAssertEqual(upload.state, .completed)
        XCTAssertEqual(upload.bytes, 5)
        XCTAssertTrue(upload.detail?.contains("跳过 1") == true)
        model.download(model.files, into: root.appendingPathComponent("download"), expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.canTransfer }
        let download = try XCTUnwrap(model.transferItems.last)
        XCTAssertEqual(download.estimatedTotalBytes, 8)
        XCTAssertEqual(download.position?.index, 2)
        XCTAssertEqual(download.position?.count, 2)
        XCTAssertEqual(download.position?.name, model.files.last?.name)
        XCTAssertEqual(download.bytes, 8)
        XCTAssertEqual(download.state, .completed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("download/目录/nested")), Data([1, 2, 3, 4, 5]))
    }

    @MainActor
    func testClearRemovesOnlySuccessAndRecoveryReestimatesMissingSource() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("local/good"), missing = root.appendingPathComponent("local/missing")
        try Data([1]).write(to: good)
        model.upload([good], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.canTransfer }
        model.upload([missing], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.canTransfer }
        let failed = try XCTUnwrap(model.transferItems.last)
        XCTAssertEqual(failed.state, .failed)
        model.upload([good], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let paused = try XCTUnwrap(model.transferItems.last)
        model.pauseTransfer(paused.id)
        model.upload([good], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let queued = try XCTUnwrap(model.transferItems.last)
        model.upload([good], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let cancelled = try XCTUnwrap(model.transferItems.last)
        model.cancelQueuedTransfer(cancelled.id)
        model.clearCompletedTransfers()
        XCTAssertEqual(model.transferItems.map(\.id), [failed.id, paused.id, queued.id, cancelled.id])
        XCTAssertEqual(model.transferItems.map(\.state), [.failed, .paused, .queued, .cancelled])
        XCTAssertTrue(model.canRecover(failed))
        try Data([1, 2, 3, 4]).write(to: missing)
        model.recoverTransfer(failed.recoveryID)
        model.cancelQueuedTransfer(paused.id)
        try await eventually { model.canTransfer }
        let retried = try XCTUnwrap(model.transferItems.last)
        XCTAssertEqual(retried.state, .completed)
        XCTAssertEqual(retried.estimatedTotalBytes, 4)
        XCTAssertEqual(retried.bytes, 4)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/missing")), Data([1, 2, 3, 4]))
        model.clearCompletedTransfers()
        XCTAssertEqual(model.transferItems.map(\.state), [.failed, .cancelled, .cancelled])

        model.upload([missing], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let continuing = try XCTUnwrap(model.transferItems.last)
        model.pauseTransfer(continuing.id)
        model.upload([missing], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let waiting = try XCTUnwrap(model.transferItems.last)
        model.clearFinishedTransfers()
        XCTAssertEqual(model.transferItems.map(\.id), [continuing.id, waiting.id])
        XCTAssertFalse(model.canRecover(failed))
        model.resumeTransfer(continuing.id)
        try await eventually { model.canTransfer }
        XCTAssertTrue(model.transferItems.allSatisfy { $0.state == .completed })
        model.clearFinishedTransfers()
        XCTAssertTrue(model.transferItems.isEmpty)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("remote/missing")), Data([1, 2, 3, 4]))
    }

    @MainActor
    func testClearingInsideFinderCallbackKeepsLaterRequestsAndExactlyOnceCompletions() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b"] { try Data([1, 2]).write(to: root.appendingPathComponent("remote/" + name)) }
        model.refresh(); try await eventually { model.canTransfer }
        let promises = try model.files.sorted { $0.name < $1.name }.map { try XCTUnwrap(model.promiseProvider(for: $0) as? RemoteDownloadPromise) }
        RemoteDownloadPromise.group(promises)
        var callbacks = [0, 0]
        for (index, promise) in promises.enumerated() {
            promise.filePromiseProvider(promise, writePromiseTo: root.appendingPathComponent("download/finder-\(index)")) { error in
                XCTAssertNil(error)
                XCTAssertEqual(model.transferItems.last?.estimatedTotalBytes, 2)
                callbacks[index] += 1
                model.clearCompletedTransfers()
            }
        }
        try await eventually { callbacks == [1, 1] && model.canTransfer }
        XCTAssertTrue(model.transferItems.isEmpty)
        for index in 0..<2 { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("download/finder-\(index)")), Data([1, 2])) }
        model.clearCompletedTransfers()
        XCTAssertEqual(callbacks, [1, 1])
    }

    @MainActor
    func testDisconnectWhileStatisticsPausedCannotPublishIntoReconnectedQueue() async throws {
        let (session, model, root) = try await connectedQueue(serial: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/source")
        try Data([1, 2, 3]).write(to: source)
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        let old = try XCTUnwrap(model.transferItems.first)
        model.pauseTransfer(old.id)
        XCTAssertTrue(old.isEstimating)
        model.disconnect()
        model.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("remote").path)
        try await eventually { model.canTransfer && old.state.isFinished }
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.canTransfer }
        XCTAssertEqual(old.state, .failed)
        XCTAssertNil(old.estimatedTotalBytes)
        XCTAssertEqual(old.bytes, 0)
        XCTAssertEqual(model.transferItems.last?.bytes, 3)
        XCTAssertEqual(model.transferItems.last?.state, .completed)
        model.clearCompletedTransfers()
        XCTAssertEqual(model.transferItems.map(\.id), [old.id])
    }
}
