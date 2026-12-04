import AppKit
import SwiftUI
import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class NavigationIntegrationTests: XCTestCase {
    @MainActor
    private func connected() async throws -> (TerminalSession, RemoteFilesModel, URL) {
        guard let path = ProcessInfo.processInfo.environment["NC2SHELL_TEST_FIXTURE"] else { throw XCTSkip("需要隔离 SSH 服务") }
        let fixture = try JSONDecoder().decode(SSHIntegrationTests.Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let root = URL(fileURLWithPath: fixture.directory).appendingPathComponent("navigation-\(UUID())")
        for name in ["a", "b", "c", "d"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let profile = ConnectionProfile(name: "导航验收", host: "127.0.0.1", port: fixture.port, username: "key-test", identityFile: fixture.key)
        let session = TerminalSession(profile: profile, directoryBookmarks: self.makeTestDirectoryBookmarks()) { profile, control in
            ["-F", "/dev/null", "-o", "UserKnownHostsFile=\(fixture.knownHosts)", "-o", "GlobalKnownHostsFile=/dev/null",
             "-o", "StrictHostKeyChecking=yes", "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes"] + (try SSHCommand.arguments(profile: profile, controlPath: control))
        }
        session.start()
        try await eventually { session.state == .connected }
        let model = RemoteFilesModel()
        model.connect(profile: profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("a").path)
        try await eventually { model.canTransfer }
        return (session, model, root)
    }

    @MainActor
    func testSameDirectoryRefreshKeepsExistingSelectionAndRejectsStaleOperations() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a")
        let keep = a.appendingPathComponent("keep.txt"), remove = a.appendingPathComponent("remove.txt")
        let b = root.appendingPathComponent("b")
        for file in [keep, remove, b.appendingPathComponent("keep.txt")] {
            try Data([1]).write(to: file)
        }
        model.refresh()
        try await eventually { model.locationValidated && model.files.count == 2 }

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 355, height: 530),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: RemoteFilesView(session: session, model: model))
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await eventually { self.fileTable(in: host)?.numberOfRows == 2 }
        let table = try XCTUnwrap(fileTable(in: host))
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        let revision = model.locationRevision, connection = model.connectionID

        try FileManager.default.removeItem(at: remove)
        model.refresh()
        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.files.isEmpty)
        XCTAssertNotEqual(model.locationRevision, revision)
        try await eventually { model.locationValidated && table.numberOfRows == 1 }
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 0))
        model.upload([keep], expectedPath: a.path, connectionID: connection, revision: revision)
        XCTAssertTrue(model.transferItems.isEmpty)
        XCTAssertTrue(model.error?.contains("目录列表已变化") == true)

        model.browse(b.path)
        try await eventually { model.locationValidated && model.path == b.path && table.numberOfRows == 1 }
        XCTAssertTrue(table.selectedRowIndexes.isEmpty, "新目录即使有同名文件也不得恢复旧选中")

        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        model.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: b.path)
        try await eventually { model.locationValidated && model.path == b.path && self.fileTable(in: host)?.numberOfRows == 1 }
        let reconnectedTable = try XCTUnwrap(fileTable(in: host))
        XCTAssertNotEqual(model.connectionID, connection)
        XCTAssertTrue(reconnectedTable.selectedRowIndexes.isEmpty, "重连后不能保留旧连接中的选中项")
    }

    @MainActor
    private func fileTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = fileTable(in: child) { return table }
        }
        return nil
    }

    @MainActor
    func testHistoryTracksFollowAndManualNavigationWithoutRefreshDuplicates() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a").path, b = root.appendingPathComponent("b").path
        XCTAssertFalse(model.canGoBack)
        model.follow(b)
        try await eventually { model.locationValidated && model.path == b }
        XCTAssertTrue(model.canGoBack)
        model.refresh()
        try await eventually { model.canTransfer }
        model.goBack()
        try await eventually { model.locationValidated && model.path == a }
        XCTAssertFalse(model.following)
        XCTAssertFalse(model.canGoBack, "刷新不能多出重复的历史项")
        XCTAssertTrue(model.canGoForward)
        model.goForward()
        try await eventually { model.locationValidated && model.path == b }
        model.goBack()
        try await eventually { model.locationValidated && model.path == a }
        let d = root.appendingPathComponent("d").path
        model.browse(d)
        try await eventually { model.locationValidated && model.path == d }
        XCTAssertFalse(model.canGoForward, "从历史节点打开新路径应丢弃旧前进分支")
    }

    @MainActor
    func testFailedHistoryNavigationDoesNotCommitAndReconnectClearsHistory() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a"), moved = root.appendingPathComponent("moved")
        let b = root.appendingPathComponent("b").path
        model.browse(b)
        try await eventually { model.locationValidated && model.path == b }
        try FileManager.default.moveItem(at: a, to: moved)
        model.goBack()
        try await eventually { !model.isLoading && model.error != nil }
        XCTAssertEqual(model.path, b)
        XCTAssertTrue(model.canGoBack)
        XCTAssertFalse(model.canGoForward)
        try FileManager.default.moveItem(at: moved, to: a)
        model.goBack()
        try await eventually { model.locationValidated && model.path == a.path }
        XCTAssertTrue(model.canGoForward)
        model.disconnect()
        XCTAssertFalse(model.canGoBack); XCTAssertFalse(model.canGoForward)
        model.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("c").path)
        try await eventually { model.canTransfer }
        XCTAssertFalse(model.canGoBack); XCTAssertFalse(model.canGoForward)
    }

    @MainActor
    func testSupersededRequestDoesNotPolluteHistory() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        model.browse(root.appendingPathComponent("b").path)
        model.browse(root.appendingPathComponent("c").path)
        try await eventually { model.locationValidated && model.path == root.appendingPathComponent("c").path }
        model.goBack()
        try await eventually { model.locationValidated && model.path == root.appendingPathComponent("a").path }
        XCTAssertFalse(model.canGoBack)
    }

    @MainActor
    func testRelativeBrowsePreservesSpacesAndLetsServerResolveParentComponents() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("a")
        let logs = original.appendingPathComponent(" logs ")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
        model.browse(" logs ")
        try await eventually { !model.isLoading }
        XCTAssertTrue(model.locationValidated)
        XCTAssertEqual(model.path, logs.path)

        model.browse("..")
        try await eventually { !model.isLoading }
        XCTAssertEqual(model.path, original.path)

        let target = root.appendingPathComponent("b/nested")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: original.appendingPathComponent("linked logs"), withDestinationURL: target)
        model.browse("linked logs/..")
        try await eventually { !model.isLoading }
        XCTAssertTrue(model.locationValidated)
        XCTAssertEqual(model.path, root.appendingPathComponent("b").path, "应先解析远端链接，再解析上级目录")
    }

    @MainActor
    func testRelativeBrowseRequiresVerifiedCurrentDirectory() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        model.browse(root.appendingPathComponent("missing").path)
        try await eventually { !model.isLoading && model.error != nil }
        XCTAssertFalse(model.locationValidated)

        model.browse(".")
        try await eventually { !model.isLoading }
        XCTAssertFalse(model.locationValidated)
        XCTAssertTrue(model.error?.contains("相对路径") == true)

        let absolute = root.appendingPathComponent("b").path
        model.browse(absolute)
        try await eventually { model.locationValidated && model.path == absolute }
    }

    @MainActor
    func testRepeatedRelativeBrowseDuringLoadingLeavesNoError() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("a/logs")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)

        XCTAssertTrue(model.browse("logs"))
        XCTAssertTrue(model.isLoading)
        XCTAssertFalse(model.browse("logs"))
        XCTAssertNil(model.error)

        try await eventually { model.locationValidated && !model.isLoading }
        XCTAssertEqual(model.path, target.path)
        XCTAssertNil(model.error, "目录加载成功后不应显示相对路径校验错误")
    }

    @MainActor
    func testRepeatedLogicalDirectoryReportsKeepSelectionValid() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("b"), alias = root.appendingPathComponent("alias")
        try Data("fixture".utf8).write(to: target.appendingPathComponent("file.txt"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        model.follow(alias.path)
        try await eventually { model.canTransfer && model.path == target.path }
        let revision = model.locationRevision, connection = model.connectionID
        let files = model.files
        for _ in 0..<3 { model.follow(alias.path) }
        XCTAssertFalse(model.isLoading, "相同逻辑目录不能重复清空已验证的列表")
        XCTAssertEqual(model.files, files)
        XCTAssertEqual(model.locationRevision, revision)
        let source = root.appendingPathComponent("confirmed-upload.txt")
        try Data("fixture".utf8).write(to: source)
        model.upload([source], expectedPath: target.path, connectionID: connection, revision: revision)
        XCTAssertEqual(model.transferItems.count, 1, "重复目录报告不应使已捕获的上传确认失效")
        if let item = model.transferItems.first {
            try await eventually { item.state.isFinished }
            XCTAssertEqual(item.state, .completed)
        }

        model.refresh()
        XCTAssertNotEqual(model.locationRevision, revision, "显式刷新仍须使旧确认失效")
        try await eventually { model.canTransfer }
        model.browse(root.appendingPathComponent("c").path)
        try await eventually { model.canTransfer && model.path.hasSuffix("/c") }
        model.setFollowing(true)
        try await eventually { model.canTransfer && model.path == target.path }
        let resumedRevision = model.locationRevision
        model.follow(alias.path)
        XCTAssertEqual(model.locationRevision, resumedRevision)
    }

    @MainActor
    func testFailedLogicalDirectoryCanBeRetriedAndReconnectRevalidatesIt() async throws {
        let (session, model, root) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("b"), alias = root.appendingPathComponent("later-alias")
        model.follow(alias.path)
        try await eventually { !model.isLoading && model.error != nil }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        model.follow(alias.path)
        try await eventually { model.canTransfer && model.path == target.path }
        model.disconnect()
        model.connect(profile: session.profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: alias.path)
        try await eventually { model.canTransfer && model.path == target.path }
        let revision = model.locationRevision
        model.follow(alias.path)
        XCTAssertEqual(model.locationRevision, revision, "初始目录也应保留已验证的逻辑路径")
    }

    @MainActor
    private func eventually(_ predicate: () -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ProfileError("等待导航结果超时")
    }
}
