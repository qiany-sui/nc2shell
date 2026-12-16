import XCTest
import AppKit
import Nc2ShellCore
@testable import Nc2Shell

final class TerminalIntegrationTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2-terminal-integration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    private func makeSession(_ fixture: LoopbackFixture, profile: ConnectionProfile? = nil, environment: SessionEnvironment? = nil) -> TerminalSession {
        TerminalSession(profile: profile ?? fixture.profile("隔离终端"), environment: environment ?? makeTestEnvironment(), argumentBuilder: fixture.arguments)
    }

    @MainActor
    func testCompactPromptKeepsFullDirectoryAndStartupFilesAcrossReconnect() async throws {
        let fixture = try loopbackFixture(), base = URL(fileURLWithPath: fixture.directory)
        let deep = base.appendingPathComponent("prompt-\(UUID())/one/two/output/html")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        for zsh in [false, true] {
            let file = base.appendingPathComponent(zsh ? ".zshrc" : ".bash_profile")
            let original = try Data(contentsOf: file)
            defer { try? original.write(to: file) }
            let prompt = zsh ? #"PROMPT='%F{green}PROMPT<%~>%f '"# : #"PS1='\[\e[32m\]PROMPT<\w>\[\e[0m\] '"#
            let configured = original + Data(("\n" + prompt + "\ncd " + ShellIntegration.quote(deep.path) + "\n").utf8)
            try configured.write(to: file)
            let session = makeSession(fixture, profile: .init(name: "短路径", host: "127.0.0.1", port: fixture.port,
                                                             username: zsh ? "zsh-test" : "key-test", identityFile: fixture.key))
            defer { session.disconnect() }
            for _ in 0..<2 {
                session.start()
                try await eventually { session.state == .connected && session.files.locationValidated && session.files.path == deep.path }
                try await eventually { self.output(session).range(of: #"PROMPT<(~/)?\.\.\./output/html>"#, options: .regularExpression) != nil }
                XCTAssertEqual(session.remoteDirectory?.path, deep.path)
                session.terminal.send(txt: "pwd\rfalse\rprintf 'STATUS_%s\\n' $?\r")
                // 提示符缩短不影响 pwd；长输出仍会按终端列宽换行。
                try await eventually { self.output(session).contains("STATUS_1") && self.output(session).replacingOccurrences(of: "\n", with: "").contains(deep.path) }
                XCTAssertEqual(try Data(contentsOf: file), configured, "启动与重连不能改写远端配置")
                session.disconnect()
                try await eventually { !session.isRunning }
            }
        }
    }

    @MainActor
    func testConnectingBlocksDuplicateActionsButAllowsOtherProfilesAndLaterTabs() async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory()
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let profile = fixture.profile("原连接"), other = fixture.profile("同地址另一配置")
        try store.save([profile, other])
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                                sessionFactory: { self.makeSession(fixture, profile: $0, environment: $1) })
        defer { model.lifecycle.disconnectAll() }
        let first = try XCTUnwrap(model.connect(profile))
        XCTAssertEqual(first.state, .connecting)
        XCTAssertFalse(model.canPerform(.connect))
        model.perform(.connect)
        _ = model.connect(try XCTUnwrap(model.workspaceAddProfile))
        _ = model.connect(first.profile)
        XCTAssertEqual(model.workspaces.count, 1)
        XCTAssertTrue(model.selectedSession === first)
        var edited = profile
        edited.name = "尚未保存"
        model.editor = edited
        await assertConfigurationRejected { try await model.saveConnection(edited, password: nil, clearTemporaryPassword: false, connectAfterSaving: true) }
        XCTAssertEqual(try store.load(), [profile, other])
        XCTAssertEqual(model.editor, edited)
        model.editor = nil
        model.selectedProfileID = other.id
        XCTAssertTrue(model.canPerform(.connect))
        model.perform(.connect)
        XCTAssertEqual(model.sessions.map(\.profile.id), [profile.id, other.id])
        try await eventually { model.sessions.allSatisfy { $0.state == .connected } }
        model.selectedProfileID = profile.id
        XCTAssertTrue(model.canPerform(.connect))
        model.perform(.connect)
        XCTAssertEqual(model.workspaces.count, 3)
        model.lifecycle.disconnectAll()
        try await eventually { !model.workspace.hasRunningSessions }
    }

    @MainActor
    func testRetryFromOldPaneIsBlockedWhileSameIDConnects() async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory()
        let profile = fixture.profile("重复重试")
        var launches = 0
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                                settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                                sessionFactory: { profile, environment in
            TerminalSession(profile: profile, environment: environment) { profile, control in
                launches += 1
                if launches == 1 { throw ProfileError("模拟首次未连接") }
                return try fixture.arguments(profile: profile, controlPath: control)
            }
        })
        defer { model.lifecycle.disconnectAll() }
        let failed = try XCTUnwrap(model.connect(profile))
        XCTAssertEqual(failed.state, .failed)
        var edited = profile
        edited.name = "已修改名称"
        let pending = try XCTUnwrap(model.connect(edited))
        XCTAssertNil(model.connect(profile))
        TerminalFailureButtons(model: model, session: failed).authenticateManually()
        model.reconnect(failed)
        XCTAssertEqual(launches, 2)
        XCTAssertTrue(model.selectedSession === pending)
        try await eventually { pending.state == .connected }
        model.reconnect(failed)
        try await eventually { failed.state == .connected }
        model.lifecycle.disconnectAll()
        try await eventually { !model.workspace.hasRunningSessions }
    }

    @MainActor
    func testCloseProfileConfirmsOnceCancelsTransferAndKeepsOtherLiveConnection() async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory()
        let settings = TransferSettingsController(store: .init(fileURL: root.appendingPathComponent("transfers.json")))
        settings.applyPreferences(.init(uploadLimitKiB: 1))
        let store = ConnectionStore(fileURL: root.appendingPathComponent("connections.json"))
        let model = makeTestApp(store: store, settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                             transferSettings: settings, sessionFactory: { self.makeSession(fixture, profile: $0, environment: $1) })
        let profile = fixture.profile("同名连接")
        let other = ConnectionProfile(name: profile.name, host: profile.host, port: profile.port, username: profile.username, identityFile: profile.identityFile)
        await model.save(profile); await model.save(other)
        let first = try XCTUnwrap(model.connect(profile))
        let second = try XCTUnwrap(model.split(.columns))
        try await eventually { first.state == .connected && second.state == .connected }
        let third = try XCTUnwrap(model.connect(profile))
        let survivor = try XCTUnwrap(model.connect(other))
        defer { model.lifecycle.disconnectAll() }
        try await eventually { model.sessions.allSatisfy { $0.state == .connected } && first.files.locationValidated && !first.files.isLoading }
        let before = model.sessions.map(\.id), workspaces = model.workspaces.map(\.id)
        var confirmations = 0
        model.closeConnections(profile) { title, detail, _ in
            confirmations += 1
            XCTAssertTrue(title.contains(profile.name))
            XCTAssertTrue(detail.contains("3"))
            return false
        }
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(model.sessions.map(\.id), before)
        XCTAssertEqual(model.workspaces.map(\.id), workspaces)
        XCTAssertTrue(model.sessions.allSatisfy { $0.state == .connected })
        let upload = root.appendingPathComponent("close-\(UUID()).bin")
        try Data(repeating: 42, count: 512 * 1024).write(to: upload)
        first.files.upload([upload], expectedPath: first.files.path, connectionID: first.files.connectionID, revision: first.files.locationRevision)
        try await eventually { first.files.isTransferring }
        let survivorPID = survivor.runtime.process?.shellPid
        model.closeConnections(profile) { _, _, _ in confirmations += 1; return true }
        XCTAssertEqual(confirmations, 2, "整组关闭只再确认一次")
        try await eventually { model.sessions.count == 1 && !first.files.isTransferring }
        XCTAssertTrue(model.sessions.first === survivor)
        XCTAssertEqual(model.workspaces.count, 1)
        XCTAssertEqual(survivor.runtime.process?.shellPid, survivorPID)
        XCTAssertFalse(first.isRunning || second.isRunning || third.isRunning)
        XCTAssertFalse(first.files.isConnected)
        XCTAssertEqual(try store.load(), [profile, other])
        survivor.terminal.send(txt: "printf 'OTHER_%s\\n' SURVIVED\r")
        try await eventually { self.output(survivor).contains("OTHER_SURVIVED") }
    }

    @MainActor
    func testCloseProfileCancelsPendingAutomaticReconnect() async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory()
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                             sessionFactory: { self.makeSession(fixture, profile: $0, environment: $1) })
        let profile = ConnectionProfile(name: "待重连", host: "127.0.0.1", port: fixture.port, username: "key-test", identityFile: fixture.key, autoReconnect: true)
        await model.save(profile)
        let session = try XCTUnwrap(model.connect(profile))
        defer { model.lifecycle.disconnectAll() }
        try await eventually { session.state == .connected }
        session.terminal.send(txt: "exit 255\r")
        try await eventually { session.state == .reconnecting }
        XCTAssertFalse(model.canPerform(.connect))
        model.perform(.connect)
        _ = model.connect(try XCTUnwrap(model.workspaceAddProfile))
        XCTAssertEqual(model.workspaces.count, 1)
        let endedProcess = session.runtime.process
        var confirmations = 0
        model.closeConnections(profile) { _, _, _ in confirmations += 1; return true }
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertTrue(model.workspaces.isEmpty)
        try await Task.sleep(nanoseconds: 3_200_000_000)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.runtime.process?.running == true)
        XCTAssertTrue(session.runtime.process === endedProcess, "取消后不能再次创建 SSH 进程")
    }

    @MainActor
    func testSplitKeepsLiveSSHAndDirectoryStateIndependentAcrossFocusTabsAndClose() async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory()
        let model = makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                             settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                             sessionFactory: { self.makeSession(fixture, profile: $0, environment: $1) })
        let profile = fixture.profile("隔离终端")
        let first = try XCTUnwrap(model.connect(profile))
        let second = try XCTUnwrap(model.split(.columns)), workspaceID = try XCTUnwrap(model.selectedWorkspace?.id)
        defer { model.lifecycle.disconnectAll() }
        try await eventually { first.state == .connected && second.state == .connected && first.files.locationValidated && second.files.locationValidated }
        let firstPID = first.runtime.process?.shellPid, secondPID = second.runtime.process?.shellPid
        XCTAssertNotEqual(firstPID, secondPID)
        XCTAssertNotEqual(first.controlPath, second.controlPath)
        first.terminal.send(txt: "cd 'My Files'\r")
        try await eventually { first.files.path == fixture.directory + "/My Files" && first.files.locationValidated }
        XCTAssertEqual(second.files.path, fixture.directory)
        model.workspace.focus(first.id)
        XCTAssertTrue(model.selectedSession?.files === first.files)
        model.workspace.focus(second.id)
        XCTAssertTrue(model.selectedSession?.files === second.files)
        let third = try XCTUnwrap(model.connect(profile))
        try await eventually { third.state == .connected }
        model.workspace.selectWorkspace(workspaceID)
        _ = model.split(.rows)
        XCTAssertEqual(first.runtime.process?.shellPid, firstPID)
        XCTAssertEqual(second.runtime.process?.shellPid, secondPID)
        XCTAssertEqual(first.files.path, fixture.directory + "/My Files")
        second.disconnect()
        try await eventually { !second.isRunning }
        model.close(second)
        XCTAssertTrue(model.selectedSession === first)
        XCTAssertNil(model.selectedWorkspace?.secondarySessionID)
        first.terminal.send(txt: "printf 'SURVIVING_%s\\n' CONNECTION\r")
        try await eventually { self.output(first).contains("SURVIVING_CONNECTION") }
        model.lifecycle.disconnectAll()
        try await eventually { !model.workspace.hasRunningSessions }
    }

    @MainActor
    func testBehaviorPreferencesSurviveFirstStartLiveUpdateManualAndAutomaticReconnect() async throws {
        let fixture = try loopbackFixture()
        let profile = ConnectionProfile(name: "终端行为", host: "127.0.0.1", port: fixture.port, username: "key-test", identityFile: fixture.key, autoReconnect: true)
        let session = makeSession(fixture, profile: profile)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(TerminalPreferences())) as? [String: Any])
        json["scrollbackLines"] = 50_000
        json["optionAsMetaKey"] = false
        let preferences = try JSONDecoder().decode(TerminalPreferences.self, from: JSONSerialization.data(withJSONObject: json))
        session.adapter.applyPreferences(preferences)
        session.start()
        defer { session.disconnect() }
        try await eventually { session.state == .connected }
        XCTAssertEqual(session.terminal.getTerminal().options.scrollback, 50_000)
        XCTAssertFalse(session.terminal.optionAsMetaKey)
        let view = session.terminal, process = session.runtime.process
        json["scrollbackLines"] = 5_000
        json["optionAsMetaKey"] = true
        session.adapter.applyPreferences(try JSONDecoder().decode(TerminalPreferences.self, from: JSONSerialization.data(withJSONObject: json)))
        XCTAssertTrue(session.terminal === view)
        XCTAssertTrue(session.runtime.process === process)
        XCTAssertEqual(view.getTerminal().options.scrollback, 5_000)
        XCTAssertTrue(view.optionAsMetaKey)
        session.disconnect()
        try await eventually { !session.isRunning }
        session.start()
        try await eventually { session.state == .connected }
        XCTAssertFalse(session.terminal === view)
        XCTAssertEqual(session.terminal.getTerminal().options.scrollback, 5_000)
        XCTAssertTrue(session.terminal.optionAsMetaKey)
        session.adapter.applyPreferences(preferences)
        let beforeAutomatic = session.runtime.process
        session.terminal.send(txt: "exit 255\r")
        try await eventually { session.state == .connected && session.runtime.process !== beforeAutomatic }
        XCTAssertEqual(session.terminal.getTerminal().options.scrollback, 50_000)
        XCTAssertFalse(session.terminal.optionAsMetaKey)
        session.terminal.send(txt: "printf 'BEHAVIOR_%s\\n' READY\r")
        try await eventually { self.output(session).contains("BEHAVIOR_READY") }
    }

    @MainActor
    func testLogCreationReturnsBeforePublishingAndStopDrainsOpeningWriter() async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory(), session = makeSession(fixture)
        session.start()
        defer { session.disconnect() }
        try await eventually { session.state == .connected && session.files.locationValidated }
        let file = root.appendingPathComponent("opening.log"), next = root.appendingPathComponent("next.log")
        try session.adapter.startLogging(to: file)
        XCTAssertNil(session.adapter.logURL)
        XCTAssertThrowsError(try session.adapter.startLogging(to: next))
        session.adapter.receive(Array("OPENING-\u{1b}[31m中文\u{1b}[0m\r\n".utf8)[...])
        session.adapter.stopLogging()
        let firstClose = session.adapter.pendingLogClose
        try session.adapter.startLogging(to: next)
        await firstClose?.value
        try await eventually { session.adapter.logURL == next }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "OPENING-中文\r\n")
        XCTAssertNil(session.adapter.logError)
        session.adapter.stopLogging()
        await session.adapter.pendingLogClose?.value
        XCTAssertNil(session.adapter.logURL)
    }

    @MainActor
    func testLoopbackPromptRedrawKeepsUnchangedSearchMatchForNavigation() async throws {
        let fixture = try loopbackFixture(), session = makeSession(fixture)
        session.start()
        defer { session.disconnect() }
        try await eventually { session.state == .connected && session.files.locationValidated }
        session.terminal.send(txt: "printf 'NAV_%s\\n' HIT HIT\r")
        try await eventually { self.output(session).components(separatedBy: "NAV_HIT").count == 3 }
        let adapter = session.adapter
        adapter.showFind()
        adapter.searchText = "NAV_HIT"
        adapter.closeSearch()
        adapter.showFind()
        try await eventually { adapter.searchSummary == "1 / 2" }
        // 真实 PTY 在显示查找栏后还可能收到提示符重绘，命中行本身没有改变。
        session.terminal.send(txt: "printf '\\rREFRESH_%s\\n' DONE\r")
        try await eventually { self.output(session).contains("REFRESH_DONE") }
        XCTAssertEqual(session.terminal.getSelection(), "NAV_HIT")
        adapter.showFind(.next)
        XCTAssertEqual(adapter.searchSummary, "2 / 2")
        adapter.showFind(.previous)
        XCTAssertEqual(adapter.searchSummary, "1 / 2")
    }

    @MainActor
    func testManualLogOnlyCapturesRemoteOutputAndStopsAcrossDisconnectAndReconnect() async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory(), session = makeSession(fixture)
        session.start()
        defer { session.disconnect() }
        try await eventually { session.state == .connected && session.files.locationValidated }
        // 关闭回显的 read 模拟密码式输入，测试数据不是真实凭据。
        session.terminal.send(txt: "stty -echo; printf 'READY_%s\\n' FOR_INPUT; IFS= read -r answer; if [ \"$answer\" = 'nonsecret-test-input' ]; then printf '\\033[32m远端_%s\\033[0m\\n' 完成; else printf 'WRONG_INPUT\\n'; fi; stty echo\r")
        try await eventually { self.output(session).contains("READY_FOR_INPUT") }
        let file = root.appendingPathComponent("remote.log")
        try session.adapter.startLogging(to: file)
        session.adapter.showFind()
        session.adapter.searchText = "SEARCH_MUST_STAY_LOCAL"
        session.adapter.showFind(.next)
        session.adapter.showFind(.previous)
        session.terminal.send(txt: "nonsecret-test-input\r")
        try await eventually { self.output(session).contains("远端_完成") }
        session.adapter.stopLogging()
        await session.adapter.pendingLogClose?.value
        let firstLog = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(firstLog.contains("远端_完成"))
        XCTAssertFalse(firstLog.contains("nonsecret-test-input"))
        XCTAssertFalse(firstLog.contains("SEARCH_MUST_STAY_LOCAL"))
        XCTAssertFalse(firstLog.contains("\u{1b}"))
        session.terminal.send(txt: "printf 'AFTER_%s\\n' STOP\r")
        try await eventually { self.output(session).contains("AFTER_STOP") }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), firstLog)
        try session.adapter.startLogging(to: file)
        try await eventually { !session.adapter.isLogging && session.adapter.logError != nil }
        XCTAssertTrue(session.adapter.logError?.contains("已存在") == true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), firstLog)
        XCTAssertEqual(session.state, .connected)
        let disconnectFile = root.appendingPathComponent("disconnect.log")
        try session.adapter.startLogging(to: disconnectFile)
        let oldProcess = try XCTUnwrap(session.runtime.process)
        let oldTerminal = session.terminal
        let oldDelegate = SessionProcessDelegate(owner: session.runtime)
        oldDelegate.process = oldProcess
        session.disconnect()
        XCTAssertNil(session.adapter.logURL)
        try await eventually { !session.isRunning }
        let stopped = try Data(contentsOf: disconnectFile)
        session.start()
        try await eventually { session.state == .connected }
        XCTAssertNil(session.adapter.logURL)
        oldDelegate.dataReceived(slice: Array("STALE_OUTPUT_MUST_BE_IGNORED".utf8)[...])
        oldDelegate.processTerminated(oldProcess, exitCode: 0)
        session.adapter.send(source: oldTerminal, data: Array("printf 'STALE_%s\\n' INPUT\r".utf8)[...])
        session.terminal.send(txt: "printf 'NEW_%s\\n' SESSION\r")
        try await eventually { self.output(session).contains("NEW_SESSION") }
        XCTAssertEqual(session.state, .connected)
        XCTAssertFalse(output(session).contains("STALE_OUTPUT_MUST_BE_IGNORED"))
        XCTAssertFalse(output(session).contains("STALE_INPUT"))
        XCTAssertEqual(try Data(contentsOf: disconnectFile), stopped)
        session.disconnect()
        try await eventually { !session.isRunning }
    }

    @MainActor private func output(_ session: TerminalSession) -> String {
        String(decoding: session.terminal.getTerminal().getBufferAsData(), as: UTF8.self).replacingOccurrences(of: "\0", with: "")
    }

    @MainActor
    func testLogIncludesFinalLargeOutputBeforeImmediateRemoteExit() async throws {
        try await checkFinalOutput(slowReader: false)
    }

    @MainActor
    func testSlowPTYReaderReceivesFinalOutputWithSFTPStillOpen() async throws {
        try await checkFinalOutput(slowReader: true)
    }

    @MainActor
    private func checkFinalOutput(slowReader: Bool) async throws {
        let fixture = try loopbackFixture(), root = try temporaryDirectory(), session = makeSession(fixture)
        session.start()
        defer { session.disconnect() }
        try await eventually { session.state == .connected && session.files.locationValidated }
        let file = root.appendingPathComponent("tail.log")
        try session.adapter.startLogging(to: file)
        let start = "printf 'TAIL_%s\\n' START"
        let endMarker = "printf '\\nTAIL_%s\\n' END"
        var sftp: SFTPClient?
        defer { sftp?.cancel() }
        if slowReader {
            // 文件面板列完目录就会释放通道，另保留一个已握手的子通道直到主会话结束。
            let client = try SFTPClient(profile: session.profile, controlPath: XCTUnwrap(session.controlPath))
            sftp = client
            _ = try await client.list(path: fixture.directory)
            // 整段暂停会反压到远端，导致 Shell 自己无法写完。只在前半段已交付后积压尾段。
            let marker = URL(fileURLWithPath: fixture.directory).appendingPathComponent("tail-written-\(UUID())")
            let half = "/usr/bin/awk 'BEGIN { for (i=0;i<524288;i++) printf \"x\" }'"
            session.terminal.send(txt: "stty -echo; \(start); \(half); read -r -t 10 || exit 1; \(half); \(endMarker); : > \(marker.lastPathComponent); exit\r")
            try await eventually {
                ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) >= 524_288
            }
            session.adapter.outputQueue.suspend()
            defer { session.adapter.outputQueue.resume() }
            session.terminal.send(txt: "\r")
            try await eventually { FileManager.default.fileExists(atPath: marker.path) }
        } else {
            session.terminal.send(txt: "\(start); /usr/bin/awk 'BEGIN { for (i=0;i<1048576;i++) printf \"x\" }'; \(endMarker); exit\r")
        }
        try await eventually { !session.isRunning }
        XCTAssertEqual(session.state, .disconnected, session.statusText)
        // 会话结束时必须已经交付最后的字节，此后反复扫描整段回滚也不会出现新输出。
        let screen = output(session)
        XCTAssertTrue(screen.contains("TAIL_END"), "终端缺少尾部标记，退出状态 \(session.statusText)")
        XCTAssertNil(session.adapter.logURL)
        XCTAssertNil(session.adapter.logError)
        let log = try String(contentsOf: file, encoding: .utf8)
        let begin = try XCTUnwrap(log.range(of: "TAIL_START\r\n"))
        let end = try XCTUnwrap(log.range(of: "TAIL_END\r\n"), "日志字节 \(log.utf8.count)，终端字节 \(screen.utf8.count)")
        XCTAssertEqual(log[begin.upperBound..<end.lowerBound].utf8.count, 1_048_578)
    }

    @MainActor
    func testMissingPTYEOFStopsWithExplicitIncompleteOutputError() async throws {
        // DispatchIO 的异常结束不保证把 childfd 置 -1；只替换这个外部边界，进程仍真实启动并退出。
        let session = TerminalSession(profile: .init(name: "隔离退出", host: "example.invalid"), outputHasEnded: { _ in false },
                                      environment: makeTestEnvironment(), argumentBuilder: { _, _ in ["-V"] })
        session.start()
        defer { session.disconnect() }
        try await eventually { session.state == .disconnecting }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        session.runtime.dataReceived(slice: Array("仍在排空的输出\n".utf8)[...])
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertTrue(session.isRunning, "新字节必须延后空闲截止，不能按总时长截断输出")
        try await eventually { !session.isRunning }
        XCTAssertEqual(session.state, .failed)
        XCTAssertTrue(session.statusText.contains("末尾输出"))
        XCTAssertNil(session.runtime.process)
    }
}
