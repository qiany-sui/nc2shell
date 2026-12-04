import AppKit
import SwiftUI
import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class RemoteFileTableTests: XCTestCase {
    @MainActor
    func testNativeTableSwitchesUnchangedRowsBetweenSizeAndModificationTime() throws {
        let model = RemoteFilesModel()
        let calendar = Calendar(identifier: .gregorian)
        let modified = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 14, minute: 56)))
        let archive = RemoteFile(name: "release-app.tgz", size: 2_000, mode: 0o100600, modifiedTime: UInt32(modified.timeIntervalSince1970))
        let unknown = RemoteFile(name: "unknown", size: 0, mode: 0o100600, hasSize: false)
        let folder = RemoteFile(name: "release-notes", size: 0, mode: 0o040755, modifiedTime: UInt32(modified.timeIntervalSince1970))
        let files = [archive, unknown, folder]
        var selected: Set<String> = [archive.name]
        let selection = Binding(get: { selected }, set: { selected = $0 })

        try withTable(makeTable(model, files: files, selection: selection)) { host, table in
            XCTAssertEqual(try value(in: table, row: 0), ByteCountFormatter.string(fromByteCount: 2_000, countStyle: .file))
            XCTAssertEqual(try value(in: table, row: 1), "未知")
            XCTAssertEqual(try value(in: table, row: 2), "—")
            XCTAssertEqual(table.tableColumns[1].width, 88)
            XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 0))

            model.browser.sortField = .modified
            host.rootView = makeTable(model, files: files, selection: selection)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(try value(in: table, row: 0), "12-03 14:56")
            XCTAssertEqual(try value(in: table, row: 1), "—")
            XCTAssertEqual(try value(in: table, row: 2), "12-03 14:56")
            XCTAssertEqual(table.tableColumns[1].width, 116)
            XCTAssertLessThanOrEqual(table.rect(ofColumn: 1).maxX, try XCTUnwrap(table.enclosingScrollView).documentVisibleRect.maxX)
            XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 0))
            XCTAssertEqual(selected, [archive.name])

            model.browser.sortField = .name
            host.rootView = makeTable(model, files: files, selection: selection)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(try value(in: table, row: 0), ByteCountFormatter.string(fromByteCount: 2_000, countStyle: .file))
            XCTAssertEqual(table.tableColumns[1].width, 88)
            XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 0))

            host.rootView = makeTable(model, files: [unknown, archive, folder], selection: selection)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 1))
            XCTAssertEqual(selected, [archive.name])
        }
    }

    @MainActor
    func testBlankMenuOffersCommandsWithoutReplacingSelection() throws {
        let model = RemoteFilesModel()
        let file = RemoteFile(name: "release-app.tgz", size: 2_000, mode: 0o100600)
        try withTable(makeTable(model, files: [file], selection: .constant([file.name]))) { _, table in
            XCTAssertEqual(table.clickedRow, -1)
            let menu = try XCTUnwrap(table.menu)
            menu.delegate?.menuNeedsUpdate?(menu)
            XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title),
                           ["新建文件夹…", "上传文件…", "刷新", "显示隐藏文件", "复制当前目录路径"])
            XCTAssertEqual(menu.items.filter(\.isEnabled).map(\.title), ["显示隐藏文件"])
            let hidden = try XCTUnwrap(menu.item(withTitle: "显示隐藏文件"))
            XCTAssertEqual(hidden.state, .off)
            try invoke(hidden)
            XCTAssertTrue(model.browser.showHidden)
            menu.delegate?.menuNeedsUpdate?(menu)
            XCTAssertEqual(menu.item(withTitle: "显示隐藏文件")?.state, .on)
            XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 0))
        }
    }

    @MainActor
    func testBlankMenuDispatchesDirectoryActionsAndRechecksAfterRefresh() async throws {
        guard let path = ProcessInfo.processInfo.environment["NC2SHELL_TEST_FIXTURE"] else { throw XCTSkip("需要隔离 SSH 服务") }
        let fixture = try JSONDecoder().decode(SSHIntegrationTests.Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let profile = ConnectionProfile(name: "文件菜单测试", host: "127.0.0.1", port: fixture.port, username: "key-test", identityFile: fixture.key)
        let session = TerminalSession(profile: profile, directoryBookmarks: makeTestDirectoryBookmarks()) { profile, control in
            ["-F", "/dev/null", "-o", "UserKnownHostsFile=\(fixture.knownHosts)", "-o", "GlobalKnownHostsFile=/dev/null",
             "-o", "StrictHostKeyChecking=yes", "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes"] + (try SSHCommand.arguments(profile: profile, controlPath: control))
        }
        defer { session.disconnect() }
        session.start()
        let model = session.files
        for _ in 0..<150 {
            if model.canManageFiles { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(model.canManageFiles)
        var actions: [String] = []
        let view = makeTable(model, files: model.files, selection: .constant([]),
                             createDirectory: { actions.append("create") }, upload: { actions.append("upload") },
                             copyCurrentPath: { actions.append(model.path) })

        try withTable(view) { _, table in
            let menu = try XCTUnwrap(table.menu)
            menu.delegate?.menuNeedsUpdate?(menu)
            let commands = try ["新建文件夹…", "上传文件…", "复制当前目录路径"].map { try XCTUnwrap(menu.item(withTitle: $0)) }
            for item in commands {
                XCTAssertTrue(item.isEnabled)
                try invoke(item)
            }
            let expected = ["create", "upload", model.path]
            XCTAssertEqual(actions, expected)

            let refresh = try XCTUnwrap(menu.item(withTitle: "刷新"))
            XCTAssertTrue(refresh.isEnabled)
            let revision = model.locationRevision
            try invoke(refresh)
            let refreshedRevision = model.locationRevision
            XCTAssertNotEqual(refreshedRevision, revision)
            XCTAssertTrue(model.isLoading)
            // 菜单仍持有之前启用的项，动作本身也要检查目录是否可用。
            for item in commands { try invoke(item) }
            XCTAssertEqual(actions, expected)
            try invoke(refresh)
            XCTAssertEqual(model.locationRevision, refreshedRevision)
            menu.delegate?.menuNeedsUpdate?(menu)
            XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "刷新")).isEnabled)
        }
    }

    @MainActor
    private func makeTable(_ model: RemoteFilesModel, files: [RemoteFile], selection: Binding<Set<String>>,
                           createDirectory: @escaping () -> Void = {}, upload: @escaping () -> Void = {},
                           copyCurrentPath: @escaping () -> Void = {}) -> RemoteFileTable {
        RemoteFileTable(model: model, displayedFiles: files, showModifiedTime: model.browser.sortField == .modified,
                        selection: selection, isDropTargeted: .constant(false),
                        download: { _ in }, createDirectory: createDirectory, rename: { _ in }, delete: { _ in },
                        properties: { _ in }, copyPaths: { _ in }, relocate: { _, _ in }, upload: upload, copyCurrentPath: copyCurrentPath)
    }

    @MainActor
    private func withTable(_ view: RemoteFileTable, test: (NSHostingView<RemoteFileTable>, NSTableView) throws -> Void) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try test(host, XCTUnwrap(nativeTable(in: host)))
    }

    @MainActor
    private func nativeTable(in view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap { self.nativeTable(in: $0) }.first
    }

    @MainActor
    private func value(in table: NSTableView, row: Int) throws -> String {
        let cell = try XCTUnwrap(table.view(atColumn: 1, row: row, makeIfNecessary: true) as? NSTableCellView)
        return try XCTUnwrap(cell.textField).stringValue
    }

    @MainActor
    private func invoke(_ item: NSMenuItem) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
}
