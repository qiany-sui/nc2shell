import XCTest
import Nc2ShellCore
@testable import Nc2Shell

@MainActor
final class WorkspaceSettingsTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2-settings-sheet-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testDraftEditsAndPageResetDoNotSaveOrChangeOtherPages() throws {
        let root = try directory()
        let terminalStore = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json"))
        let transferStore = TransferPreferencesStore(fileURL: root.appendingPathComponent("transfer.json"))
        var original = TerminalPreferences()
        original.fontSize = 20
        original.shortcuts[.find] = AppShortcut(key: "k")
        try terminalStore.save(original)
        let transfer = TransferPreferences(maxConcurrentTransfers: 4, uploadLimitKiB: 128)
        try transferStore.save(transfer)
        var draft = WorkspaceSettingsDraft(terminal: original, transfer: transfer)
        draft.terminal.fontSize = 24
        draft.terminal.shortcuts[.find] = AppShortcut(key: "j")
        draft.transfer.uploadLimit = "512"
        draft.reset(.terminal)
        XCTAssertEqual(draft.terminal.fontSize, 16)
        XCTAssertEqual(draft.terminal.shortcuts[.find], AppShortcut(key: "j"))
        XCTAssertEqual(draft.transfer.uploadLimit, "512")
        draft.reset(.shortcuts)
        XCTAssertEqual(draft.terminal.shortcuts, TerminalPreferences().shortcuts)
        XCTAssertEqual(draft.transfer.uploadLimit, "512")
        draft.reset(.transfers)
        XCTAssertEqual(try draft.transfer.validated(), TransferPreferences())
        XCTAssertEqual(try terminalStore.load(), original)
        XCTAssertEqual(try transferStore.load(), transfer)
        let reopened = WorkspaceSettingsDraft(terminal: try terminalStore.load(), transfer: try transferStore.load())
        XCTAssertEqual(reopened.terminal, original)
        XCTAssertEqual(try reopened.transfer.validated(), transfer)
    }

    func testInvalidTransferTextAndRangeAreRejected() throws {
        var draft = WorkspaceSettingsDraft(terminal: TerminalPreferences(), transfer: TransferPreferences())
        for value in ["", "abc", "1.5", "-1", "1048577"] {
            draft.transfer.uploadLimit = value
            XCTAssertThrowsError(try draft.transfer.validated(), value)
        }
        draft.transfer.uploadLimit = " 128 "
        draft.transfer.downloadLimit = "1048576"
        XCTAssertEqual(try draft.transfer.validated().uploadLimitKiB, 128)
        XCTAssertEqual(try draft.transfer.validated().downloadLimitKiB, 1_048_576)
    }

    func testTerminalAppearanceValidationCanBeDistinguishedFromShortcutValidation() {
        var terminal = TerminalPreferences()
        terminal.fontSize = 29
        XCTAssertThrowsError(try terminal.validated()) { error in
            XCTAssertTrue(error is TerminalPreferences.DisplayValidationError)
            XCTAssertEqual(error.localizedDescription, "默认字号需要在 10–28 之间。")
        }

        terminal = TerminalPreferences()
        terminal.scrollbackLines = 12_000
        XCTAssertThrowsError(try terminal.validated()) { error in
            XCTAssertTrue(error is TerminalPreferences.DisplayValidationError)
            XCTAssertEqual(error.localizedDescription, "回滚历史行数请选择 5,000、10,000 或 50,000 行。")
        }

        terminal = TerminalPreferences()
        terminal.shortcuts[.find] = terminal.shortcuts[.splitColumns]
        XCTAssertThrowsError(try terminal.validated()) { error in
            XCTAssertTrue(error is ProfileError, "保留快捷键校验的错误类型")
        }
    }

    func testUnifiedSaveValidatesAllPagesBeforeWritingAndAppliesBoth() async throws {
        let root = try directory()
        let terminalStore = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json"))
        let transferStore = TransferPreferencesStore(fileURL: root.appendingPathComponent("transfer.json"))
        let original = TerminalPreferences(), originalTransfer = TransferPreferences()
        try terminalStore.save(original)
        try transferStore.save(originalTransfer)
        let controller = TransferSettingsController(store: transferStore)
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")), settingsStore: terminalStore, transferSettings: controller)
        let limiter = controller.limiter
        let oldTerminalBytes = try Data(contentsOf: terminalStore.fileURL), oldTransferBytes = try Data(contentsOf: transferStore.fileURL)
        var changed = original
        changed.theme = .light
        changed.fontSize = 22
        changed.scrollbackLines = 50_000
        changed.optionAsMetaKey = false
        changed.shortcuts[.find] = changed.shortcuts[.splitColumns]
        await assertConfigurationRejected { try await model.saveSettings(terminal: changed, transfer: .init(uploadLimitKiB: 512)) }
        changed.shortcuts[.find] = AppShortcut(key: "k")
        await assertConfigurationRejected { try await model.saveSettings(terminal: changed, transfer: .init(downloadLimitKiB: -1)) }
        XCTAssertEqual(try Data(contentsOf: terminalStore.fileURL), oldTerminalBytes)
        XCTAssertEqual(try Data(contentsOf: transferStore.fileURL), oldTransferBytes)
        XCTAssertEqual(model.preferences, original)
        XCTAssertEqual(controller.preferences, originalTransfer)
        let transfer = TransferPreferences(maxConcurrentTransfers: 3, uploadLimitKiB: 512, attributes: .init(preservePermissions: true))
        try await model.saveSettings(terminal: changed, transfer: transfer)
        XCTAssertEqual(try terminalStore.load(), changed)
        XCTAssertEqual(try transferStore.load(), transfer)
        XCTAssertEqual(model.preferences, changed)
        XCTAssertEqual(controller.preferences, transfer)
        XCTAssertTrue(controller.limiter === limiter)
    }

    func testExternalSettingsChangeDoesNotOverwriteEitherFileOrApplyDraft() async throws {
        for changeTerminal in [false, true] {
            let root = try directory()
            let terminal = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json"))
            let transfer = TransferPreferencesStore(fileURL: root.appendingPathComponent("transfer.json"))
            try terminal.save(TerminalPreferences())
            try transfer.save(TransferPreferences())
            let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                                    settingsStore: terminal, transferSettings: .init(store: transfer))
            var edited = model.preferences
            edited.fontSize = 21
            if changeTerminal { try terminal.save(edited) }
            else { try transfer.save(.init(uploadLimitKiB: 512)) }
            let first = try Data(contentsOf: terminal.fileURL), second = try Data(contentsOf: transfer.fileURL)
            edited.fontSize = 25
            await assertConfigurationRejected { try await model.saveSettings(terminal: edited, transfer: .init(uploadLimitKiB: 100)) }
            XCTAssertEqual(try Data(contentsOf: terminal.fileURL), first)
            XCTAssertEqual(try Data(contentsOf: transfer.fileURL), second)
            XCTAssertEqual(model.preferences, TerminalPreferences())
            XCTAssertEqual(model.transferSettings.preferences, TransferPreferences())
        }
    }

    func testCorruptTransferFilePreventsTerminalSave() async throws {
        let root = try directory()
        let terminalStore = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json"))
        let transferStore = TransferPreferencesStore(fileURL: root.appendingPathComponent("transfer.json"))
        try terminalStore.save(TerminalPreferences())
        let original = try Data(contentsOf: terminalStore.fileURL)
        let broken = Data("broken".utf8)
        try broken.write(to: transferStore.fileURL)
        let controller = TransferSettingsController(store: transferStore)
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")), settingsStore: terminalStore, transferSettings: controller)
        var changed = model.preferences
        changed.fontSize = 22
        await assertConfigurationRejected { try await model.saveSettings(terminal: changed, transfer: TransferPreferences()) }
        XCTAssertEqual(try Data(contentsOf: terminalStore.fileURL), original)
        XCTAssertEqual(try Data(contentsOf: transferStore.fileURL), broken)
    }

    func testSettingsAndBookmarkWritersRespectIndependentInstanceLocks() async throws {
        let root = try directory()
        let terminal = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json"))
        let transfer = TransferPreferencesStore(fileURL: root.appendingPathComponent("transfer.json"))
        let bookmarks = RemoteBookmarkStore(fileURL: root.appendingPathComponent("bookmarks.json"))
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                                settingsStore: terminal, transferSettings: .init(store: transfer))
        var changed = model.preferences
        changed.fontSize = 23
        for file in [terminal.fileURL, transfer.fileURL] {
            let lock = try StorageFileLock(file.appendingPathExtension("lock"), protecting: "测试")
            defer { withExtendedLifetime(lock) {} }
            await assertConfigurationRejected { try await model.saveSettings(terminal: changed, transfer: .init(uploadLimitKiB: 4)) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: terminal.fileURL.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: transfer.fileURL.path))
            XCTAssertNotEqual(model.preferences, changed)
        }
        try await model.saveSettings(terminal: changed, transfer: .init(uploadLimitKiB: 4))
        let list = RemoteDirectoryBookmarks(store: bookmarks)
        let lock = try StorageFileLock(bookmarks.fileURL.appendingPathExtension("lock"), protecting: "测试")
        defer { withExtendedLifetime(lock) {} }
        await assertConfigurationRejected { try await list.toggle("/dir", profile: .init(name: "test", host: "example.test")) }
        XCTAssertTrue(list.bookmarks.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bookmarks.fileURL.path))
    }

    func testStartupReconcilesInterruptedSettingsPairAtEveryWriteBoundary() throws {
        for existing in [true, false] {
            for written in 0...2 {
                let root = try directory()
                let terminal = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json")).configuration
                let transfer = TransferPreferencesStore(fileURL: root.appendingPathComponent("transfer.json")).configuration
                let storage = WorkspaceSettingsStorage(terminal: terminal, transfer: transfer)
                if existing {
                    try JSONEncoder().encode(TerminalPreferences()).write(to: terminal.url)
                    try transfer.save(.init(uploadLimitKiB: 7))
                }
                let before = try (terminal.read().revision, transfer.read().revision)
                var draft = TerminalPreferences()
                draft.fontSize = 25
                let after = try (terminal.prepared(draft), transfer.prepared(.init(uploadLimitKiB: 21)))
                try storage.marker.save(.init(before: before, after: after))
                if written >= 1 { try after.0.restore(replacing: before.0) }
                if written >= 2 { try after.1.restore(replacing: before.1) }
                for _ in 0..<2 {
                    let pair = storage.load()
                    XCTAssertNil(pair.0.error)
                    XCTAssertNil(pair.1.error)
                    XCTAssertEqual(pair.0.revision, written == 2 ? after.0 : before.0)
                    XCTAssertEqual(pair.1.revision, written == 2 ? after.1 : before.1)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: storage.marker.url.path))
                }
            }
        }
    }

    func testUncertainSettingsRecoveryPreservesAllFilesAndBlocksSaving() throws {
        for fault in ["terminal", "transfer", "marker", "checksum", "link"] {
            let root = try directory()
            let terminal = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json")).configuration
            let transfer = TransferPreferencesStore(fileURL: root.appendingPathComponent("transfer.json")).configuration
            let storage = WorkspaceSettingsStorage(terminal: terminal, transfer: transfer)
            let before = try (terminal.save(.init()), transfer.save(.init()))
            var draft = TerminalPreferences()
            draft.fontSize = 24
            let after = try (terminal.prepared(draft), transfer.prepared(.init(uploadLimitKiB: 42)))
            try storage.marker.save(.init(before: before, after: after))
            try after.0.restore(replacing: before.0)
            let url = storage.marker.url
            switch fault {
            case "terminal":
                draft.fontSize = 26
                try terminal.save(draft)
            case "transfer": try transfer.save(.init(downloadLimitKiB: 10))
            case "marker": try Data("broken".utf8).write(to: url)
            case "checksum":
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                json.removeValue(forKey: "oldTerminal")
                try JSONSerialization.data(withJSONObject: json).write(to: url)
            default:
                let copy = root.appendingPathComponent("copy")
                try FileManager.default.moveItem(at: url, to: copy)
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: copy)
            }
            let files = [terminal.url, transfer.url, url]
            let bytes = try files.map { try Data(contentsOf: $0) }
            let pair = storage.load()
            XCTAssertNotNil(pair.0.error)
            XCTAssertNil(pair.0.revision)
            XCTAssertNil(pair.1.revision)
            let current = try (terminal.read().revision, transfer.read().revision)
            XCTAssertThrowsError(try storage.save(draft, .init(), replacing: current))
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, bytes)
        }
    }

    func testTransferLockFailurePreservesOriginalTerminalBytesOrAbsence() async throws {
        for existing in [true, false] {
            let root = try directory()
            let terminalStore = TerminalSettingsStore(fileURL: root.appendingPathComponent("terminal.json"))
            if existing { try JSONEncoder().encode(TerminalPreferences()).write(to: terminalStore.fileURL) }
            let original = try? Data(contentsOf: terminalStore.fileURL)
            // 父目录尚不存在时读入为默认值，取得第二把锁时才会遇到过长的文件名。
            let blockedParent = root.appendingPathComponent("not-created-yet")
            let transferStore = TransferPreferencesStore(fileURL: blockedParent.appendingPathComponent(String(repeating: "x", count: 300) + ".json"))
            XCTAssertNoThrow(try transferStore.load())
            let controller = TransferSettingsController(store: transferStore)
            let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")), settingsStore: terminalStore, transferSettings: controller)
            var changed = model.preferences
            changed.fontSize = 22
            await assertConfigurationRejected { try await model.saveSettings(terminal: changed, transfer: TransferPreferences()) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: blockedParent.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: terminalStore.fileURL.appendingPathExtension("pending").path))
            XCTAssertEqual(try? Data(contentsOf: terminalStore.fileURL), original)
            XCTAssertEqual(model.preferences, TerminalPreferences())
            XCTAssertEqual(controller.preferences, TransferPreferences())
        }
    }

    func testSettingsAndConnectionEditorCannotReplaceEachOther() throws {
        let root = try directory()
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")), settingsStore: .init(fileURL: root.appendingPathComponent("terminal.json")))
        model.newConnection()
        model.showSettings()
        XCTAssertFalse(model.settingsPresented)
        model.editor = nil
        model.showSettings()
        XCTAssertTrue(model.settingsPresented)
        model.newConnection()
        XCTAssertNil(model.editor)
        XCTAssertFalse(model.canPerform(.newConnection))
        model.settingsPresented = false
        XCTAssertTrue(model.canPerform(.newConnection))
    }
}
