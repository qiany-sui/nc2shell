import AppKit
import SwiftUI
import XCTest
@testable import Nc2Shell

@MainActor
final class WindowChromeTests: XCTestCase {
    func testTitlebarDoubleClickFillsVisibleScreenAndRestoresWindow() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let original = NSRect(x: screen.visibleFrame.minX + 50, y: screen.visibleFrame.minY + 50, width: 1000, height: 640)
        let window = NSWindow(contentRect: original, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceTitlebarArea().background(WorkspaceWindowChrome()))
        window.contentView = host
        window.setFrame(original, display: false)
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil; window.close() }
        let chrome = try XCTUnwrap(descendants(host).first { String(describing: type(of: $0)).contains("DragView") })
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
            location: NSPoint(x: 160, y: window.frame.height - 27), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 2, pressure: 1))
        chrome.mouseDown(with: event)
        XCTAssertEqual(window.frame, screen.visibleFrame, "双击应铺满当前屏幕可用区域")
        XCTAssertFalse(window.styleMask.contains(.fullScreen), "最大化不应进入独立全屏空间")
        chrome.mouseDown(with: event)
        XCTAssertEqual(window.frame, original, "再次双击应恢复原位置和大小")
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}
