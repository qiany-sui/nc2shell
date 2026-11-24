import AppKit
import SwiftUI
import XCTest
@testable import Nc2Shell

@MainActor
final class ShortcutRecorderTests: XCTestCase {
    private final class Draft { var value = TerminalPreferences() }

    func testRecordingCapturesCombinationRejectsConflictAndEscapeKeepsDraft() async throws {
        _ = NSApplication.shared
        let draft = Draft()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: TerminalSettingsView(draft: Binding(get: { draft.value }, set: { draft.value = $0 }), showsShortcuts: true))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(nanoseconds: 150_000_000)
        let button = try XCTUnwrap(descendants(host).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "shortcut.find" },
                                  "快捷键应提供实际按键录入控件")
        button.performClick(nil)
        NSApp.sendEvent(try key("K", modifiers: [.command, .shift], code: 40, window: window))
        XCTAssertEqual(draft.value.shortcuts[.find], AppShortcut(key: "k", shift: true))
        XCTAssertEqual(draft.value.shortcuts[.splitColumns], AppShortcut(key: "d"))

        button.performClick(nil)
        NSApp.sendEvent(try key("d", modifiers: .command, code: 2, window: window))
        XCTAssertEqual(draft.value.shortcuts[.find], AppShortcut(key: "k", shift: true), "冲突组合不能覆盖草稿")
        XCTAssertTrue((button.accessibilityValue() as? String)?.contains("相同快捷键") == true)
        NSApp.sendEvent(try key("q", modifiers: .command, code: 12, window: window))
        XCTAssertEqual(draft.value.shortcuts[.find], AppShortcut(key: "k", shift: true), "系统保留键不能成为应用快捷键")
        NSApp.sendEvent(try key("\u{1b}", modifiers: [], code: 53, window: window))
        XCTAssertEqual(draft.value.shortcuts[.find], AppShortcut(key: "k", shift: true), "Esc取消录制，保留上一个组合")
        XCTAssertFalse(button.title.contains("请按"))
        XCTAssertEqual(button.accessibilityValue() as? String, "⇧⌘K")
    }

    func testWindowLosingKeyStatusCancelsRecordingWhileKeepingFirstResponder() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let button = ShortcutRecorder.RecorderButton()
        var draft = AppShortcut(key: "f")
        button.shortcut = draft
        button.onRecord = { draft = $0 }
        window.contentView = button
        window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.close() }
        button.performClick(nil)
        XCTAssertTrue(window.firstResponder === button)
        XCTAssertTrue(button.title.contains("请按"))

        // 只模拟失去窗口焦点，保留第一响应者，避免其他清理路径掩盖问题。
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertTrue(window.firstResponder === button)
        XCTAssertEqual(button.title, "⌘F")
        let combination = try key("k", modifiers: .command, code: 40, window: window)
        NSApp.sendEvent(combination)
        XCTAssertEqual(draft, AppShortcut(key: "f"))

        button.performClick(nil)
        NSApp.sendEvent(combination)
        XCTAssertEqual(draft, AppShortcut(key: "k"))
    }

    func testRecordingRejectsUnshiftedFrenchAmpersand() throws {
        let event = try key("&", modifiers: .command, code: 18)
        XCTAssertThrowsError(try AppShortcut.recorded(from: event)) { error in
            XCTAssertTrue(error.localizedDescription.contains("换"))
        }
    }

    func testRecordingRejectsShiftedDigitWhenBaseKeyDiffers() throws {
        // 模拟 Shift 才产生数字的布局。借用第二个顶排键得到不同基键，避免切换系统输入源。
        let event = try key("1", modifiers: [.command, .shift], code: 19)
        let baseKey = try XCTUnwrap(event.characters(byApplyingModifiers: []))
        XCTAssertNotEqual(baseKey, "1")
        XCTAssertThrowsError(try AppShortcut.recorded(from: event)) { error in
            XCTAssertTrue(error.localizedDescription.contains("换"))
        }
    }

    func testRecordingRejectsNumericKeypadPlus() throws {
        let event = try key("+", modifiers: [.command, .numericPad], code: 69)
        XCTAssertThrowsError(try AppShortcut.recorded(from: event)) { error in
            XCTAssertTrue(error.localizedDescription.contains("换"))
        }
        let shiftedEvent = try key("+", modifiers: [.command, .shift, .numericPad], code: 69)
        XCTAssertThrowsError(try AppShortcut.recorded(from: shiftedEvent))
    }

    func testRecordingRejectsNumericKeypadEnterAsReturn() throws {
        let event = try key("\u{3}", modifiers: [.command, .numericPad], code: 76)
        XCTAssertThrowsError(try AppShortcut.recorded(from: event))
    }

    func testRecordingKeepsTopRowNumberReturnAndShiftedPunctuation() throws {
        let number = try key("7", modifiers: .command, code: 26)
        let enter = try key("\r", modifiers: .command, code: 36)
        let punctuation = try key("+", modifiers: [.command, .shift], code: 24)
        XCTAssertEqual(try AppShortcut.recorded(from: number), AppShortcut(key: "7"))
        XCTAssertEqual(try AppShortcut.recorded(from: enter), AppShortcut(key: "return"))
        XCTAssertEqual(try AppShortcut.recorded(from: punctuation), AppShortcut(key: "=", shift: true))
    }

    private func key(_ text: String, modifiers: NSEvent.ModifierFlags, code: UInt16, window: NSWindow? = nil) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window?.windowNumber ?? 0, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}
