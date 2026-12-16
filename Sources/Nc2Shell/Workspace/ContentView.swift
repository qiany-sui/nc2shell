import SwiftUI
import AppKit
import Nc2ShellCore

struct ContentView: View {
    @ObservedObject var model: AppModel
    @StateObject private var transfers: TransferQueuePresentation
    @State private var showTransfers = false
    @FocusState private var connectionSearchFocused: Bool

    init(model: AppModel) {
        self.model = model
        _transfers = StateObject(wrappedValue: TransferQueuePresentation(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if model.sidebarVisible {
                    connectionSidebar.frame(width: model.sidebarWidth)
                    WorkspaceDivider(width: $model.sidebarWidth, limits: WorkspaceModel.sidebarWidthLimits, label: "调整连接栏宽度")
                }
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        workspaceHeader
                        Rectangle().fill(WorkspaceAppearance.line).frame(height: 1)
                        if let workspace = model.selectedWorkspace {
                            TerminalWorkspaceView(model: model, workspace: workspace, showFiles: $model.filesVisible,
                                                  showTransfers: { showTransfers = true }).id(workspace.id)
                        } else { welcome }
                        if showTransfers {
                            let splitRows = model.selectedWorkspace?.secondarySessionID != nil && model.selectedWorkspace?.axis == .rows
                            let showsFiles = model.selectedWorkspace != nil && model.filesVisible
                            let limits = TransferDrawerDivider.heightLimits(workspaceHeight: geometry.size.height,
                                                                            splitRows: splitRows, showsFiles: showsFiles)
                            let height = min(model.transferDrawerHeight, limits.upperBound)
                            TransferDrawerDivider(height: height, limits: limits) { resized in
                                // 窗口暂时较矮时，触到限位不等于改掉原来的偏好高度。
                                if resized != height { model.transferDrawerHeight = resized }
                            }
                            TransferQueueView(model: model, presentation: transfers, close: { showTransfers = false })
                                .frame(height: height)
                                .background(WorkspaceAppearance.panel)
                        }
                    }.frame(width: geometry.size.width, height: geometry.size.height)
                }.frame(minWidth: 580, maxWidth: .infinity)
            }
            Rectangle().fill(WorkspaceAppearance.line).frame(height: 1)
            HStack(spacing: 0) {
                if let session = model.selectedSession { WorkspaceStatus(session: session) }
                else {
                    Circle().fill(.gray).frame(width: 7, height: 7)
                    Text("尚未连接").padding(.leading, 9)
                }
                Spacer(minLength: 8)
                transferStatus
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")
                    .font(.system(size: 11)).foregroundStyle(WorkspaceAppearance.secondary)
            }.font(.system(size: 13)).foregroundStyle(WorkspaceAppearance.secondary)
                .padding(.horizontal, 18).frame(height: 42).background(WorkspaceAppearance.panel)
        }
        .background(Color(nsColor: WorkspaceAppearance.terminal))
        .background(WorkspaceWindowChrome())
        .foregroundStyle(WorkspaceAppearance.text).tint(WorkspaceAppearance.accent)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: model.sidebarVisible) { _, visible in
            if !visible, let session = model.selectedSession { model.workspace.focus(session.id) }
        }
        .sheet(item: $model.editor) { profile in
            ConnectionEditor(profile: profile, model: model)
        }
        .sheet(isPresented: $model.settingsPresented, onDismiss: {
            if let session = model.selectedSession { model.workspace.focus(session.id) }
        }) {
            WorkspaceSettingsView(model: model)
        }
        .alert("操作未完成", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("知道了", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .frame(minWidth: max(980, (model.sidebarVisible ? model.sidebarWidth : 0) + (model.selectedWorkspace?.secondarySessionID == nil ? 580 : (model.filesVisible ? 781 : 480))), minHeight: 600)
    }

    @ViewBuilder private var transferStatus: some View {
        let pending = Set(model.recovery.pendingRecords.map(\.id))
        if transfers.active.isEmpty {
            transferStatusButton(WorkspaceTransferStatus(items: transfers.entries.map(\.item), pendingRecoveryIDs: pending))
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                transferStatusButton(WorkspaceTransferStatus(items: transfers.entries.map(\.item),
                                                             pendingRecoveryIDs: pending, at: context.date))
            }
        }
    }

    @ViewBuilder private func transferStatusButton(_ status: WorkspaceTransferStatus) -> some View {
        if let text = status.label {
            Button { showTransfers.toggle() } label: {
                Label(text, systemImage: status.image)
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(WorkspaceAppearance.accent)
                    .padding(.horizontal, 9).frame(height: 28)
                    .background(WorkspaceAppearance.accent.opacity(0.11), in: Capsule())
                    .overlay(Capsule().stroke(WorkspaceAppearance.accent.opacity(0.36), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain).fixedSize()
            .buttonToolTip("传输管理").accessibilityLabel("传输管理").accessibilityValue(text)
        } else {
            Button { showTransfers.toggle() } label: { Image(systemName: "arrow.up.arrow.down") }
                .buttonStyle(WorkspaceIconButton())
                .buttonToolTip("传输管理").accessibilityLabel("传输管理")
        }
    }

    private var connectionSidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                WorkspaceTitlebarArea()
                    .overlay(alignment: .leading) {
                        Text("Nc2Shell").font(.system(size: 18, weight: .regular)).lineLimit(1).minimumScaleFactor(0.85)
                            .allowsHitTesting(false)
                    }
                Button { model.sidebarVisible = false } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(WorkspaceIconButton()).buttonToolTip("收拢连接栏").accessibilityLabel("收拢连接栏")
            }.padding(.leading, 96).padding(.trailing, 14).frame(height: WorkspaceAppearance.headerHeight)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceAppearance.secondary)
                TextField("搜索连接", text: $model.connectionQuery).textFieldStyle(.plain)
                    .focused($connectionSearchFocused)
                    .onExitCommand {
                        model.connectionQuery = ""
                        connectionSearchFocused = false
                        DispatchQueue.main.async {
                            if let session = model.selectedSession { model.workspace.focus(session.id) }
                        }
                    }
                    .accessibilityLabel("按名称、主机或用户名搜索连接")
                if !model.connectionQuery.isEmpty {
                    Button { model.connectionQuery = ""; connectionSearchFocused = true } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 14))
                            .foregroundStyle(WorkspaceAppearance.secondary)
                    }.buttonStyle(WorkspaceIconButton()).accessibilityLabel("清除连接搜索")
                }
            }.font(.system(size: 15)).padding(.leading, 12).padding(.trailing, 4).frame(height: 42)
                .background(WorkspaceAppearance.inputFill, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(connectionSearchFocused ? WorkspaceAppearance.accent.opacity(0.65) : WorkspaceAppearance.inputBorder))
                .padding(.horizontal, 14).padding(.top, 8)
            HStack {
                Text("连接").font(.system(size: 13)).foregroundStyle(WorkspaceAppearance.secondary)
                Spacer()
                if !model.connectionQuery.isEmpty {
                    Text("\(model.filteredProfiles.count) / \(model.profiles.count)")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(WorkspaceAppearance.secondary)
                }
            }.padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 10)
            List(selection: $model.selectedProfileID) {
                ForEach(model.filteredProfiles) { profile in
                    connectionRow(profile).tag(profile.id)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                        .contextMenu { connectionMenu(profile) }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
                .overlay(alignment: .top) {
                    if !model.connectionQuery.isEmpty, model.filteredProfiles.isEmpty, model.storageError == nil {
                        VStack(spacing: 12) {
                            Image(systemName: "magnifyingglass").font(.system(size: 24, weight: .light))
                            Text("未找到匹配连接").font(.system(size: 14))
                            Button("清除搜索") { model.connectionQuery = ""; connectionSearchFocused = true }
                                .buttonStyle(.plain).foregroundStyle(WorkspaceAppearance.accent)
                        }.foregroundStyle(WorkspaceAppearance.secondary).padding(.top, 30)
                    }
                }
            if let error = model.storageError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error).font(.caption).foregroundStyle(.red)
                    HStack {
                        Button("重新载入") { Task { await model.reloadConnections() } }.disabled(model.isSavingConfiguration)
                        Button("查看配置文件") { model.revealConfiguration() }
                    }
                }.padding(12)
            } else if !model.pendingCredentials.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("上次保存未完成，以下账户已暂停自动填入。可手动登录，或重新输入并记住密码。")
                        .foregroundStyle(.orange)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(model.pendingCredentials, id: \.self) { account in
                                let profile = model.profiles.first { $0.account == account }
                                Text(verbatim: "\(profile?.name ?? "未关联连接") · \(account.credentialProfile.destination):\(account.port)")
                                    .textSelection(.enabled)
                                HStack {
                                    if var profile {
                                        Button("重新输入…") {
                                            profile.rememberPassword = true
                                            model.editor = profile
                                        }
                                    }
                                    Button("清除…") { model.confirmClearing(account) }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 120)
                }.font(.caption).padding(12).disabled(model.isSavingConfiguration)
            }
            Rectangle().fill(WorkspaceAppearance.line).frame(height: 1)
            HStack {
                Button(action: model.newConnection) { Label("新建连接", systemImage: "plus").font(.system(size: 15)) }
                    .buttonStyle(.plain).disabled(!model.canPerform(.newConnection))
                Spacer()
                Button(action: model.showSettings) { Image(systemName: "gearshape") }
                    .buttonStyle(WorkspaceIconButton()).buttonToolTip("设置")
                    .accessibilityLabel("设置")
            }.padding(.horizontal, 18).frame(height: 58)
        }.background(WorkspaceAppearance.sidebar)
    }

    private func connectionRow(_ profile: ConnectionProfile) -> some View {
        let connected = model.sessions.contains { $0.profile.id == profile.id && $0.state == .connected }
        let pending = model.pendingConnection(for: profile.id)
        let selected = model.selectedProfileID == profile.id
        let active = model.selectedSession?.profile.id == profile.id
        let compact = model.sidebarWidth < 280
        let openTabs = model.workspace.workspaces(for: profile).count
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: compact ? 6 : 8) {
                HStack(spacing: 7) {
                    if pending != nil {
                        ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 10, height: 10).accessibilityHidden(true)
                    } else {
                        Circle().fill(connected ? Color.green : WorkspaceAppearance.secondary).frame(width: 6, height: 6)
                    }
                    Text(profile.name).font(.system(size: 15, weight: .regular)).lineLimit(1).help(profile.name)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityValue(active ? "当前会话" : "")
                    if let pending {
                        Text(pending.state == .reconnecting ? "重连中" : "连接中")
                            .font(.system(size: 10)).foregroundStyle(WorkspaceAppearance.accent).fixedSize()
                    }
                }
                .layoutPriority(1)
                if openTabs > 0 {
                    Button { model.selectExistingWorkspace(for: profile) } label: {
                        Text("\(openTabs)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            .padding(.horizontal, 6).frame(minWidth: 24, minHeight: 24)
                            .foregroundStyle(WorkspaceAppearance.accent)
                            .background(WorkspaceAppearance.accent.opacity(0.11), in: Capsule())
                            .overlay(Capsule().stroke(WorkspaceAppearance.accent.opacity(0.3), lineWidth: 1))
                            .contentShape(Capsule())
                    }.buttonStyle(.plain).fixedSize()
                        .buttonToolTip("切换已有会话").accessibilityLabel("切换已有会话")
                        .accessibilityValue("\(openTabs) 个已打开标签")
                }
                Button { model.connect(profile) } label: { Image(systemName: "play").font(.system(size: 15)) }
                    .buttonStyle(WorkspaceIconButton()).disabled(!model.canConnect(profile))
                .buttonToolTip("新建会话").accessibilityLabel("为 \(profile.name) 新建会话")
                Menu { connectionMenu(profile) } label: { Image(systemName: "ellipsis").font(.system(size: 16)) }
                    .menuStyle(.button).buttonStyle(WorkspaceIconButton()).menuIndicator(.hidden)
                    .tint(WorkspaceAppearance.text).fixedSize()
                    .accessibilityLabel("管理连接")
            }
            Text(profile.destination).font(.system(size: 12)).foregroundStyle(WorkspaceAppearance.secondary)
                .lineLimit(1).truncationMode(.middle).help(profile.destination)
                .padding(.leading, 13)
        }.padding(.leading, compact ? 14 : 18).padding(.trailing, compact ? 10 : 12).frame(height: 66)
            .background(ConnectionSelectionAppearance())
            .background(selected ? WorkspaceAppearance.selected : .clear)
            .overlay(alignment: .leading) { Rectangle().fill(active ? WorkspaceAppearance.accent : .clear).frame(width: 5) }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                model.selectedProfileID = profile.id
                model.connect(profile)
            }
            .onTapGesture { model.selectedProfileID = profile.id }
    }

    @ViewBuilder private func connectionMenu(_ profile: ConnectionProfile) -> some View {
        Button("新建会话") { model.connect(profile) }.disabled(!model.canConnect(profile))
        if model.sessions.contains(where: { $0.profile.id == profile.id }) {
            Button("关闭连接…") { model.closeConnections(profile) }
        }
        Button("编辑连接…") { model.editor = profile }.disabled(model.isSavingConfiguration || model.storageError != nil)
        Divider()
        Button("删除连接…", role: .destructive) { model.delete(profile) }.disabled(model.isSavingConfiguration || model.storageError != nil)
    }

    private var workspaceHeader: some View {
        HStack(spacing: 0) {
            if !model.sidebarVisible {
                Button { model.sidebarVisible = true } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(WorkspaceIconButton()).buttonToolTip("展开连接栏").accessibilityLabel("展开连接栏")
                    .padding(.leading, 96).padding(.trailing, 12)
            }
            WorkspaceTitlebarArea().frame(width: 16)
            workspaceTabs
            Button {
                if let profile = model.workspaceAddProfile { model.connect(profile) }
                else { model.newConnection() }
            } label: { Image(systemName: "plus") }
                .buttonStyle(WorkspaceIconButton()).padding(.horizontal, 4)
                .buttonToolTip(model.workspaceAddTitle)
                .accessibilityLabel(model.workspaceAddTitle)
                .disabled(!(model.workspaceAddProfile.map(model.canConnect) ?? model.canPerform(.newConnection)))
            if !model.workspaces.isEmpty {
                Menu {
                    ForEach(model.workspaces) { workspace in
                        if let session = model.workspace.session(workspace.primarySessionID) {
                            Button { model.workspace.selectWorkspace(workspace.id) } label: {
                                Label("\(model.workspace.workspaceTitle(workspace)) · \(session.profile.destination)",
                                      systemImage: workspace.id == model.workspace.selectedWorkspaceID ? "checkmark" : "terminal")
                            }
                        }
                    }
                } label: { Image(systemName: "chevron.down").font(.system(size: 12)).frame(width: 32, height: 32) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .tint(WorkspaceAppearance.text).accessibilityLabel("所有会话")
            }
            Rectangle().fill(WorkspaceAppearance.line).frame(width: 1, height: 16).padding(.horizontal, 10)
            HStack(spacing: 4) {
                splitControls
                Button { model.selectedSession?.adapter.showFind() } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(WorkspaceIconButton()).accessibilityLabel("查找终端内容").disabled(model.selectedSession == nil)
                Button { model.filesVisible.toggle() } label: { Image(systemName: "sidebar.right") }
                    .buttonStyle(WorkspaceIconButton()).buttonToolTip(model.filesVisible ? "收起文件面板" : "展开文件面板")
                    .accessibilityLabel(model.filesVisible ? "收起文件面板" : "展开文件面板").disabled(model.selectedSession == nil)
                Menu {
                    if let session = model.selectedSession {
                        Button(session.adapter.logURL == nil ? "开始会话日志…" : "停止会话日志") { session.adapter.toggleLogging() }
                            .disabled(session.state != .connected)
                        if session.state == .reconnecting {
                            Button("取消自动重连", action: session.disconnect)
                        } else if session.isRunning {
                            Button("断开当前连接…") {
                                if AppModel.confirm(title: "断开当前连接？", detail: "前台运行的远程任务可能中断。", action: "断开") { session.disconnect() }
                            }
                        } else {
                            Button("重新连接") { model.reconnect(session) }.disabled(!model.canConnect(session.profile))
                            Button("手动认证重新连接") { model.reconnect(session, useRememberedPassword: false) }
                                .disabled(!model.canConnect(session.profile))
                        }
                        Button("关闭当前窗格") { model.close(session) }
                        Divider()
                    }
                    Button("传输管理与待恢复任务") { showTransfers.toggle() }
                    if let profile = model.workspaceProfile {
                        Button("编辑“\(profile.name)”连接…") { model.editor = profile }
                            .disabled(model.isSavingConfiguration || model.storageError != nil)
                    }
                } label: { Image(systemName: "ellipsis").font(.system(size: 16)).frame(width: 32, height: 32) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().foregroundStyle(WorkspaceAppearance.text).tint(WorkspaceAppearance.text)
                    .accessibilityLabel("更多工作区操作")
            }
        }.padding(.trailing, 14).frame(height: WorkspaceAppearance.headerHeight).background(WorkspaceAppearance.panel)
    }

    private var splitControls: some View {
        let workspace = model.selectedWorkspace
        let isSplit = workspace?.secondarySessionID != nil
        let nextAxis: TerminalSplitAxis = workspace?.axis == .columns ? .rows : .columns
        return HStack(spacing: 0) {
            if isSplit {
                Button { model.split(nextAxis) } label: {
                    Label {
                        Text("切换布局").font(.system(size: 13))
                    } icon: {
                        Image(systemName: nextAxis == .rows ? "rectangle.split.1x2" : "rectangle.split.2x1")
                    }
                }
                .buttonStyle(WorkspaceIconButton(width: 91))
                .buttonToolTip(nextAxis == .rows ? "切换为上下分屏" : "切换为左右分屏")
                .accessibilityLabel("切换布局")
            }
            Menu {
                Button("上下分屏") { model.split(.rows) }
                Button("左右分屏") { model.split(.columns) }
                if isSplit {
                    Divider()
                    Button("切换窗格") { model.workspace.focusNextPane() }
                    Button("关闭当前窗格") { model.perform(.closePane) }
                }
            } label: {
                if isSplit { Image(systemName: "chevron.down").font(.system(size: 11)) }
                else {
                    HStack(spacing: 5) {
                        Image(systemName: "rectangle.split.1x2")
                        Text("分屏").font(.system(size: 13))
                        Image(systemName: "chevron.down").font(.system(size: 9))
                    }
                }
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(WorkspaceIconButton(width: isSplit ? 32 : 84))
            .fixedSize().tint(WorkspaceAppearance.text)
            .accessibilityLabel(isSplit ? "分屏与窗格" : "分屏")
            .buttonToolTip(isSplit ? "分屏与窗格" : "分屏")
        }
        .background(WorkspaceAppearance.inputFill, in: RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).stroke(WorkspaceAppearance.inputBorder).allowsHitTesting(false) }
        .disabled(!model.canPerform(.splitColumns))
    }

    @ViewBuilder private func tabMenu(_ workspace: TerminalWorkspace) -> some View {
        Button("复制此会话") {
            guard let current = model.workspaces.first(where: { $0.id == workspace.id }),
                  let session = model.workspace.session(current.primarySessionID) else { return }
            model.connect(session.profile)
        }.disabled(model.workspace.session(workspace.primarySessionID).map { !model.canConnect($0.profile) } ?? true)
        Button("重新连接") {
            guard let current = model.workspaces.first(where: { $0.id == workspace.id }),
                  let session = reconnectablePane(in: current) else { return }
            model.workspace.focus(session.id)
            model.reconnect(session)
        }.disabled(reconnectablePane(in: workspace) == nil)
        Divider()
        Button("关闭此标签") { model.closeWorkspace(workspace) }
        Button("关闭其他标签") {
            model.closeOtherWorkspaces(keeping: workspace.id)
        }.disabled(model.workspaces.count <= 1)
        Button("关闭右侧标签") {
            model.closeWorkspaces(model.workspaces.drop(while: { $0.id != workspace.id }).dropFirst().map(\.id))
        }.disabled(model.workspaces.last?.id == workspace.id)
    }

    private func reconnectablePane(in workspace: TerminalWorkspace) -> TerminalSession? {
        let panes = workspace.sessionIDs.compactMap { model.workspace.session($0) }.filter { model.canConnect($0.profile) }
        return panes.first(where: { $0.state == .failed })
            ?? panes.first(where: { $0.state == .disconnected && $0.id == workspace.focusedSessionID })
            ?? panes.first(where: { $0.state == .disconnected })
    }

    private var workspaceTabs: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(model.workspaces) { workspace in
                            if let session = model.workspace.session(workspace.primarySessionID) {
                                let state = TerminalWorkspace.tabState(primary: session.state, secondary: model.workspace.session(workspace.secondarySessionID)?.state)
                                SessionTab(state: state, title: model.workspace.workspaceTitle(workspace), selected: workspace.id == model.workspace.selectedWorkspaceID,
                                           split: workspace.secondarySessionID != nil,
                                           select: { model.workspace.selectWorkspace(workspace.id) }, close: { model.closeWorkspace(workspace) })
                                    .contextMenu { tabMenu(workspace) }
                                    .id(workspace.id)
                            }
                        }
                        WorkspaceTitlebarArea().frame(minWidth: 16)
                    }.frame(minWidth: geometry.size.width, minHeight: WorkspaceAppearance.headerHeight)
                }
                .onAppear { revealSelectedTab(proxy) }
                .onChange(of: model.workspace.selectedWorkspaceID) { _, _ in revealSelectedTab(proxy) }
                .onChange(of: model.workspaces.map(\.id)) { _, _ in revealSelectedTab(proxy) }
                .onChange(of: geometry.size.width) { _, _ in revealSelectedTab(proxy) }
            }
        }
    }

    private func revealSelectedTab(_ proxy: ScrollViewProxy) {
        // 新标签先完成布局，再滚入视口；新建按钮固定在滚动区外。
        DispatchQueue.main.async {
            if let id = model.workspace.selectedWorkspaceID { proxy.scrollTo(id, anchor: .center) }
        }
    }

    private var welcome: some View {
        VStack(spacing: 18) {
            Image(systemName: "terminal").font(.system(size: 40, weight: .light)).foregroundStyle(WorkspaceAppearance.accent)
            Text(model.selectedProfile?.name ?? "从一次连接开始").font(.system(size: 24, weight: .semibold))
            Text(model.selectedProfile?.destination ?? "选择左侧连接，或添加一台服务器。")
                .foregroundStyle(WorkspaceAppearance.secondary).textSelection(.enabled)
            if let profile = model.selectedProfile {
                Button("连接服务器") { model.connect(profile) }.buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.canConnect(profile))
            } else {
                Button("新建连接", action: model.newConnection).buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.canPerform(.newConnection))
            }
            let count = model.recovery.pendingRecords.count
            if count > 0 {
                Button("查看 \(count) 项待恢复传输") { showTransfers = true }
            } else if model.recovery.error != nil || !model.recovery.issues.isEmpty {
                Button("查看恢复记录异常") { showTransfers = true }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TransferDrawerDivider: View {
    static let hitHeight: CGFloat = 13
    let height: CGFloat
    let limits: ClosedRange<CGFloat>
    let resize: (CGFloat) -> Void
    @State private var initialHeight: CGFloat?
    @State private var hovered = false

    var body: some View {
        let emphasized = hovered || initialHeight != nil
        ZStack {
            Rectangle().fill(emphasized ? WorkspaceAppearance.accent.opacity(0.09) : WorkspaceAppearance.panel)
                .overlay(alignment: .top) { WorkspaceAppearance.line.frame(height: 1) }
            Capsule().fill(emphasized ? WorkspaceAppearance.accent : WorkspaceAppearance.secondary.opacity(0.45))
                .frame(width: 38, height: 3)
        }
        .frame(height: Self.hitHeight)
        .contentShape(Rectangle())
        .onHover { over in
            hovered = over
            if over { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
        }
        .onDisappear { if hovered { NSCursor.arrow.set() } }
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).onChanged { drag in
            if initialHeight == nil { initialHeight = height }
            // 分隔条随抽屉移动，必须从拖动开始的全局位置计算位移。
            resize(Self.draggedHeight(initial: initialHeight ?? height, verticalOffset: drag.translation.height, limits: limits))
        }.onEnded { _ in initialHeight = nil })
        .buttonToolTip("上下拖动调整抽屉高度")
        .accessibilityLabel("调整传输抽屉高度")
        .accessibilityAdjustableAction { direction in
            resize(Self.draggedHeight(initial: height, verticalOffset: direction == .increment ? -20 : 20, limits: limits))
        }
    }

    static func heightLimits(workspaceHeight: CGFloat, splitRows: Bool, showsFiles: Bool = false) -> ClosedRange<CGFloat> {
        let limits = WorkspaceModel.transferDrawerHeightLimits
        let minimumPaneHeight: CGFloat = splitRows ? 321 : 160
        // 文件栏还需要空间放导航、表头和列表，不能只按终端最小高度计算。
        let minimumContent = max(minimumPaneHeight, showsFiles ? 350 : 0)
        let available = workspaceHeight - WorkspaceAppearance.headerHeight - 1 - hitHeight - minimumContent
        return limits.lowerBound...min(limits.upperBound, max(limits.lowerBound, available))
    }

    static func draggedHeight(initial: CGFloat, verticalOffset: CGFloat, limits: ClosedRange<CGFloat>) -> CGFloat {
        min(limits.upperBound, max(limits.lowerBound, initial - verticalOffset))
    }
}

private struct SessionTab: View {
    let state: TerminalSession.State
    let title: String
    let selected: Bool
    let split: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        let pending = state == .connecting || state == .reconnecting
        HStack(spacing: 6) {
            Button(action: select) {
                HStack(spacing: 8) {
                    if pending {
                        ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 10, height: 10).accessibilityHidden(true)
                    } else {
                        Circle().fill(state == .connected ? Color.green : state == .failed ? WorkspaceAppearance.accent : WorkspaceAppearance.secondary).frame(width: 7, height: 7)
                    }
                    Text(title).font(.system(size: 15, weight: .regular)).lineLimit(1)
                    if pending {
                        Text(state == .reconnecting ? "重连中" : "连接中")
                            .font(.system(size: 11)).foregroundStyle(WorkspaceAppearance.accent).fixedSize()
                    }
                    if split { Image(systemName: "rectangle.split.2x1").font(.caption) }
                }.frame(maxWidth: .infinity, alignment: .leading).frame(height: WorkspaceAppearance.headerHeight - 5).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityValue(state == .failed ? "连接出现异常" : "")
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 13)) }
                .buttonStyle(WorkspaceIconButton())
                .accessibilityLabel("关闭 \(title) 标签")
        }.padding(.leading, 16).padding(.trailing, 8).frame(minWidth: 170, maxWidth: 250)
            .foregroundStyle(selected ? WorkspaceAppearance.text : WorkspaceAppearance.secondary)
            .background(selected ? Color.white.opacity(0.03) : .clear,
                        in: UnevenRoundedRectangle(topLeadingRadius: 5, topTrailingRadius: 5))
            .overlay(alignment: .bottom) { Rectangle().fill(selected ? WorkspaceAppearance.accent : .clear).frame(height: 4) }
            .overlay(alignment: .trailing) { Rectangle().fill(WorkspaceAppearance.line).frame(width: 1) }
            .padding(.top, 4)
    }
}

private struct WorkspaceStatus: View {
    @ObservedObject var session: TerminalSession
    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(session.state == .connected ? Color.green : session.state == .failed ? Color.orange : Color.gray).frame(width: 7, height: 7)
            Text(session.statusText).lineLimit(1).help(session.statusText)
            if session.state == .reconnecting {
                Button("取消重连", action: session.disconnect).buttonStyle(.plain)
            }
            Rectangle().fill(WorkspaceAppearance.line).frame(width: 1, height: 12)
            Text(session.profile.destination).lineLimit(1).truncationMode(.middle)
            Rectangle().fill(WorkspaceAppearance.line).frame(width: 1, height: 12)
            Text(session.remoteDirectory?.path ?? "目录未上报").lineLimit(1).truncationMode(.head)
                .frame(maxWidth: 320, alignment: .leading)
                .help(session.remoteDirectory?.path ?? "等待远端的真实目录报告")
        }
    }
}
