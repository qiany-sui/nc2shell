import AppKit
import Combine
import Nc2ShellCore

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published private(set) var sessions: [TerminalSession] = []
    @Published private(set) var workspaces: [TerminalWorkspace] = [] {
        didSet { synchronizeSplitPanels() }
    }
    @Published private(set) var selectedWorkspaceID: UUID? {
        didSet {
            synchronizeSplitPanels()
            if let selectedWorkspaceID, selectedWorkspaceID != oldValue {
                recentWorkspaceIDs.removeAll { $0 == selectedWorkspaceID }
                recentWorkspaceIDs.append(selectedWorkspaceID)
            }
        }
    }
    @Published var sidebarVisible = true { didSet { savePanelVisibility() } }
    @Published var filesVisible = true { didSet { savePanelVisibility() } }
    @Published private var savedSidebarWidth: CGFloat = 280
    @Published private var savedFilePanelWidth: CGFloat = 350
    @Published private var savedTransferDrawerHeight: CGFloat = 220
    var sidebarWidth: CGFloat {
        get { savedSidebarWidth }
        set {
            let width = Self.clampedDimension(newValue, in: Self.sidebarWidthLimits, fallback: savedSidebarWidth)
            guard width != savedSidebarWidth else { return }
            savedSidebarWidth = width
            workspaceDefaults?.set(Double(width), forKey: WorkspaceDefaultsKey.sidebarWidth)
        }
    }
    var filePanelWidth: CGFloat {
        get { savedFilePanelWidth }
        set {
            let width = Self.clampedDimension(newValue, in: Self.filePanelWidthLimits, fallback: savedFilePanelWidth)
            guard width != savedFilePanelWidth else { return }
            savedFilePanelWidth = width
            workspaceDefaults?.set(Double(width), forKey: WorkspaceDefaultsKey.filePanelWidth)
        }
    }
    var transferDrawerHeight: CGFloat {
        get { savedTransferDrawerHeight }
        set {
            let height = Self.clampedDimension(newValue, in: Self.transferDrawerHeightLimits, fallback: savedTransferDrawerHeight)
            guard height != savedTransferDrawerHeight else { return }
            savedTransferDrawerHeight = height
            workspaceDefaults?.set(Double(height), forKey: WorkspaceDefaultsKey.transferDrawerHeight)
        }
    }
    private var closingIDs: Set<UUID> = []
    private var recentWorkspaceIDs: [UUID] = []
    private var panelsBeforeColumnSplit: (sidebar: Bool, files: Bool)?
    private var sessionObservers: [UUID: AnyCancellable] = [:]
    private let workspaceDefaults: UserDefaults?
    var onSessionEnded: (() -> Void)?

    static let sidebarWidthLimits: ClosedRange<CGFloat> = 260...340
    static let filePanelWidthLimits: ClosedRange<CGFloat> = 300...550
    static let transferDrawerHeightLimits: ClosedRange<CGFloat> = 140...460

    private enum WorkspaceDefaultsKey {
        static let sidebarVisible = "workspace.sidebarVisible"
        static let filesVisible = "workspace.filesVisible"
        static let sidebarWidth = "workspace.sidebarWidth"
        static let filePanelWidth = "workspace.filePanelWidth"
        static let transferDrawerHeight = "workspace.transferDrawerHeight"
    }

    init(defaults workspaceDefaults: UserDefaults?) {
        self.workspaceDefaults = workspaceDefaults
        if let workspaceDefaults {
            _sidebarVisible = Published(initialValue: workspaceDefaults.object(forKey: WorkspaceDefaultsKey.sidebarVisible) as? Bool ?? true)
            _filesVisible = Published(initialValue: workspaceDefaults.object(forKey: WorkspaceDefaultsKey.filesVisible) as? Bool ?? true)
            savedSidebarWidth = Self.clampedDimension((workspaceDefaults.object(forKey: WorkspaceDefaultsKey.sidebarWidth) as? NSNumber)
                .map { CGFloat($0.doubleValue) } ?? 280, in: Self.sidebarWidthLimits, fallback: 280)
            savedFilePanelWidth = Self.clampedDimension((workspaceDefaults.object(forKey: WorkspaceDefaultsKey.filePanelWidth) as? NSNumber)
                .map { CGFloat($0.doubleValue) } ?? 350, in: Self.filePanelWidthLimits, fallback: 350)
            savedTransferDrawerHeight = Self.clampedDimension((workspaceDefaults.object(forKey: WorkspaceDefaultsKey.transferDrawerHeight) as? NSNumber)
                .map { CGFloat($0.doubleValue) } ?? 220, in: Self.transferDrawerHeightLimits, fallback: 220)
        }
    }

    var selectedWorkspace: TerminalWorkspace? { workspaces.first { $0.id == selectedWorkspaceID } }
    var selectedSession: TerminalSession? { session(selectedWorkspace?.focusedSessionID) }
    var hasRunningSessions: Bool { sessions.contains { $0.isRunning } }

    func open(_ session: TerminalSession) {
        register(session)
        let profile = session.profile
        let number = (workspaces.filter { self.session($0.primarySessionID)?.profile.name == profile.name }.map(\.tabNumber).max() ?? 0) + 1
        let workspace = TerminalWorkspace(sessionID: session.id, tabNumber: number)
        workspaces.append(workspace)
        selectedWorkspaceID = workspace.id
    }

    private func register(_ session: TerminalSession) {
        session.onEnded = { [weak self, weak session] in
            guard let self, let session else { return }
            if self.closingIDs.remove(session.id) != nil { self.removeSession(session.id) }
            self.onSessionEnded?()
        }
        sessions.append(session)
        // 标签和菜单只依赖连接状态与日志开关，输出、查找和目录变化由各窗格单独观察。
        sessionObservers[session.id] = session.runtime.$state.map { _ in () }
            .merge(with: session.adapter.$logURL.map { _ in () }).dropFirst(2)
            .sink { [weak self] in self?.objectWillChange.send() }
    }

    func workspaceTitle(_ workspace: TerminalWorkspace) -> String {
        guard let name = session(workspace.primarySessionID)?.profile.name else { return "会话" }
        let duplicated = workspaces.contains { $0.id != workspace.id && session($0.primarySessionID)?.profile.name == name }
        return duplicated || workspace.tabNumber > 1 ? "\(name) · \(workspace.tabNumber)" : name
    }

    func session(_ id: UUID?) -> TerminalSession? { sessions.first { $0.id == id } }

    func selectWorkspace(_ id: UUID) {
        guard workspaces.contains(where: { $0.id == id }) else { return }
        selectedWorkspaceID = id
        focusTerminal()
    }

    func workspaces(for profile: ConnectionProfile) -> [TerminalWorkspace] {
        workspaces.filter { session($0.primarySessionID)?.profile.id == profile.id }
    }

    func mostRecentOrNext(for profile: ConnectionProfile) -> UUID? {
        let matches = workspaces(for: profile).map(\.id)
        guard let last = matches.last else { return nil }
        let target: UUID
        if let selectedWorkspaceID, let index = matches.firstIndex(of: selectedWorkspaceID) {
            target = matches[(index + 1) % matches.count]
        } else {
            target = recentWorkspaceIDs.last(where: { matches.contains($0) }) ?? last
        }
        return target
    }

    func focus(_ id: UUID, requestResponder: Bool = true) {
        guard let index = workspaces.firstIndex(where: { $0.sessionIDs.contains(id) }) else { return }
        if workspaces[index].focusedSessionID != id { workspaces[index].focusedSessionID = id }
        if selectedWorkspaceID != workspaces[index].id { selectedWorkspaceID = workspaces[index].id }
        if requestResponder { focusTerminal() }
    }

    func focusNextPane() {
        guard let workspace = selectedWorkspace, let other = workspace.sessionIDs.first(where: { $0 != workspace.focusedSessionID }) else { return }
        focus(other)
    }

    private func focusTerminal() {
        guard let terminal = selectedSession?.terminal else { return }
        terminal.window?.makeFirstResponder(terminal)
    }

    @discardableResult
    func split(_ axis: TerminalSplitAxis, makeSession: (ConnectionProfile) -> TerminalSession) -> TerminalSession? {
        guard let workspace = selectedWorkspace, let selected = selectedSession,
              let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return nil }
        workspaces[index].axis = axis
        if let other = workspace.secondarySessionID { return session(other) }
        let additional = makeSession(selected.profile)
        register(additional)
        workspaces[index].secondarySessionID = additional.id
        workspaces[index].focusedSessionID = additional.id
        additional.start()
        return additional
    }

    func resizeSplit(_ workspaceID: UUID, fraction: Double) {
        guard fraction.isFinite, let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        workspaces[index].splitFraction = min(1, max(0, fraction))
    }

    private func synchronizeSplitPanels() {
        if selectedWorkspace?.axis == .columns, selectedWorkspace?.secondarySessionID != nil {
            // 仅在进入左右分屏时收起；之后允许用户手动展开，不因焦点或比例变化再次隐藏。
            if panelsBeforeColumnSplit == nil {
                panelsBeforeColumnSplit = (sidebarVisible, filesVisible)
                sidebarVisible = false
                filesVisible = false
            }
        } else if let previous = panelsBeforeColumnSplit {
            sidebarVisible = previous.sidebar
            filesVisible = previous.files
            panelsBeforeColumnSplit = nil
        }
    }

    private func savePanelVisibility() {
        // 左右分屏临时收起或展开面板，不覆盖用户在普通布局的选择。
        guard panelsBeforeColumnSplit == nil else { return }
        workspaceDefaults?.set(sidebarVisible, forKey: WorkspaceDefaultsKey.sidebarVisible)
        workspaceDefaults?.set(filesVisible, forKey: WorkspaceDefaultsKey.filesVisible)
    }

    private static func clampedDimension(_ value: CGFloat, in limits: ClosedRange<CGFloat>, fallback: CGFloat) -> CGFloat {
        guard value.isFinite else { return fallback }
        return min(limits.upperBound, max(limits.lowerBound, value))
    }

    func closeConfirmed(_ session: TerminalSession) {
        session.adapter.stopLogging()
        if session.isRunning { closingIDs.insert(session.id); session.disconnect() }
        else { removeSession(session.id) }
    }

    private func removeSession(_ id: UUID) {
        sessions.removeAll { $0.id == id }
        sessionObservers.removeValue(forKey: id)
        if let index = workspaces.firstIndex(where: { $0.sessionIDs.contains(id) }) {
            let remaining = workspaces[index].sessionIDs.filter { $0 != id }
            if let survivor = remaining.first {
                workspaces[index].primarySessionID = survivor
                workspaces[index].secondarySessionID = nil
                workspaces[index].focusedSessionID = survivor
            } else {
                let removed = workspaces.remove(at: index)
                recentWorkspaceIDs.removeAll { $0 == removed.id }
                if selectedWorkspaceID == removed.id { selectedWorkspaceID = workspaces.last?.id }
            }
        }
    }
}
