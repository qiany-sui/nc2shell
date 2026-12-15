import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class ConnectionManagementTests: XCTestCase {
    @MainActor
    func testSaveAndConnectStartsOnlyAfterProfileAndCredentialAreCommitted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let profile = ConnectionProfile(name: "Demo", host: "example.test", username: "demo", rememberPassword: true)
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                             credentials: credentials, sessionFactory: { saved, environment in
            XCTAssertEqual(try? store.load(), [saved])
            XCTAssertEqual(try? credentials.password(for: saved), "synthetic-password")
            return TerminalSession(profile: saved, environment: environment) { _, _ in
                throw ProfileError("隔离测试不启动网络")
            }
        })
        model.editor = profile

        try await model.saveConnection(profile, password: "synthetic-password",
                                 clearTemporaryPassword: false, connectAfterSaving: true)

        XCTAssertEqual(model.selectedSession?.profile, profile)
        XCTAssertEqual(model.workspaces.count, 1)
        XCTAssertNil(model.editor)
    }

    @MainActor
    func testSaveAndConnectLeavesEditorOpenAndNeverStartsOnFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                             credentials: credentials, sessionFactory: { profile, environment in
            XCTFail("保存失败不得创建会话")
            return TerminalSession(profile: profile, environment: environment) { _, _ in
                throw ProfileError("隔离测试不启动网络")
            }
        })
        let profile = ConnectionProfile(name: "Demo", host: "example.test", username: "demo", rememberPassword: true)
        model.editor = profile
        credentials.rejectWrites = true

        await assertConfigurationRejected { try await model.saveConnection(profile, password: "synthetic-password",
                                                       clearTemporaryPassword: false, connectAfterSaving: true) }
        XCTAssertEqual(model.editor, profile)
        XCTAssertTrue(model.workspaces.isEmpty)
        XCTAssertTrue(try store.load().isEmpty)

        XCTAssertTrue(model.canConnect(profile), "写入失败必须归还建连意图")
        XCTAssertFalse(model.isSavingConfiguration)
        credentials.rejectWrites = false
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let unreadable = Data("broken JSON".utf8)
        try unreadable.write(to: store.fileURL)
        await assertConfigurationRejected { try await model.saveConnection(profile, password: "synthetic-password",
                                                       clearTemporaryPassword: false, connectAfterSaving: true) }
        XCTAssertEqual(model.editor, profile)
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), unreadable)
        XCTAssertNil(try credentials.password(for: profile))

        try FileManager.default.removeItem(at: store.fileURL)
        credentials.afterWritingPassword = {
            try FileManager.default.createDirectory(at: store.fileURL, withIntermediateDirectories: false)
        }
        await assertConfigurationRejected { try await model.saveConnection(profile, password: "synthetic-password",
                                                       clearTemporaryPassword: false, connectAfterSaving: true) }
        XCTAssertEqual(model.editor, profile)
        XCTAssertTrue(model.workspaces.isEmpty)
        XCTAssertNil(try credentials.password(for: profile), "配置写入失败必须撤回刚写入的凭据")
    }

    @MainActor
    func testFailedCredentialUpdateDoesNotDeleteAnUnmodifiedPassword() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                             credentials: credentials)
        let profile = ConnectionProfile(name: "fixture", host: "example.test", username: "user", rememberPassword: true)
        await model.save(profile, password: "original")
        credentials.rejectReplacements = true
        await model.save(profile, password: "changed")
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try credentials.password(for: profile), "original")
        XCTAssertEqual(credentials.deletions, 0)
    }

    @MainActor
    func testRememberingReplacementPasswordUpdatesExistingSessionsOnlyAfterSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                             credentials: credentials)
        var profile = ConnectionProfile(name: "Password switch", host: "example.test", username: "test")
        let other = ConnectionProfile(name: "Other", host: "example.test", username: "test")
        await model.save(profile, password: "old-fixture")
        await model.save(other, password: "other-fixture")
        let first = try XCTUnwrap(model.connect(profile)), second = try XCTUnwrap(model.connect(profile)), unrelated = try XCTUnwrap(model.connect(other))
        let original = try Data(contentsOf: store.fileURL)
        profile.rememberPassword = true
        try Data("corrupt".utf8).write(to: store.fileURL)
        await model.save(profile, password: "new-fixture")
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(first.temporaryPassword, "old-fixture")
        XCTAssertNil(try credentials.password(for: profile))

        try original.write(to: store.fileURL)
        model.errorMessage = nil
        await model.save(profile, password: "new-fixture")
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(first.runtime.authentication === second.runtime.authentication)
        guard case .keychain = first.runtime.authentication.source else { return XCTFail("已有窗格必须在实际提示时读取钥匙串") }
        XCTAssertEqual(unrelated.temporaryPassword, "other-fixture")
        XCTAssertFalse(model.hasTemporaryPassword(for: profile))
        XCTAssertEqual(try credentials.password(for: profile), "new-fixture")
        let remembered = try XCTUnwrap(model.connect(profile))
        XCTAssertNil(remembered.temporaryPassword)
        await model.save(profile, password: "latest-fixture")
        XCTAssertTrue(first.runtime.authentication === second.runtime.authentication)
        guard case .keychain = first.runtime.authentication.source else { return XCTFail("已有窗格必须在实际提示时读取钥匙串") }
        XCTAssertTrue(remembered.runtime.authentication === first.runtime.authentication)
    }

    @MainActor
    func testCloseConnectionsMatchesProfileIDAndRemovesAllTabsAndPanes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")))
        let profile = ConnectionProfile(name: "同名连接", host: "same.test")
        let other = ConnectionProfile(name: "同名连接", host: "same.test")
        await model.save(profile); await model.save(other)
        _ = model.connect(profile)
        _ = model.split(.columns)
        _ = model.connect(profile)
        let survivor = try XCTUnwrap(model.connect(other))
        XCTAssertEqual(model.sessions.count, 4)
        model.closeConnections(profile) { _, _, _ in XCTFail("已结束的会话无需中断确认"); return false }
        XCTAssertEqual(model.sessions.map(\.id), [survivor.id])
        XCTAssertEqual(model.workspaces.count, 1)
        XCTAssertEqual(model.selectedSession?.id, survivor.id)
        XCTAssertEqual(try store.load(), [profile, other])
        model.closeConnections(profile) { _, _, _ in XCTFail("无会话时不弹框"); return false }
        XCTAssertTrue(model.selectedSession === survivor)
    }

    @MainActor
    func testDefaultAuthForChangedAccountDoesNotClearOldSessionCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")))
        var profile = ConnectionProfile(name: "Test", host: "old.example.test", username: "nc")
        await model.save(profile, password: "old-account-fixture")
        let oldSession = try XCTUnwrap(model.connect(profile))
        profile.host = "new.example.test"
        await model.save(profile, clearTemporaryPassword: true)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(oldSession.temporaryPassword, "old-account-fixture")
        XCTAssertFalse(model.hasTemporaryPassword(for: profile))
    }

    @MainActor
    func testSwitchingToSSHDefaultsClearsTemporaryPasswordOnlyAfterSuccessfulSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")))
        let profile = ConnectionProfile(name: "Test", host: "server", username: "nc")
        await model.save(profile, password: "temporary-fixture")
        XCTAssertTrue(model.hasTemporaryPassword(for: profile))
        let session = try XCTUnwrap(model.connect(profile))
        XCTAssertEqual(session.temporaryPassword, "temporary-fixture")
        await model.save(profile)
        XCTAssertTrue(model.hasTemporaryPassword(for: profile), "原有留空保留语义不变")
        let original = try Data(contentsOf: store.fileURL)
        try Data("broken".utf8).write(to: store.fileURL)
        await model.save(profile, clearTemporaryPassword: true)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.hasTemporaryPassword(for: profile))
        XCTAssertEqual(session.temporaryPassword, "temporary-fixture")
        try original.write(to: store.fileURL)
        model.errorMessage = nil
        await model.save(profile, clearTemporaryPassword: true)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.hasTemporaryPassword(for: profile))
        XCTAssertNil(session.temporaryPassword, "已有同账户标签的下次重连不能复用被移除的临时密码")
        XCTAssertNil(try XCTUnwrap(model.connect(profile)).temporaryPassword)
        XCTAssertEqual(try store.load(), [profile])
    }

    @MainActor
    func testSSHDefaultSubmissionClearsStoredPasswordWithoutChangingOtherConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")), credentials: credentials)
        let profile = ConnectionProfile(name: "Test", host: "server", username: "nc", identityFile: "/tmp/key", rememberPassword: true)
        let other = ConnectionProfile(name: "Other", host: "other", username: "nc", rememberPassword: true)
        await model.save(profile, password: "stored-fixture")
        await model.save(other, password: "other-fixture")
        let submission = ConnectionAuthenticationChoice.sshDefaults.submission(profile: profile, password: "ignored")
        await model.save(submission.profile, password: submission.password, clearTemporaryPassword: submission.clearTemporaryPassword)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(try credentials.password(for: profile))
        XCTAssertEqual(try credentials.password(for: other), "other-fixture")
        XCTAssertEqual(model.profiles.first, submission.profile)
        XCTAssertFalse(String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self).contains("fixture"))
    }

    @MainActor
    func testEnteredPasswordRequiresUsernameAndRejectsInvalidSecretsWithoutSaving() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")))
        var profile = ConnectionProfile(name: "Test", host: "host")
        model.editor = profile
        await model.save(profile, password: "temporary-fixture")
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertNotNil(model.editor)
        profile.username = "nc"
        for password in ["line\nbreak", "nul\0byte", String(repeating: "x", count: 1023)] {
            model.errorMessage = nil
            await model.save(profile, password: password)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertTrue(model.profiles.isEmpty)
        }
    }

    @MainActor
    func testSaveSearchClearAndAccountChangeNeverReusePassword() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")), credentials: credentials)
        var profile = ConnectionProfile(name: "开发 数据库", host: "db.example.test", username: "Alice", rememberPassword: true)
        await model.save(profile, password: "isolated-fixture")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.profiles, [profile])
        XCTAssertFalse(String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self).contains("isolated-fixture"))
        for query in ["开发", "DB.EXAMPLE", " alice "] {
            model.connectionQuery = query
            XCTAssertEqual(model.filteredProfiles, [profile])
        }
        model.connectionQuery = "absent"
        XCTAssertTrue(model.filteredProfiles.isEmpty)
        let old = profile
        profile.host = "other.test"
        await model.save(profile)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.profiles, [old])
        model.errorMessage = nil
        await model.save(profile, password: "replacement-fixture")
        XCTAssertNil(try credentials.password(for: old))
        XCTAssertEqual(try credentials.password(for: profile), "replacement-fixture")
        profile.rememberPassword = false
        await model.save(profile)
        XCTAssertNil(try credentials.password(for: profile))
        await model.save(profile, password: nil)
        await model.deleteConfirmed(profile)
        XCTAssertTrue(try store.load().isEmpty)
    }

    @MainActor
    func testKeychainFailureDoesNotSaveOrDismissEditor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        credentials.rejectWrites = true
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")), settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")), credentials: credentials)
        let profile = ConnectionProfile(name: "Test", host: "host", username: "nc", rememberPassword: true)
        model.editor = profile
        await model.save(profile, password: "fixture")
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNotNil(model.editor)
    }

    @MainActor
    func testRenamingPreservesPasswordButPortOrAccountChangeRequiresNewPasswordAndDeleteClearsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")), settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")), credentials: credentials)
        var profile = ConnectionProfile(name: "Original", host: "host", username: "nc", rememberPassword: true)
        await model.save(profile, password: "fixture-password")
        profile.name = "Renamed"
        await model.save(profile)
        XCTAssertEqual(model.profiles, [profile])
        XCTAssertNil(model.errorMessage)
        for changeUser in [false, true] {
            var changed = profile
            if changeUser { changed.username = "other" } else { changed.port = 2222 }
            await model.save(changed)
            XCTAssertEqual(model.profiles, [profile])
            XCTAssertNotNil(model.errorMessage)
            XCTAssertNil(try credentials.password(for: changed))
            model.errorMessage = nil
        }
        await model.deleteConfirmed(profile)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertNil(try credentials.password(for: profile))
    }

    @MainActor
    func testChangingAccountRollsBackOnlyCompletedKeychainSteps() async throws {
        for failure in [MemoryCredentials.Step.readNew, .writeNew, .readPrevious, .removePrevious, .saveFile, .restorePrevious] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
            let credentials = MemoryCredentials()
            let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("terminal.json")), credentials: credentials)
            let previous = ConnectionProfile(name: "previous", host: "fixture.test", username: "first", rememberPassword: true)
            var next = previous
            next.username = "second"
            await model.save(previous, password: "previous-fixture")
            try credentials.setPassword("existing-fixture", for: next)
            let original = try Data(contentsOf: store.fileURL)
            var steps: [MemoryCredentials.Step] = []
            credentials.beforeAccess = { profile, write, deleting in
                let step: MemoryCredentials.Step
                if profile.username == next.username { step = !write ? .readNew : steps.contains(.writeNew) ? .restoreNew : .writeNew }
                else { step = !write ? .readPrevious : deleting ? .removePrevious : .restorePrevious }
                steps.append(step)
                if step == failure { throw ProfileError("测试凭据步骤失败") }
                if step == .removePrevious && (failure == .saveFile || failure == .restorePrevious) {
                    try Data("changed".utf8).write(to: store.fileURL)
                }
            }
            await assertConfigurationRejected { try await model.saveConnection(next, password: "next-fixture", clearTemporaryPassword: false, connectAfterSaving: true) } check: { error in
                if failure == .restorePrevious { XCTAssertTrue(error.localizedDescription.contains("恢复失败")) }
            }
            credentials.beforeAccess = nil
            XCTAssertEqual(model.profiles, [previous])
            XCTAssertTrue(model.sessions.isEmpty)
            XCTAssertEqual(try credentials.password(for: next), "existing-fixture")
            XCTAssertEqual(try credentials.password(for: previous), failure == .restorePrevious ? nil : "previous-fixture")
            if failure == .readNew || failure == .writeNew { XCTAssertFalse(steps.contains(.restoreNew)) }
            if failure == .saveFile || failure == .restorePrevious {
                XCTAssertEqual(Array(steps.suffix(4)), [.readPrevious, .restorePrevious, .readNew, .restoreNew])
            } else {
                XCTAssertEqual(try Data(contentsOf: store.fileURL), original)
                XCTAssertFalse(steps.contains(.restorePrevious))
            }
        }
    }

    @MainActor
    func testStaleProfileCannotRemoveAnotherAccountOrOverwriteExternalEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let credentials = MemoryCredentials()
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("terminal.json")), credentials: credentials)
        let old = ConnectionProfile(name: "old", host: "first.test", username: "fixture", rememberPassword: true)
        var current = old
        current.host = "second.test"
        await model.save(old, password: "first-fixture")
        await model.save(current, password: "second-fixture")
        await model.deleteConfirmed(old)
        XCTAssertEqual(try store.load(), [current])
        XCTAssertEqual(try credentials.password(for: current), "second-fixture")

        var external = current
        external.name = "external"
        try store.save([external])
        await assertConfigurationRejected { try await model.saveConnection(current, password: "changed", clearTemporaryPassword: false, connectAfterSaving: false) }
        await model.deleteConfirmed(current)
        XCTAssertEqual(try store.load(), [external])
        XCTAssertEqual(try credentials.password(for: current), "second-fixture")
    }

    @MainActor
    func testExternalEditDuringKeychainWriteRollsBackCredentialOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("terminal.json")), credentials: credentials)
        let profile = ConnectionProfile(name: "initial", host: "fixture.test", username: "fixture", rememberPassword: true)
        await model.save(profile, password: "original")
        var external = profile
        external.name = "external"
        credentials.afterWritingPassword = {
            credentials.afterWritingPassword = nil
            try store.save([external])
        }
        await assertConfigurationRejected { try await model.saveConnection(profile, password: "modified", clearTemporaryPassword: false, connectAfterSaving: true) }
        XCTAssertEqual(try store.load(), [external])
        XCTAssertEqual(try credentials.password(for: profile), "original")
        XCTAssertTrue(model.sessions.isEmpty)
    }

    @MainActor
    func testCredentialOnlyCommitInvalidatesOtherWindowEvenWithIdenticalJSON() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let credentials = MemoryCredentials()
        let profile = ConnectionProfile(name: "saved", host: "demo.test", username: "user", rememberPassword: true)
        try store.save([profile])
        try credentials.setPassword("old", for: profile)
        let before = try Data(contentsOf: store.fileURL)
        let settings = TerminalSettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let current = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        let stale = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        try await current.saveConnection(profile, password: "latest", clearTemporaryPassword: false, connectAfterSaving: false)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
        await assertConfigurationRejected { try await stale.saveConnection(profile, password: "stale", clearTemporaryPassword: false, connectAfterSaving: true) }
        XCTAssertEqual(try credentials.password(for: profile), "latest")
        XCTAssertTrue(stale.sessions.isEmpty)
        XCTAssertNotNil(stale.storageError)
        await stale.reloadConnections()
        XCTAssertNil(stale.storageError)
        try await stale.saveConnection(profile, password: "confirmed", clearTemporaryPassword: false, connectAfterSaving: false)
        XCTAssertEqual(try credentials.password(for: profile), "confirmed")
    }

    @MainActor
    func testCompensationDoesNotOverwriteAnExternalCredentialChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let credentials = MemoryCredentials()
        let profile = ConnectionProfile(name: "saved", host: "demo.test", username: "user", rememberPassword: true)
        let settings = TerminalSettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let model = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        await model.save(profile, password: "old")
        var external = profile
        external.name = "external"
        credentials.afterWritingPassword = {
            credentials.afterWritingPassword = nil
            try credentials.setPassword("e\u{301}", for: profile)
            try store.save([external])
        }
        await assertConfigurationRejected { try await model.saveConnection(profile, password: "\u{e9}", clearTemporaryPassword: false, connectAfterSaving: true) }
        XCTAssertTrue(try XCTUnwrap(credentials.password(for: profile)).utf8.elementsEqual("e\u{301}".utf8))
        XCTAssertEqual(try store.load(), [external])
        XCTAssertTrue(model.sessions.isEmpty)
        let reopened = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        let session = try XCTUnwrap(reopened.connect(external))
        XCTAssertFalse(session.runtime.authentication.source.isAutomatic)
    }

    @MainActor
    func testOverlappingWriterCannotInterleaveCredentialAndConnectionCommits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let credentials = MemoryCredentials()
        let profile = ConnectionProfile(name: "saved", host: "demo.test", username: "user", rememberPassword: true)
        try store.save([profile])
        try credentials.setPassword("old", for: profile)
        let settings = TerminalSettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let first = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        let second = ConnectionStorage(store: store, keychain: credentials)
        let snapshot = ConnectionSnapshot.read(store)
        credentials.afterWritingPassword = {
            credentials.afterWritingPassword = nil
            var competing = profile
            competing.name = "other"
            XCTAssertThrowsError(try second.commit(snapshot, previous: profile, profile: competing, password: "other"))
        }
        try await first.saveConnection(profile, password: "first", clearTemporaryPassword: false, connectAfterSaving: false)
        XCTAssertEqual(try store.load(), [profile])
        XCTAssertEqual(try credentials.password(for: profile), "first")
    }

    @MainActor
    func testInterruptedAccountChangeRequiresConfirmationForEachAccountAndGuardsExistingBroker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let credentials = MemoryCredentials()
        let settings = TerminalSettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let first = ConnectionProfile(name: "first", host: "test.invalid", username: "old", rememberPassword: true)
        var second = first
        second.username = "new"
        let other = ConnectionProfile(name: "other", host: "test.invalid", username: "old", rememberPassword: true)
        let model = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        await model.save(first, password: "first-value")
        await model.save(other, password: "other-value")
        let captured = try XCTUnwrap(model.connect(first)).runtime.authentication.source
        let file = root.appendingPathComponent("connections.state.json")
        let before = try Data(contentsOf: store.fileURL)
        var marker: Data?
        credentials.beforeAccess = { _, write, _ in
            if write, marker == nil { marker = try Data(contentsOf: file) }
        }
        try await model.saveConnection(second, password: "new-value", clearTemporaryPassword: false, connectAfterSaving: false)
        credentials.beforeAccess = nil
        let intent = try XCTUnwrap(marker)
        let decoded = try JSONDecoder().decode(ConnectionState.self, from: intent)
        XCTAssertEqual(Set(decoded.pending), [first.account, second.account])
        let text = String(decoding: intent, as: UTF8.self)
        XCTAssertFalse(text.contains("first-value") || text.contains("new-value") || text.contains("identityFile"))
        XCTAssertTrue(try store.stateFile.read().value.pending.isEmpty)

        // 复原改账户时已修改凭据、尚未提交配置的中断点。
        try before.write(to: store.fileURL, options: .atomic)
        try intent.write(to: file, options: .atomic)
        XCTAssertThrowsError(try captured.password(for: first))
        let reopened = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        XCTAssertEqual(Set(reopened.pendingCredentials), [first.account, second.account])
        let affected = try XCTUnwrap(reopened.connect(first))
        XCTAssertFalse(affected.runtime.authentication.source.isAutomatic)
        XCTAssertTrue(try XCTUnwrap(reopened.connect(other)).runtime.authentication.source.isAutomatic)
        await assertConfigurationRejected { try await reopened.saveConnection(first, password: nil, clearTemporaryPassword: false, connectAfterSaving: false) }
        try await reopened.saveConnection(first, password: "verified", clearTemporaryPassword: false, connectAfterSaving: false)
        XCTAssertEqual(try affected.runtime.authentication.source.password(for: first), "verified")
        XCTAssertEqual(reopened.pendingCredentials, [second.account])
        XCTAssertEqual(try credentials.password(for: second), "new-value")
        await reopened.clearInterruptedCredential(second.account)
        XCTAssertNil(reopened.errorMessage)
        XCTAssertNil(try credentials.password(for: second))
        XCTAssertEqual(try credentials.password(for: first), "verified")
        XCTAssertEqual(try credentials.password(for: other), "other-value")
        XCTAssertEqual(try store.load(), [first, other])
        XCTAssertTrue(try store.stateFile.read().value.pending.isEmpty)
    }

    @MainActor
    func testInterruptedAdditionAndDeletionCanClearOrphanOrDisableRemembering() async throws {
        for present in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
            let credentials = MemoryCredentials()
            let profile = ConnectionProfile(name: "saved", host: "demo.test", username: "user", rememberPassword: true)
            if present { try store.save([profile]) }
            else { try credentials.setPassword("incomplete", for: profile) }
            try store.stateFile.save(.init(pending: [profile.account]))
            let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                                    credentials: credentials)
            XCTAssertEqual(model.pendingCredentials, [profile.account])
            XCTAssertEqual(credentials.deletions, 0)
            credentials.rejectWrites = true
            await model.clearInterruptedCredential(profile.account)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(try store.stateFile.read().value.pending, [profile.account])
            model.errorMessage = nil
            credentials.rejectWrites = false
            await model.clearInterruptedCredential(profile.account)
            XCTAssertNil(model.errorMessage)
            XCTAssertTrue(model.pendingCredentials.isEmpty)
            XCTAssertNil(try credentials.password(for: profile))
            XCTAssertEqual(try store.load().map(\.rememberPassword), present ? [false] : [])
            XCTAssertEqual(FileManager.default.fileExists(atPath: store.fileURL.path), present)
        }
    }

    @MainActor
    func testUnreadableOrLinkedStateRetainsManualLoginButBlocksAutomaticAuthenticationAndSaving() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let credentials = MemoryCredentials()
        let profile = ConnectionProfile(name: "saved", host: "demo.test", username: "user", rememberPassword: true)
        try store.save([profile])
        try credentials.setPassword("original", for: profile)
        let settings = TerminalSettingsStore(fileURL: root.appendingPathComponent("settings.json"))
        let model = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
        let source = try XCTUnwrap(model.connect(profile)).runtime.authentication.source
        let file = root.appendingPathComponent("connections.state.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try source.password(for: profile), "original")
        try Data("broken".utf8).write(to: file)
        for linked in [false, true] {
            if linked {
                let target = root.appendingPathComponent("target")
                try FileManager.default.moveItem(at: file, to: target)
                try JSONEncoder().encode(ConnectionState(pending: [])).write(to: target)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            }
            let data = try Data(contentsOf: file)
            XCTAssertThrowsError(try source.password(for: profile))
            let reopened = makeTestApp(store: store, settingsStore: settings, credentials: credentials)
            XCTAssertNotNil(reopened.storageError)
            XCTAssertEqual(reopened.profiles, [profile])
            XCTAssertFalse(try XCTUnwrap(reopened.connect(profile)).runtime.authentication.source.isAutomatic)
            await assertConfigurationRejected { try await reopened.saveConnection(profile, password: "unexpected", clearTemporaryPassword: false, connectAfterSaving: true) }
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertEqual(try credentials.password(for: profile), "original")
        }
    }

    @MainActor
    func testCredentialReadsAndWritesDuringSaveRunOffMainThread() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryCredentials()
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                                settingsStore: .init(fileURL: root.appendingPathComponent("terminal.json")), credentials: credentials)
        let profile = ConnectionProfile(name: "test", host: "demo.invalid", username: "test", rememberPassword: true)
        var accesses = [Bool]()
        credentials.beforeAccess = { _, writing, _ in
            XCTAssertFalse(Thread.isMainThread)
            accesses.append(writing)
        }
        try await model.saveConnection(profile, password: "temporary-test", clearTemporaryPassword: false, connectAfterSaving: false)
        XCTAssertEqual(accesses, [false, true])
    }

    @MainActor
    func testSavingConnectionReservesOnlyItsIDAndExitWaitsWithoutOpeningATab() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")))
        let profile = ConnectionProfile(name: "saving", host: "test.invalid")
        let other = ConnectionProfile(name: "other", host: "test.invalid")
        model.editor = profile
        ConfigurationIO.queue.suspend()
        var suspended = true
        defer { if suspended { ConfigurationIO.queue.resume() } }
        let write = Task { try await model.saveConnection(profile, password: nil, clearTemporaryPassword: false, connectAfterSaving: true) }
        try await eventually { model.isSavingConfiguration }
        XCTAssertFalse(model.canConnect(profile))
        XCTAssertNil(model.connect(profile))
        XCTAssertTrue(model.canConnect(other))
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertTrue(try store.load().isEmpty)
        XCTAssertEqual(model.editor, profile)
        await assertConfigurationRejected { try await model.saveConnection(profile, password: nil, clearTemporaryPassword: false, connectAfterSaving: false) }
        var replies = 0
        model.lifecycle.onAllWorkEnded = { replies += 1 }
        model.lifecycle.disconnectAll()
        XCTAssertTrue(model.lifecycle.hasActiveWork)
        XCTAssertEqual(replies, 0)
        ConfigurationIO.queue.resume()
        suspended = false
        try await write.value
        XCTAssertFalse(model.isSavingConfiguration)
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertEqual(try store.load(), [profile])
        XCTAssertEqual(replies, 1)
        XCTAssertFalse(model.lifecycle.hasActiveWork)
    }

    func testSharedPromptLockPreventsWritingAndRetainsTheSameInode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let profile = ConnectionProfile(name: "test", host: "demo.invalid", username: "test", rememberPassword: true)
        let file = root.appendingPathComponent("connections.lock")
        let snapshot = ConnectionSnapshot.read(store)
        let storage = ConnectionStorage(store: store, keychain: MemoryCredentials())
        let inode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber)
        try store.withVerifiedAccount(profile.account) {
            XCTAssertNoThrow(try store.withVerifiedAccount(profile.account) {})
            XCTAssertThrowsError(try storage.commit(snapshot, previous: nil, profile: profile, password: "blocked"))
        }
        _ = try storage.commit(snapshot, previous: nil, profile: profile, password: "confirmed")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber, inode)
        XCTAssertEqual(try Data(contentsOf: file), Data())
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("unsafe"))
        XCTAssertThrowsError(try store.withVerifiedAccount(profile.account) {})
        XCTAssertNotNil(ConnectionSnapshot.read(store).error)
    }

    func testAskpassRecognizesOnlyClientAccountPasswordPrompt() {
        XCTAssertFalse(SSHAskpass.isAccountPasswordPrompt("e\u{301}@host's password: ", username: "\u{e9}"))
        XCTAssertTrue(SSHAskpass.isAccountPasswordPrompt("nc@server's password: ", username: "nc"))
        for prompt in ["Password:", "Verification code: ", "other@server's password: ", "Enter passphrase for key 'nc@server': ", "Enter nc@server's old password: ", "nc@server's password: \n"] {
            XCTAssertFalse(SSHAskpass.isAccountPasswordPrompt(prompt, username: "nc"))
        }
    }
}

private final class MemoryCredentials: ConnectionCredentials {
    var values: [String: String] = [:]
    enum Step { case readNew, writeNew, readPrevious, removePrevious, saveFile, restorePrevious, restoreNew }
    var beforeAccess: ((ConnectionProfile, Bool, Bool) throws -> Void)?
    var rejectWrites = false
    var rejectReplacements = false
    var deletions = 0
    var afterWritingPassword: (() throws -> Void)?
    private func key(_ profile: ConnectionProfile) -> String { "\(profile.id)|\(profile.host)|\(profile.port)|\(profile.username)" }
    func password(for profile: ConnectionProfile) throws -> String? {
        try beforeAccess?(profile, false, false)
        return values[key(profile)]
    }
    func setPassword(_ password: String?, for profile: ConnectionProfile) throws {
        try beforeAccess?(profile, true, password == nil)
        if password == nil { deletions += 1 }
        if rejectWrites || (rejectReplacements && password != nil) { throw ProfileError("测试钥匙串拒绝写入") }
        values[key(profile)] = password
        if password != nil { try afterWritingPassword?() }
    }
}
