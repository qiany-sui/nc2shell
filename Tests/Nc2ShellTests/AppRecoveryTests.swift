import XCTest
import Combine
import AppKit
import Nc2ShellCore
@testable import Nc2Shell

final class AppRecoveryTests: XCTestCase {
    @MainActor
    func testSessionEndWaitsForAllRecoveryWritersAndNotifiesOnlyOnce() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2shell-exit-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = TransferRecoveryManager(store: .init(directoryURL: root.appendingPathComponent("recovery")))
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")), recovery: manager)
        let profile = ConnectionProfile(name: "隔离服务器", host: "example.test", username: "nc")
        let first = try manager.register(.init(account: .init(profile: profile), name: "writer 1", direction: .upload,
                                               roots: [.init(localPath: "/local/a", remotePath: "/remote/a")]))
        let second = try manager.register(.init(account: .init(profile: profile), name: "writer 2", direction: .upload,
                                                roots: [.init(localPath: "/local/b", remotePath: "/remote/b")]))
        let session = try XCTUnwrap(model.connect(profile))
        XCTAssertFalse(model.workspace.hasRunningSessions)
        var callbacks = 0
        model.lifecycle.onAllWorkEnded = {
            callbacks += 1
            XCTAssertTrue(manager.activeIDs.isEmpty, "退出回复必须等检查点写入完成并释放占用")
        }
        session.onEnded?()
        XCTAssertEqual(callbacks, 0)
        await manager.finish(first, completed: false)
        await drainMainQueue()
        XCTAssertEqual(callbacks, 0, "仍有一个 writer 时不能退出")
        await manager.finish(second, completed: false)
        await drainMainQueue()
        XCTAssertEqual(callbacks, 1)
        XCTAssertNil(model.lifecycle.onAllWorkEnded)
        manager.refresh()
        await manager.waitForUpdates()
        session.onEnded?()
        session.onEnded?()
        await drainMainQueue()
        XCTAssertEqual(callbacks, 1, "重复发布与迟到进程通知不能重复回复退出请求")
        XCTAssertEqual(try manager.store.load().count, 2, "正常退出保留未完成任务的恢复记录")
    }

    @MainActor
    func testRecoveryWriterCompletionWithoutAnySessionReleasesExitWait() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2shell-exit-no-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = TransferRecoveryManager(store: .init(directoryURL: root.appendingPathComponent("recovery")))
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")), recovery: manager)
        let profile = ConnectionProfile(name: "隔离服务器", host: "example.test")
        let ticket = try manager.register(.init(account: .init(profile: profile), name: "writer", direction: .download,
                                                roots: [.init(localPath: "/local/a", remotePath: "/remote/a")]))
        var callbacks = 0
        model.lifecycle.onAllWorkEnded = { callbacks += 1 }
        model.lifecycle.disconnectAll()
        XCTAssertEqual(callbacks, 0)
        await manager.finish(ticket, completed: false)
        XCTAssertEqual(callbacks, 0, "Published 的 willChange 发生时状态尚未提交")
        await drainMainQueue()
        XCTAssertEqual(callbacks, 1)
        XCTAssertNil(model.lifecycle.onAllWorkEnded)
    }

    @MainActor
    func testExitWaitsForLastExclusiveFileOperationEvenAfterSessionEnds() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")))
        let operation = UUID()
        XCTAssertTrue(TransferPathReservations.shared.acquireExclusive(id: operation))
        defer { TransferPathReservations.shared.release(id: operation) }
        var callbacks = 0
        model.lifecycle.onAllWorkEnded = { callbacks += 1 }
        model.lifecycle.disconnectAll()
        XCTAssertTrue(model.lifecycle.hasActiveWork)
        XCTAssertEqual(callbacks, 0)
        TransferPathReservations.shared.release(id: operation)
        await drainMainQueue()
        XCTAssertEqual(callbacks, 1)
        XCTAssertFalse(model.lifecycle.hasActiveWork)
    }

    @MainActor
    func testExitWaitsForSettingsAndBookmarksWithoutPublishingHalfSavedChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let terminal = TerminalSettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let environment = makeTestEnvironment()
        let model = AppModel(connectionSnapshot: .read(store), settings: .init(terminal.configuration), environment: environment)
        let bookmarks = environment.directoryBookmarks
        let profile = ConnectionProfile(name: "bookmarks", host: "test.invalid")
        var changed = model.preferences
        changed.fontSize = 21
        let transfer = TransferPreferences(maxConcurrentTransfers: 3)
        ConfigurationIO.queue.suspend()
        var suspended = true
        defer { if suspended { ConfigurationIO.queue.resume() } }
        let write = Task { try await model.saveSettings(terminal: changed, transfer: transfer) }
        let bookmark = Task { try await bookmarks.toggle("/captured", profile: profile) }
        try await eventually { model.isSavingConfiguration && bookmarks.isSaving }
        await assertConfigurationRejected { try await bookmarks.toggle("/later", profile: profile) }
        await assertConfigurationRejected { try await model.saveSettings(terminal: .init(), transfer: .init()) }
        XCTAssertTrue(bookmarks.bookmarks.isEmpty)
        XCTAssertEqual(model.preferences, TerminalPreferences())
        XCTAssertEqual(model.transferSettings.preferences, TransferPreferences())
        var replies = 0
        model.lifecycle.onAllWorkEnded = {
            replies += 1
            XCTAssertEqual(bookmarks.paths(for: profile), ["/captured"])
            XCTAssertEqual(model.preferences, changed)
            XCTAssertEqual(model.transferSettings.preferences, transfer)
        }
        model.lifecycle.disconnectAll()
        XCTAssertEqual(replies, 0)
        ConfigurationIO.queue.resume()
        suspended = false
        try await write.value
        try await bookmark.value
        XCTAssertEqual(replies, 1)
        XCTAssertFalse(model.lifecycle.hasActiveWork)
        XCTAssertEqual(try terminal.load(), changed)
    }

    @MainActor
    func testWorkAlreadyEndedWhileQuitConfirmationWasOpenStillCompletesOnce() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2shell-exit-idle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")))
        var callbacks = 0
        model.lifecycle.onAllWorkEnded = { callbacks += 1 }
        model.lifecycle.disconnectAll()
        model.lifecycle.disconnectAll()
        XCTAssertEqual(callbacks, 1)
        XCTAssertNil(model.lifecycle.onAllWorkEnded)
    }

    @MainActor
    func testRecoveryChangesReachAppObserversWithoutAnySession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2shell-app-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = TransferRecoveryManager(store: .init(directoryURL: root.appendingPathComponent("recovery")))
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")), recovery: manager)
        var notifications = 0
        let observer = model.objectWillChange.sink { notifications += 1 }
        let profile = ConnectionProfile(name: "隔离服务器", host: "example.test", username: "nc")
        let record = RecoverableTransfer(account: .init(profile: profile), name: "恢复文件", direction: .upload,
                                         roots: [.init(localPath: "/local/file", remotePath: "/remote/file")])
        try manager.store.save(record)
        manager.refresh()
        await manager.waitForUpdates()
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertGreaterThan(notifications, 0)
        XCTAssertEqual(model.recovery.pendingRecords, [record])
        notifications = 0
        try await manager.removeRecord(record)
        XCTAssertGreaterThan(notifications, 0)
        XCTAssertEqual(model.recovery.pendingRecords, [])
        withExtendedLifetime(observer) {}
    }

    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
