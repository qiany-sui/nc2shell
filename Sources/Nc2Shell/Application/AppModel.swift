import AppKit
import Combine
import SwiftUI
import Nc2ShellCore

@MainActor
final class AppModel: ObservableObject {
    private let connections: ConnectionService
    @Published private(set) var isSavingConfiguration = false
    private var connectingAfterSave: UUID?
    var profiles: [ConnectionProfile] { connections.profiles }
    var storageError: String? { connections.storageError }
    var pendingCredentials: [ConnectionAccount] { connections.pending }
    let workspace: WorkspaceModel
    let lifecycle: AppLifecycle
    var sessions: [TerminalSession] { workspace.sessions }
    var selectedSession: TerminalSession? { workspace.selectedSession }
    var selectedWorkspace: TerminalWorkspace? { workspace.selectedWorkspace }
    var workspaces: [TerminalWorkspace] { workspace.workspaces }
    var sidebarVisible: Bool {
        get { workspace.sidebarVisible }
        set { workspace.sidebarVisible = newValue }
    }
    var filesVisible: Bool {
        get { workspace.filesVisible }
        set { workspace.filesVisible = newValue }
    }
    var sidebarWidth: CGFloat {
        get { workspace.sidebarWidth }
        set { workspace.sidebarWidth = newValue }
    }
    var filePanelWidth: CGFloat {
        get { workspace.filePanelWidth }
        set { workspace.filePanelWidth = newValue }
    }
    var transferDrawerHeight: CGFloat {
        get { workspace.transferDrawerHeight }
        set { workspace.transferDrawerHeight = newValue }
    }
    @Published private(set) var preferences = TerminalPreferences()
    @Published private(set) var settingsError: String?
    @Published var selectedProfileID: UUID?
    @Published var editor: ConnectionProfile?
    @Published var settingsPresented = false
    @Published var errorMessage: String?
    @Published var connectionQuery = ""
    private var observers: Set<AnyCancellable> = []
    private let settingsFile: ConfigurationFile<TerminalPreferences>
    private var settingsRevision: ConfigurationRevision?
    private let environment: SessionEnvironment
    var recovery: TransferRecoveryManager { environment.recovery }
    var transferSettings: TransferSettingsController { environment.transferSettings }
    typealias SessionFactory = @MainActor (ConnectionProfile, SessionEnvironment) -> TerminalSession
    private let sessionFactory: SessionFactory

    init(connectionSnapshot: ConnectionSnapshot, settings: LoadedConfiguration<TerminalPreferences>, environment: SessionEnvironment,
         workspaceDefaults: UserDefaults? = nil,
         sessionFactory: @escaping SessionFactory = { TerminalSession(profile: $0, environment: $1) }) {
        connections = ConnectionService(snapshot: connectionSnapshot, credentials: environment.credentials)
        settingsFile = settings.file
        self.environment = environment
        let workspace = WorkspaceModel(defaults: workspaceDefaults)
        self.workspace = workspace
        lifecycle = AppLifecycle(workspace: workspace, recovery: environment.recovery, reservations: .shared)
        self.sessionFactory = sessionFactory
        preferences = settings.value
        settingsRevision = settings.revision
        if let error = settings.error {
            settingsError = "读取终端设置失败，暂用默认值且不会覆盖原文件：\(error)\n\(settings.file.url.path)"
        }
        $isSavingConfiguration.combineLatest(environment.directoryBookmarks.$isSaving)
            .sink { [weak lifecycle] writing, bookmarking in lifecycle?.configurationActive = writing || bookmarking }
            .store(in: &observers)
        workspace.objectWillChange.merge(with: recovery.objectWillChange, connections.objectWillChange)
            .sink { [weak self] in self?.objectWillChange.send() }.store(in: &observers)
    }

    var selectedProfile: ConnectionProfile? { profiles.first { $0.id == selectedProfileID } }
    var workspaceProfile: ConnectionProfile? {
        guard let session = selectedSession else { return selectedProfile }
        return profiles.first { $0.id == session.profile.id }
    }
    var workspaceAddProfile: ConnectionProfile? { workspaceProfile ?? selectedSession?.profile }
    var workspaceAddTitle: String { workspaceAddProfile == nil ? "新建连接" : "新建会话" }

    var filteredProfiles: [ConnectionProfile] {
        let query = connectionQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return profiles }
        return profiles.filter { profile in
            [profile.name, profile.host, profile.username].contains { $0.localizedStandardContains(query) }
        }
    }

    func newConnection() {
        guard !settingsPresented, editor == nil, !isSavingConfiguration, storageError == nil else { return }
        editor = ConnectionProfile(name: "", host: "")
    }

    func showSettings() {
        guard editor == nil, !isSavingConfiguration else { return }
        settingsPresented = true
    }

    func hasTemporaryPassword(for profile: ConnectionProfile) -> Bool {
        environment.credentials.hasTemporaryPassword(for: profile)
    }

    func save(_ profile: ConnectionProfile, password: String? = nil, clearTemporaryPassword: Bool = false) async {
        do {
            try await saveConnection(profile, password: password, clearTemporaryPassword: clearTemporaryPassword, connectAfterSaving: false)
        } catch { errorMessage = error.localizedDescription }
    }

    func saveConnection(_ profile: ConnectionProfile, password: String?, clearTemporaryPassword: Bool,
                        connectAfterSaving: Bool) async throws {
        guard !connectAfterSaving || canConnect(profile) else {
            throw ProfileError("此连接正在连接或重连，仍可单独保存。")
        }
        try beginConfigurationChange()
        connectingAfterSave = connectAfterSaving ? profile.id : nil
        defer {
            connectingAfterSave = nil
            isSavingConfiguration = false
        }
        let profile = try await connections.save(profile, password: password, clearTemporary: clearTemporaryPassword)
        // 配置从 A 改到 B 后又改回 A 时，重新关联仍打开的原账户窗格。
        let authentication = environment.credentials.authentication(for: profile)
        for session in sessions where session.profile.account == profile.account {
            session.runtime.authentication = authentication
        }
        selectedProfileID = profile.id
        if editor?.id == profile.id { editor = nil }
        connectingAfterSave = nil
        if connectAfterSaving, !lifecycle.isTerminating { connect(profile) }
    }

    private func beginConfigurationChange() throws {
        guard !isSavingConfiguration, !lifecycle.isTerminating else { throw ProfileError("正在保存配置或退出，请稍候。") }
        isSavingConfiguration = true
    }

    func reloadConnections() async {
        guard editor == nil, !isSavingConfiguration, !lifecycle.isTerminating else { return }
        isSavingConfiguration = true
        defer { isSavingConfiguration = false }
        await connections.reload()
        if selectedProfile == nil { selectedProfileID = nil }
    }

    func confirmClearing(_ account: ConnectionAccount) {
        let profile = account.credentialProfile
        let alert = NSAlert()
        alert.messageText = "清除此账户的密码？"
        alert.informativeText = "\(profile.destination):\(profile.port)\n连接 ID：\(account.profileID)\n将移除这台 Mac 上此账户的钥匙串密码，之后需要时请手动输入。不会删除连接或私钥。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "取消")
        let clear = alert.addButton(withTitle: "清除密码")
        clear.hasDestructiveAction = true
        clear.keyEquivalent = ""
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task { await clearInterruptedCredential(account) }
    }

    func clearInterruptedCredential(_ account: ConnectionAccount) async {
        do {
            try beginConfigurationChange()
            defer { isSavingConfiguration = false }
            try await connections.clearInterrupted(account)
        } catch { errorMessage = error.localizedDescription }
    }

    func delete(_ profile: ConnectionProfile) {
        let alert = NSAlert()
        alert.messageText = "删除“\(profile.name)”？"
        alert.informativeText = "将删除保存的连接配置及其钥匙串密码，已打开的会话会继续运行。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "取消")
        let delete = alert.addButton(withTitle: "删除")
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task { await deleteConfirmed(profile) }
    }

    func deleteConfirmed(_ profile: ConnectionProfile) async {
        do {
            try beginConfigurationChange()
            defer { isSavingConfiguration = false }
            try await connections.delete(profile)
            if selectedProfileID == profile.id { selectedProfileID = nil }
        } catch { errorMessage = error.localizedDescription }
    }

    func pendingConnection(for id: UUID) -> TerminalSession? {
        sessions.last { $0.profile.id == id && ($0.state == .connecting || $0.state == .reconnecting) }
    }

    func canConnect(_ profile: ConnectionProfile) -> Bool {
        !lifecycle.isTerminating && connectingAfterSave != profile.id && pendingConnection(for: profile.id) == nil
    }

    @discardableResult
    func connect(_ profile: ConnectionProfile) -> TerminalSession? {
        // 菜单打开后或连点期间状态可能变化，创建窗格之前再按配置 ID 检查。
        guard canConnect(profile) else { return nil }
        let session = makeSession(profile)
        workspace.open(session)
        selectedProfileID = profile.id
        session.start()
        return session
    }

    func reconnect(_ session: TerminalSession, useRememberedPassword: Bool = true) {
        guard workspace.session(session.id) === session, !session.isRunning, canConnect(session.profile) else { return }
        session.start(useRememberedPassword: useRememberedPassword)
    }

    private func makeSession(_ profile: ConnectionProfile) -> TerminalSession {
        let session = sessionFactory(profile, environment)
        session.adapter.applyPreferences(preferences)
        return session
    }

    func selectExistingWorkspace(for profile: ConnectionProfile) {
        guard let target = workspace.mostRecentOrNext(for: profile) else { return }
        selectedProfileID = profile.id
        workspace.selectWorkspace(target)
    }

    @discardableResult
    func split(_ axis: TerminalSplitAxis = .rows) -> TerminalSession? {
        guard !lifecycle.isTerminating else { return nil }
        return workspace.split(axis, makeSession: makeSession)
    }

    func saveSettings(terminal: TerminalPreferences, transfer: TransferPreferences) async throws {
        try beginConfigurationChange()
        defer { isSavingConfiguration = false }
        let terminal = try terminal.validated()
        let transfer = try transfer.validated()
        guard let settingsRevision, let transferRevision = transferSettings.revision else {
            throw ProfileError(settingsError ?? transferSettings.error ?? "请先检查设置文件。")
        }
        let revisions: (ConfigurationRevision, ConfigurationRevision)
        do {
            revisions = try await ConfigurationIO.perform { [settingsFile, transferFile = transferSettings.file] in
                try transferRevision.requireUnchanged()
                let saved = try settingsFile.save(terminal, replacing: settingsRevision)
                do { return (saved, try transferFile.save(transfer, replacing: transferRevision)) }
                catch {
                    let saveError = error
                    // 仅回退自己的写入，保留其他实例在此期间提交的更新。
                    do { try settingsRevision.restore(replacing: saved) }
                    catch {
                        throw SettingsRollbackFailure(message: "\(saveError.localizedDescription)\n终端设置未能恢复，请检查设置文件后重启应用：\(settingsFile.url.path)\n\(error.localizedDescription)")
                    }
                    throw saveError
                }
            }
        } catch let failure as SettingsRollbackFailure {
            settingsError = failure.message
            self.settingsRevision = nil
            throw ProfileError(failure.message)
        }
        self.settingsRevision = revisions.0
        preferences = terminal
        sessions.forEach { $0.adapter.applyPreferences(terminal) }
        transferSettings.applyPreferences(transfer, revision: revisions.1)
    }

    private struct SettingsRollbackFailure: Error { let message: String }

    func perform(_ action: TerminalAction) {
        switch action {
        case .newConnection: newConnection()
        case .connect: if let profile = selectedProfile { connect(profile) }
        case .splitColumns: split(.columns)
        case .splitRows: split(.rows)
        case .nextPane: workspace.focusNextPane()
        case .find: selectedSession?.adapter.showFind()
        case .findNext: selectedSession?.adapter.showFind(.next)
        case .findPrevious: selectedSession?.adapter.showFind(.previous)
        case .increaseFont: selectedSession?.adapter.changeFontSize(by: 1)
        case .decreaseFont: selectedSession?.adapter.changeFontSize(by: -1)
        case .resetFont: selectedSession?.adapter.resetFontSize()
        case .toggleLog: selectedSession?.adapter.toggleLogging()
        case .closePane: if let session = selectedSession { close(session) }
        }
    }

    func canPerform(_ action: TerminalAction) -> Bool {
        guard !settingsPresented else { return false }
        switch action {
        case .newConnection: return storageError == nil && editor == nil && !isSavingConfiguration
        case .connect: return selectedProfile.map(canConnect) ?? false
        case .splitColumns, .splitRows: return selectedSession != nil && !lifecycle.isTerminating
        case .nextPane: return selectedWorkspace?.secondarySessionID != nil
        case .toggleLog: return selectedSession?.state == .connected
        default: return selectedSession != nil
        }
    }

    func closeWorkspace(_ workspace: TerminalWorkspace) {
        closeWorkspaces([workspace.id])
    }

    func closeOtherWorkspaces(keeping id: UUID) {
        // 菜单开启后标签可能已由退出回调移除，不能把剩下的标签误当成“其他标签”。
        guard workspaces.contains(where: { $0.id == id }) else { return }
        closeWorkspaces(workspaces.filter { $0.id != id }.map(\.id))
    }

    func closeWorkspaces(_ ids: [UUID], confirm: @MainActor (String, String, String) -> Bool = AppModel.confirm) {
        let tabs = workspaces.filter { ids.contains($0.id) }
        let targets = tabs.flatMap(\.sessionIDs).compactMap { workspace.session($0) }
        if targets.contains(where: { $0.isRunning }) {
            let title = tabs.count == 1 ? "关闭此标签的 \(targets.count) 个会话？" : "关闭 \(tabs.count) 个标签的 \(targets.count) 个会话？"
            guard confirm(title, "所有窗格的 SSH 连接将断开，远程任务可能中断。", "断开并关闭") else { return }
        }
        for target in targets where workspace.session(target.id) != nil { workspace.closeConfirmed(target) }
    }

    func close(_ session: TerminalSession) {
        if session.isRunning {
            guard Self.confirm(title: "关闭“\(session.profile.name)”？", detail: "SSH 连接将断开，前台运行的远程任务可能中断。", action: "断开并关闭") else { return }
        }
        workspace.closeConfirmed(session)
    }

    func closeConnections(_ profile: ConnectionProfile,
                          confirm: @MainActor (String, String, String) -> Bool = AppModel.confirm) {
        let targets = sessions.filter { $0.profile.id == profile.id }
        guard !targets.isEmpty else { return }
        if targets.contains(where: { $0.isRunning }) {
            guard confirm("关闭“\(profile.name)”的全部连接？",
                          "将关闭此配置的 \(targets.count) 个会话及对应标签/窗格。SSH 连接和文件传输将停止，前台远程任务可能中断；连接配置会保留，其他连接不受影响。",
                          "全部关闭") else { return }
        }
        // 确认前捕获具体会话；异步退出时沿用单窗格关闭的清理流程。
        targets.forEach(workspace.closeConfirmed)
    }

    func revealConfiguration() { NSWorkspace.shared.selectFile(connections.store.fileURL.path, inFileViewerRootedAtPath: "") }

    static func confirm(title: String, detail: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
