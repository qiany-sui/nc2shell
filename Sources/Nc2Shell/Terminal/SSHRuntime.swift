import AppKit
import Combine
import SwiftTerm
import Nc2ShellCore

@MainActor
final class SSHRuntime: ObservableObject {
    enum State { case idle, connecting, connected, reconnecting, disconnecting, disconnected, failed }

    let profile: ConnectionProfile
    let adapter: TerminalAdapter
    private let follower: DirectoryFollower
    @Published private(set) var state: State = .idle
    @Published private(set) var statusText = "尚未连接"
    var onEnded: (() -> Void)?
    private(set) var process: LocalProcess?
    private var controlDirectory: URL?
    private var connectionTimer: Timer?
    private var terminationTimer: Timer?
    private var finishingTermination: Task<Void, Never>?
    private var startupDiagnostic = SSHStartupDiagnostic()
    private var processDelegate: SessionProcessDelegate?
    private var lastOutputAt = ProcessInfo.processInfo.systemUptime
    private var processExitReceived = false
    private let outputHasEnded: (LocalProcess) -> Bool
    private let localNetworkDenied: (String, Int) async -> Bool
    private let argumentBuilder: (ConnectionProfile, String) throws -> [String]
    private let askpassExecutable: URL
    var authentication: AccountAuthentication
    private var passwordBroker: SSHPasswordBroker?
    private var usingProvidedPassword = false
    private var requestedRememberedPassword = true
    private var authenticatedProcess = false
    private var automaticReconnectUsed = false
    private var reconnectTimer: Timer?
    private var reconnectPreflight: SSHReconnectPreflight?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectGeneration = UUID()

    var isRunning: Bool { state == .connecting || state == .connected || state == .reconnecting || state == .disconnecting }
    var controlPath: String? { controlDirectory?.appendingPathComponent("s").path }

    init(profile: ConnectionProfile, authentication: AccountAuthentication, adapter: TerminalAdapter,
         follower: DirectoryFollower, outputHasEnded: @escaping (LocalProcess) -> Bool,
         askpassExecutable: URL?, localNetworkDenied: @escaping (String, Int) async -> Bool,
         argumentBuilder: @escaping (ConnectionProfile, String) throws -> [String]) {
        self.profile = profile
        self.authentication = authentication
        self.adapter = adapter
        self.follower = follower
        self.argumentBuilder = argumentBuilder
        self.outputHasEnded = outputHasEnded
        self.localNetworkDenied = localNetworkDenied
        self.askpassExecutable = askpassExecutable ?? Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    }

    func start(useRememberedPassword: Bool = true) {
        guard !isRunning else { return }
        reconnectTimer?.invalidate(); reconnectTimer = nil; reconnectGeneration = UUID()
        automaticReconnectUsed = false
        requestedRememberedPassword = useRememberedPassword
        startConnection()
    }

    private func startConnection(restoring view: SessionTerminalView? = nil) {
        guard !isRunning else { return }
        let automatic = view != nil
        adapter.stopLogging()
        authenticatedProcess = false
        do {
            let profile = try profile.validated()
            if !profile.identityFile.isEmpty {
                let path = (profile.identityFile as NSString).expandingTildeInPath
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                      !isDirectory.boolValue, FileManager.default.isReadableFile(atPath: path) else {
                    throw ProfileError("无法读取私钥文件，请检查路径。")
                }
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nc2-\(UUID().uuidString.prefix(12))")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            controlDirectory = directory
            follower.prepare()
            let controlPath = directory.appendingPathComponent("s").path
            // 初始化属于 SSH 的远端启动命令，不向密码提示或交互 Shell 投递输入。
            let source: PasswordSource = requestedRememberedPassword ? authentication.source : .manual
            usingProvidedPassword = source.isAutomatic
            let arguments = try SSHCommand.sessionArguments(profile: profile, controlPath: controlPath,
                                                             automatic: automatic, usingPassword: usingProvidedPassword,
                                                             builder: argumentBuilder) + [ShellIntegration.bootstrapCommand(token: follower.directoryToken)]
            if usingProvidedPassword {
                passwordBroker = try SSHPasswordBroker(directory: directory, profile: profile, executable: askpassExecutable,
                                                       source: source, allowsInteractivePrompts: !automatic)
            }
            adapter.reset(restoring: view)
            let delegate = SessionProcessDelegate(owner: self)
            let child = LocalProcess(delegate: delegate, dispatchQueue: adapter.outputQueue)
            delegate.process = child
            processDelegate = delegate
            process = child
            processExitReceived = false
            state = .connecting
            statusText = automatic ? "正在自动重连 · 本次最多尝试一次" : "连接中 · 请留意终端中的登录提示"
            var environment = ProcessInfo.processInfo.environment
            environment["TERM"] = "xterm-256color"
            environment["COLORTERM"] = "truecolor"
            if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
            environment.removeValue(forKey: SSHAskpass.environmentKey)
            if let passwordBroker {
                environment["SSH_ASKPASS"] = passwordBroker.executable
                environment["SSH_ASKPASS_REQUIRE"] = "force"
                environment[SSHAskpass.environmentKey] = passwordBroker.socketPath
            } else if automatic {
                // SSH 子进程也继承拒绝提示的助手，不能回退到当前 PTY 等待认证。
                environment["SSH_ASKPASS"] = "/usr/bin/false"
                environment["SSH_ASKPASS_REQUIRE"] = "force"
            } else if !requestedRememberedPassword {
                environment["SSH_ASKPASS_REQUIRE"] = "never"
            }
            child.startProcess(executable: SSHCommand.executable, args: arguments, environment: environment.map { "\($0.key)=\($0.value)" })
            guard child.running else { throw ProfileError("无法启动 SSH 终端进程。") }
            passwordBroker?.start(sshPID: child.shellPid)
            // socket 只在 SSH 完成认证后建立，不能把进程启动当成连接成功。
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.state == .connecting, self.controlPath == controlPath else { return }
                    if FileManager.default.fileExists(atPath: controlPath) {
                        self.authenticatedProcess = true
                        self.startupDiagnostic = SSHStartupDiagnostic()
                        self.state = .connected
                        self.statusText = "已连接"
                        self.passwordBroker?.stop()
                        self.passwordBroker = nil
                        self.follower.connect(controlPath: controlPath)
                        self.connectionTimer?.invalidate()
                        self.connectionTimer = nil
                    }
                }
            }
            connectionTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } catch {
            state = .failed
            statusText = error.localizedDescription
            cleanup()
            if automatic { onEnded?() }
        }
    }

    func disconnect() {
        // 等待日志落盘或路径检查时子进程已回收，不中止日志写入或再次操作旧 PID。
        if let finishingTermination { finishingTermination.cancel(); return }
        adapter.stopLogging()
        if state == .reconnecting {
            reconnectTimer?.invalidate(); reconnectTimer = nil; reconnectGeneration = UUID()
            reconnectPreflight?.cancel(); reconnectPreflight = nil
            reconnectTask?.cancel(); reconnectTask = nil
            state = .disconnected; statusText = "已取消自动重连"
            cleanup(); onEnded?()
            return
        }
        if state == .disconnecting, processExitReceived, let process {
            finishTermination(process, exitCode: nil, requested: true)
            return
        }
        guard isRunning, state != .disconnecting, let process else { return }
        state = .disconnecting
        passwordBroker?.stop()
        passwordBroker = nil
        follower.disconnect()
        statusText = "正在断开…"
        connectionTimer?.invalidate()
        connectionTimer = nil
        let pid = process.shellPid
        guard pid > 0 else { return }
        // 保留 SwiftTerm 的退出监视器，让它回收子进程，避免 terminate() 提前取消监视导致僵尸进程。
        kill(pid, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak process] in
            guard let self, let process, self.process === process, process.running else { return }
            kill(pid, SIGKILL)
        }
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        // 延后一轮，避免在 SwiftTerm 尚未结束旧进程清理时启动新会话。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.process === source, !self.processExitReceived else { return }
            self.processExitReceived = true
            let requested = self.state == .disconnecting
            self.state = .disconnecting
            self.statusText = "正在接收会话末尾输出…"
            self.connectionTimer?.invalidate()
            self.connectionTimer = nil
            self.lastOutputAt = ProcessInfo.processInfo.systemUptime
            if requested || self.outputHasEnded(source) {
                self.finishTermination(source, exitCode: exitCode, requested: requested)
            } else {
                let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self, weak source] _ in
                    MainActor.assumeIsolated {
                        guard let self, let source, self.process === source else { return }
                        if self.outputHasEnded(source) {
                            self.finishTermination(source, exitCode: exitCode, requested: requested)
                        } else if self.adapter.isOutputSuspended {
                            self.lastOutputAt = ProcessInfo.processInfo.systemUptime
                        } else if ProcessInfo.processInfo.systemUptime - self.lastOutputAt >= 5 {
                            self.finishTermination(source, exitCode: exitCode, requested: requested, incompleteOutput: true)
                        }
                    }
                }
                self.terminationTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }
    }

    private func finishTermination(_ source: LocalProcess, exitCode: Int32?, requested: Bool, incompleteOutput: Bool = false) {
        guard process === source, finishingTermination == nil else { return }
        if incompleteOutput { adapter.reportIncompleteOutput() }
        let startupFailed = !authenticatedProcess && !requested && !incompleteOutput && Self.normalExitCode(exitCode) == 255
        let diagnosis = startupFailed ? startupDiagnostic.failure(for: profile) : nil
        startupDiagnostic = SSHStartupDiagnostic()
        // 先断开委托，迟到回调不能进入重连后的终端；释放 IO 时绝不再次 kill 已回收的 PID。
        processDelegate = nil
        if requested || incompleteOutput { process = nil }
        cleanup()
        let drain = adapter.pendingLogClose
        if drain != nil || diagnosis?.checkPath == true {
            statusText = drain != nil ? "正在完成日志写入…" : "正在检查网络访问…"
            finishingTermination = Task { [weak self, profile, localNetworkDenied] in
                await drain?.value
                var failure = diagnosis?.issue
                if diagnosis?.checkPath == true, !Task.isCancelled, await localNetworkDenied(profile.host, profile.port) {
                    failure = .localNetworkDenied
                }
                guard let self else { return }
                self.finishingTermination = nil
                self.publishTermination(exitCode, requested: requested || Task.isCancelled, incompleteOutput: incompleteOutput, failure: failure)
            }
        } else {
            publishTermination(exitCode, requested: requested, incompleteOutput: incompleteOutput, failure: diagnosis?.issue)
        }
    }

    private func publishTermination(_ exitCode: Int32?, requested: Bool, incompleteOutput: Bool, failure: SSHConnectionFailure?) {
        let shouldReconnect = profile.autoReconnect && authenticatedProcess && !automaticReconnectUsed
            && !requested && !incompleteOutput && Self.normalExitCode(exitCode) == 255
        state = !incompleteOutput && (requested || exitCode == 0) ? .disconnected : .failed
        if incompleteOutput {
            statusText = "连接已结束，但末尾输出未能确认完整"
        } else if state == .disconnected {
            statusText = "已断开"
        } else {
            statusText = failure?.message ?? "连接结束 · 请查看终端中的错误提示"
            if failure == .authentication, usingProvidedPassword {
                statusText += "预填密码最多尝试一次，可更新密码或手动认证重连。"
            }
        }
        if shouldReconnect {
            automaticReconnectUsed = true
            state = .reconnecting
            statusText = "3 秒后尝试自动重连 · 本次最多一次"
            let generation = UUID(); reconnectGeneration = generation
            let timer = Timer(timeInterval: 3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.state == .reconnecting, self.reconnectGeneration == generation else { return }
                    self.reconnectTimer = nil
                    self.checkAutomaticReconnect(generation: generation)
                }
            }
            reconnectTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            return
        }
        onEnded?()
    }

    static func normalExitCode(_ status: Int32?) -> Int32? {
        // SwiftTerm 1.18 传递 waitpid 原始状态；信号/停止/未知状态不能当作 SSH 退出码。
        guard let status, (0...0xffff).contains(status), status & 0xff == 0 else { return nil }
        return (status >> 8) & 0xff
    }

    private func checkAutomaticReconnect(generation: UUID) {
        let check = SSHReconnectPreflight()
        reconnectPreflight = check
        statusText = "正在检查自动重连配置…"
        reconnectTask = Task {
            defer { if reconnectGeneration == generation { reconnectTask = nil } }
            do {
                let arguments = try SSHCommand.sessionArguments(profile: profile, controlPath: "/tmp/nc2-configuration-check",
                                                                 automatic: true, usingPassword: requestedRememberedPassword && authentication.source.isAutomatic,
                                                                 builder: argumentBuilder)
                let host = try await check.run(arguments: arguments)
                guard state == .reconnecting, reconnectGeneration == generation else { return }
                reconnectPreflight = nil
                // 只检查已排除代理和 Match 的有效目标，授权后由用户手动重新连接。
                if await localNetworkDenied(host, profile.port) {
                    throw ProfileError(SSHConnectionFailure.localNetworkDenied.message)
                }
                guard state == .reconnecting, reconnectGeneration == generation else { return }
                statusText = "正在恢复终端历史…"
                let restored = try await adapter.prepareReconnect()
                guard state == .reconnecting, reconnectGeneration == generation else { return }
                state = .disconnected
                startConnection(restoring: restored)
            } catch {
                guard state == .reconnecting, reconnectGeneration == generation else { return }
                reconnectPreflight = nil
                state = .failed; statusText = error.localizedDescription
                onEnded?()
            }
        }
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        lastOutputAt = ProcessInfo.processInfo.systemUptime
        if !authenticatedProcess { startupDiagnostic.append(slice) }
        adapter.receive(slice)
    }

    func resize(to size: winsize) {
        guard let process, process.running else { return }
        var size = size
        _ = ioctl(process.childfd, TIOCSWINSZ, &size)
    }

    func send(_ data: ArraySlice<UInt8>) {
        guard let process, process.running else { return }
        process.send(data: data)
    }

    private func cleanup() {
        passwordBroker?.stop()
        passwordBroker = nil
        adapter.stopLogging()
        processDelegate = nil
        terminationTimer?.invalidate()
        terminationTimer = nil
        follower.disconnect()
        connectionTimer?.invalidate()
        connectionTimer = nil
        if let directory = controlDirectory { try? FileManager.default.removeItem(at: directory) }
        controlDirectory = nil
    }

    deinit {
        passwordBroker?.stop()
        connectionTimer?.invalidate()
        terminationTimer?.invalidate()
        reconnectTimer?.invalidate()
        reconnectPreflight?.cancel()
        reconnectTask?.cancel()
        if let process, process.running, process.shellPid > 0 {
            let pid = process.shellPid
            kill(pid, SIGTERM)
            DispatchQueue.global().async { var status: Int32 = 0; waitpid(pid, &status, 0) }
        }
        if let directory = controlDirectory { try? FileManager.default.removeItem(at: directory) }
    }
}

@MainActor
final class SessionProcessDelegate: @preconcurrency LocalProcessDelegate {
    private weak var owner: SSHRuntime?
    weak var process: LocalProcess?

    init(owner: SSHRuntime) { self.owner = owner }

    func dataReceived(slice: ArraySlice<UInt8>) {
        guard let owner, let process, owner.process === process else { return }
        owner.dataReceived(slice: slice)
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) { owner?.processTerminated(source, exitCode: exitCode) }
    func getWindowSize() -> winsize { owner?.adapter.getWindowSize() ?? winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0) }
}
