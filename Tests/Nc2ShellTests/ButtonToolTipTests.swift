import AppKit
import SwiftUI
import XCTest
@testable import Nc2Shell

final class ButtonToolTipTests: XCTestCase {
    @MainActor
    func testToolTipCoversIconButtonAndUpdatesWhenDisabled() async throws {
        func button(disabled: Bool, style: WorkspaceIconButton) -> some View {
            Button {} label: { Image(systemName: "tray.and.arrow.up") }
                .buttonStyle(style)
                .disabled(disabled)
                .buttonToolTip(disabled ? "上传 · 请先连接服务器" : "上传到当前目录")
                .padding(20)
        }
        func tip(in view: NSView, matching text: String) -> NSView? {
            if view.toolTip == text { return view }
            return view.subviews.lazy.compactMap { tip(in: $0, matching: text) }.first
        }
        _ = NSApplication.shared
        let host = NSHostingView(rootView: button(disabled: false, style: WorkspaceIconButton()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 72, height: 72),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        let cases: [(Bool, WorkspaceIconButton, CGFloat)] = [
            (false, WorkspaceIconButton(), 32),
            (true, WorkspaceIconButton(), 32),
            (false, WorkspaceIconButton(width: 92), 92)
        ]
        for (disabled, style, width) in cases {
            window.setContentSize(NSSize(width: width + 40, height: 72))
            host.rootView = button(disabled: disabled, style: style)
            host.layoutSubtreeIfNeeded()
            let message = disabled ? "上传 · 请先连接服务器" : "上传到当前目录"
            let region = try XCTUnwrap(tip(in: host, matching: message))
            XCTAssertEqual(region.convert(region.bounds, to: host), NSRect(x: 20, y: 20, width: width, height: 32))
            XCTAssertNil(region.hitTest(NSPoint(x: width / 2, y: 16)))
        }
    }
}
