import AppKit
import SwiftUI
import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class TerminalPanePresentationTests: XCTestCase {
    @MainActor
    func testSplitTitleShowsVerifiedDirectoryForThePaneAndClearsItWhenFollowingIsSuspended() throws {
        let model = try makeModel()
        let first = try XCTUnwrap(model.connect(.init(name: "目录测试", host: "example.test")))
        let second = try XCTUnwrap(model.split())
        let firstTitle = SplitPaneTitle(destination: first.profile.destination, files: first.files, selected: false, activate: {})
        let secondTitle = SplitPaneTitle(destination: second.profile.destination, files: second.files, selected: true, activate: {})

        first.terminal.feed(text: "\u{1b}]7;file://unverified.test/remote/unverified\u{7}")
        second.terminal.feed(text: "\u{1b}]7;file://\(second.follower.directoryToken)/remote/Release%20Notes\u{7}")
        XCTAssertNil(firstTitle.reportedDirectory)
        XCTAssertEqual(secondTitle.reportedDirectory?.name, "Release Notes")
        XCTAssertEqual(secondTitle.reportedDirectory?.path, "/remote/Release Notes")

        first.terminal.feed(text: "\u{1b}]7;file://\(first.follower.directoryToken)/var/logs\u{7}")
        XCTAssertEqual(firstTitle.reportedDirectory?.name, "logs")
        XCTAssertEqual(secondTitle.reportedDirectory?.name, "Release Notes")

        second.files.suspendFollowing(reason: "测试环境暂无法确认")
        XCTAssertEqual(firstTitle.reportedDirectory?.name, "logs")
        XCTAssertNil(secondTitle.reportedDirectory)
        first.terminal.feed(text: "\u{1b}]7;file://\(first.follower.directoryToken)/\u{7}")
        XCTAssertEqual(firstTitle.reportedDirectory?.name, "/")
    }

    @MainActor
    func testUnfocusedPaneDimsWithoutLosingTerminalIdentityOrFocus() async throws {
        let model = try makeModel()
        let first = try XCTUnwrap(model.connect(.init(name: "焦点测试", host: "example.test")))
        let second = try XCTUnwrap(model.split())
        let firstTerminal = first.terminal, secondTerminal = second.terminal
        let window = makeWindow(for: model)
        defer { window.close() }
        try await layoutWindow()
        let firstContainer = try XCTUnwrap(firstTerminal.superview as? TerminalFocusContainer)
        let secondContainer = try XCTUnwrap(secondTerminal.superview as? TerminalFocusContainer)
        XCTAssertLessThan(firstContainer.alphaValue, secondContainer.alphaValue)
        XCTAssertTrue(window.firstResponder === secondTerminal)

        // 在原生终端上取得焦点，不能被视觉淡化层吞掉。
        let point = firstContainer.convert(NSPoint(x: 20, y: 20), to: firstContainer.superview)
        let hit = try XCTUnwrap(firstContainer.hitTest(point))
        XCTAssertTrue(hit === firstTerminal || hit.isDescendant(of: firstTerminal))
        XCTAssertTrue(window.makeFirstResponder(firstTerminal))
        firstContainer.observeFocus()
        try await layoutWindow()
        XCTAssertEqual(model.selectedWorkspace?.focusedSessionID, first.id)
        XCTAssertGreaterThan(firstContainer.alphaValue, secondContainer.alphaValue)

        _ = model.split(.columns)
        try await layoutWindow()
        XCTAssertTrue(first.terminal === firstTerminal && second.terminal === secondTerminal)
        XCTAssertTrue(window.firstResponder === firstTerminal)
    }

    @MainActor
    func testFailureEditOpensLatestSavedProfileAndPreventsEditingAfterDeletion() async throws {
        let model = try makeModel()
        let profile = ConnectionProfile(name: "旧配置", host: "example.test")
        await model.save(profile)
        let session = try XCTUnwrap(model.connect(profile))
        XCTAssertEqual(session.state, .failed)
        var revised = profile
        revised.name = "最新配置"
        revised.host = "updated.test"
        await model.save(revised)
        let actions = TerminalFailureButtons(model: model, session: session)
        XCTAssertEqual(actions.editableProfile, revised)
        actions.editConnection()
        XCTAssertEqual(model.editor, revised)

        model.editor = nil
        await model.deleteConfirmed(revised)
        actions.editConnection()
        XCTAssertNil(model.editor, "旧按钮操作必须重新核查配置是否存在")
        XCTAssertNil(actions.editableProfile)
    }

    @MainActor
    func testFailureManualAuthenticationStartsSSHWithoutPasswordPrefill() async throws {
        let model = try makeModel { profile, _ in
            // -G 只打印实际 SSH 选项；不读取用户 SSH 配置，也不对外建连。
            return ["-G", "-F", "/dev/null", "-o", "NumberOfPasswordPrompts=7", "--", profile.destination]
        }
        let profile = ConnectionProfile(name: "认证测试", host: "example.test", username: "test-user")
        await model.save(profile, password: UUID().uuidString)
        let session = try XCTUnwrap(model.connect(profile))
        XCTAssertEqual(session.state, .failed)
        XCTAssertTrue(session.statusText.contains("密码助手签名"))
        XCTAssertNotNil(session.temporaryPassword)
        let other = try XCTUnwrap(model.split())
        XCTAssertTrue(model.selectedSession === other)
        defer { session.disconnect() }

        TerminalFailureButtons(model: model, session: session).authenticateManually()
        XCTAssertTrue(model.selectedSession === session)
        for _ in 0..<100 {
            if !session.isRunning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.state, .disconnected, session.statusText)
        let output = String(decoding: session.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
        XCTAssertTrue(output.split(whereSeparator: \.isNewline).contains("numberofpasswordprompts 7"))
    }

    @MainActor
    private func makeModel(argumentBuilder: @escaping (ConnectionProfile, String) throws -> [String] = { _, _ in
        throw ProfileError("隔离测试不启动网络")
    }) throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2-pane-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                        settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                        sessionFactory: { profile, environment in
            TerminalSession(profile: profile, askpassExecutable: root.appendingPathComponent("missing-test-askpass"),
                            environment: environment, argumentBuilder: argumentBuilder)
        })
    }

    @MainActor
    private func makeWindow(for model: AppModel) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TerminalPaneHarness(model: model))
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func layoutWindow() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

}

private struct TerminalPaneHarness: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let workspace = model.selectedWorkspace {
            TerminalWorkspaceView(model: model, workspace: workspace, showFiles: .constant(false), showTransfers: {})
        }
    }
}
