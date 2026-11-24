import AppKit
import SwiftUI
import XCTest
@testable import Nc2Shell

final class ButtonToolTipTests: XCTestCase {
    @MainActor
    func testToolTipCoversIconButtonAndUpdatesWhenDisabled() async throws {
        func button(disabled: Bool) -> some View {
            Button {} label: { Image(systemName: "tray.and.arrow.up") }
                .buttonStyle(WorkspaceIconButton())
                .disabled(disabled)
                .buttonToolTip(disabled ? "上传 · 请先连接服务器" : "上传到当前目录")
                .padding(20)
        }
        func tip(in view: NSView, matching text: String) -> NSView? {
            if view.toolTip == text { return view }
            return view.subviews.lazy.compactMap { tip(in: $0, matching: text) }.first
        }
        _ = NSApplication.shared
        let host = NSHostingView(rootView: button(disabled: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 72, height: 72),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for disabled in [false, true] {
            host.rootView = button(disabled: disabled)
            host.layoutSubtreeIfNeeded()
            let message = disabled ? "上传 · 请先连接服务器" : "上传到当前目录"
            let region = try XCTUnwrap(tip(in: host, matching: message))
            XCTAssertEqual(region.convert(region.bounds, to: host), NSRect(x: 20, y: 20, width: 32, height: 32))
            XCTAssertNil(region.hitTest(NSPoint(x: 16, y: 16)))
        }
    }
}
