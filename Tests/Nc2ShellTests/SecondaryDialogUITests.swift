import AppKit
import SwiftUI
import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class SecondaryDialogUITests: XCTestCase {
    @MainActor
    func testNewFolderShowsInlineErrorOnlyAfterEditing() {
        let location = RemoteFileDialogLocation(RemoteFilesModel())
        let edit = RemoteNameEdit(file: nil, location: location, server: "demo@example.test")

        XCTAssertNil(edit.inlineValidationError(for: "", hasEdited: false))
        XCTAssertNotNil(edit.validationError(for: ""))
        XCTAssertNotNil(edit.inlineValidationError(for: "/", hasEdited: false))
        for invalid in ["", "/", ".", "..", "空\0字符"] {
            XCTAssertNotNil(edit.inlineValidationError(for: invalid, hasEdited: true))
        }
        XCTAssertNil(edit.inlineValidationError(for: "新文件夹", hasEdited: true))

        let file = RemoteFile(name: "旧名.txt", size: 3, mode: 0o100644)
        let rename = RemoteNameEdit(file: file, location: location, server: "demo@example.test")
        XCTAssertNotNil(rename.inlineValidationError(for: "", hasEdited: false))
    }

    @MainActor
    func testSearchFocusesPrefilledQueryAndSubmitsUsingEnter() async throws {
        _ = NSApplication.shared
        let files = RemoteFilesModel()
        var attempts = 0
        files.search.connect(connectionID: files.connectionID) {
            attempts += 1
            throw ProfileError("隔离测试不启动网络")
        }
        files.search.prepare(directory: "/isolated/fixture", includeHidden: false, initialQuery: "Release notes")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: RemoteSearchView(model: files.search, files: files))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try await eventually { self.textField(in: host)?.currentEditor() != nil }
        let field = try XCTUnwrap(textField(in: host))
        XCTAssertTrue(window.firstResponder === field.currentEditor())
        XCTAssertEqual(field.stringValue, "Release notes")
        XCTAssertEqual(attempts, 0)

        try sendReturn(to: window)
        try await eventually { attempts == 1 && !files.search.isRunning }
        XCTAssertEqual(files.search.query, "Release notes")
    }

    @MainActor
    private func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.placeholderString == "文件名包含…" { return field }
        for child in view.subviews {
            if let field = textField(in: child) { return field }
        }
        return nil
    }

    @MainActor
    private func sendReturn(to window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                   charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(event)
    }

    @MainActor
    private func eventually(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("等待弹窗状态变化超时", file: file, line: line)
        throw ProfileError("等待弹窗状态变化超时")
    }
}
