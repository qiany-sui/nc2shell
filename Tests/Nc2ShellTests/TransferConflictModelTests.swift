import XCTest
import AppKit
import Nc2ShellCore
@testable import Nc2Shell

final class TransferConflictModelTests: XCTestCase {
    @MainActor
    func testBatchDownloadSkipsConflictsAndContinuesWithAccurateSummary() async throws {
        var prompts = 0
        let (session, model, root) = try await connectedQueue { _, _, reply in prompts += 1; reply(.skip, true); return {} }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.txt", "c.txt"] { try Data("remote".utf8).write(to: root.appendingPathComponent("remote/" + name)) }
        for name in ["a.txt", "b.txt"] { try Data("keep".utf8).write(to: root.appendingPathComponent("local/" + name)) }
        model.refresh(); try await eventually { model.canTransfer }
        model.download(model.files, into: root.appendingPathComponent("local"), expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.canTransfer && model.message?.contains("3/3") == true }
        XCTAssertNil(model.error); XCTAssertEqual(prompts, 1)
        XCTAssertTrue(model.message?.contains("跳过 2") == true)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("local/a.txt")), "keep")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("local/b.txt")), "keep")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("local/c.txt")), "remote")
    }

    @MainActor
    func testUploadConflictUsesCapturedTargetIfFollowingChangesBeforeDisplay() async throws {
        var reply: TransferConflictPrompt.Reply?
        let (session, model, root) = try await connectedQueue { _, _, respond in reply = respond; return {} }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/a.txt")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: root.appendingPathComponent("remote/a.txt"))

        var blockerReply: TransferConflictPrompt.Reply?
        let blocker = TransferConflictPrompt(server: "隔离弹窗") { _, _, respond in blockerReply = respond; return {} }
        defer { blocker.cancel() }
        let blockerTask = Task {
            try await blocker.resolve(TransferConflict(sourcePath: "/source/a", destinationPath: "/target/a",
                                                       sourceIsDirectory: false, destinationIsDirectory: false, canKeepBoth: true))
        }
        try await eventually { blockerReply != nil }
        model.upload([source], expectedPath: model.path, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { model.transferItems.last?.isWaitingForConflict == true }
        XCTAssertNil(reply)
        let next = root.appendingPathComponent("next").path
        model.follow(next)
        try await eventually { model.path == next && model.locationValidated }
        try XCTUnwrap(blockerReply)(.skip, false)
        _ = try await blockerTask.value
        try await eventually { reply != nil }
        try XCTUnwrap(reply)(.keepBoth, false)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.path, next)
        XCTAssertEqual(model.transferItems.last?.state, .completed)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("remote/a.txt")), "old")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("remote/a (2).txt")), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("next/a.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("next/a (2).txt").path))
    }

    @MainActor
    func testUploadConflictRejectsPendingDecisionAfterFollowingRoundTrip() async throws {
        var reply: TransferConflictPrompt.Reply?
        let (session, model, root) = try await connectedQueue { _, _, respond in reply = respond; return {} }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("local/a.txt")
        let target = root.appendingPathComponent("remote/a.txt")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: target)

        let original = model.path
        let next = root.appendingPathComponent("next").path
        model.upload([source], expectedPath: original, connectionID: model.connectionID, revision: model.locationRevision)
        try await eventually { reply != nil }
        let revision = model.locationRevision
        model.follow(next)
        try await eventually { model.path == next && model.locationValidated }
        model.follow(original)
        try await eventually { model.path == original && model.locationValidated }
        XCTAssertNotEqual(model.locationRevision, revision)
        try XCTUnwrap(reply)(.keepBoth, true)
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.transferItems.last?.state, .failed)
        XCTAssertTrue(model.transferItems.last?.detail?.contains("目录") == true)
        XCTAssertEqual(try String(contentsOf: target), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("remote/a (2).txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("next/a.txt").path))
    }

    @MainActor
    func testFinderConflictKeepsGivenTargetAndDisconnectCompletesEachPromiseOnce() async throws {
        var reply: TransferConflictPrompt.Reply?
        var closes = 0
        let (session, model, root) = try await connectedQueue { _, conflict, respond in
            XCTAssertFalse(conflict.canKeepBoth)
            reply = respond
            return { closes += 1 }
        }
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.txt"] {
            try Data("remote".utf8).write(to: root.appendingPathComponent("remote/" + name))
            try Data("local".utf8).write(to: root.appendingPathComponent("local/" + name))
        }
        model.refresh(); try await eventually { model.canTransfer }
        let promises = try model.files.map { try XCTUnwrap(model.promiseProvider(for: $0) as? RemoteDownloadPromise) }
        RemoteDownloadPromise.group(promises)
        var callbacks = [0, 0]
        for (index, promise) in promises.enumerated() {
            let name = index == 0 ? "a.txt" : "b.txt"
            promise.filePromiseProvider(promise, writePromiseTo: root.appendingPathComponent("local/" + name)) { error in
                XCTAssertNotNil(error); callbacks[index] += 1
            }
        }
        try await eventually { reply != nil }
        let staleReply = try XCTUnwrap(reply)
        model.disconnect()
        try await eventually { callbacks == [1, 1] }
        staleReply(.replace, true)
        XCTAssertEqual(callbacks, [1, 1]); XCTAssertEqual(closes, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("local/a.txt")), "local")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("local/b.txt")), "local")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("local/a (2).txt").path))
    }
}
