import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Nc2ShellCore

struct RemoteFilesView: View {
    private enum FileDialog: Identifiable {
        case name(RemoteNameEdit)
        case relocation(RemoteRelocationEdit)
        case properties(RemotePermissionEdit)

        var id: UUID {
            switch self {
            case .name(let edit): edit.id
            case .relocation(let edit): edit.id
            case .properties(let edit): edit.id
            }
        }
    }

    private struct DirectorySelection {
        let connectionID: UUID
        let path: String
        var names: Set<String>
    }

    @ObservedObject var session: TerminalSession
    @ObservedObject var model: RemoteFilesModel
    @ObservedObject private var browser: RemoteBrowserState
    @ObservedObject private var navigation: RemoteNavigationState
    @ObservedObject private var bookmarks: RemoteDirectoryBookmarks
    @State private var pathInput = ""
    @State private var submittedPath: String?
    @FocusState private var pathFocused: Bool
    @FocusState private var filterFocused: Bool
    @State private var selection: DirectorySelection?
    @State private var isDropTargeted = false
    @State private var bookmarkError: String?
    @State private var searchPresented = false
    @State private var fileDialog: FileDialog?
    @State private var showFilter = false
    private let close: () -> Void
    private let showTransfers: () -> Void

    init(session: TerminalSession, model: RemoteFilesModel, close: @escaping () -> Void = {}, showTransfers: @escaping () -> Void = {}) {
        self.close = close; self.showTransfers = showTransfers
        self.session = session; self.model = model; browser = model.browser
        navigation = model.navigation; bookmarks = session.directoryBookmarks
    }

    private var visibleFiles: [RemoteFile] { browser.visibleFiles(model.files) }
    private var selectedNames: Set<String> {
        // 远端目录名按字节区分，不能把 Swift 认为等价的两种 Unicode 写法当作同一目录。
        guard let selection, selection.connectionID == model.connectionID,
              selection.path.utf8.elementsEqual(model.path.utf8) else { return [] }
        return selection.names
    }
    private var tableSelection: Binding<Set<String>> {
        Binding(get: { selectedNames }, set: { names in
            guard model.locationValidated else { return }
            selection = DirectorySelection(connectionID: model.connectionID, path: model.path, names: names)
        })
    }
    private var selectedFiles: [RemoteFile] { browser.selectedFiles(model.files, selection: selectedNames) }
    private var showModifiedTime: Bool { browser.sortField == .modified }
    private var canTransfer: Bool { model.canManageFiles }
    private var hasPathDraft: Bool { pathInput != model.path }
    private var canBrowseParent: Bool {
        model.isConnected && model.locationValidated && !model.isLoading && !model.isManagingFiles && model.path != "/"
    }
    private var canRefreshDirectory: Bool { model.isConnected && !model.isLoading && !model.isManagingFiles }
    private var canToggleBookmark: Bool {
        model.isConnected && model.locationValidated && !model.isLoading && bookmarks.readError == nil
    }

    private var enqueueBlockedReason: String? {
        if !model.isConnected { return "请先连接服务器" }
        if model.isLoading { return "正在读取目录，请稍候" }
        if !model.locationValidated { return "等待当前目录确认后可操作" }
        if model.isManagingFiles { return "请等待当前文件操作结束" }
        if model.isPreparingUpload { return "正在读取拖入项目，请稍候" }
        return nil
    }

    private var createDirectoryHelp: String {
        if let reason = enqueueBlockedReason { return "新建文件夹 · " + reason }
        if !canTransfer {
            return model.isTransferring || model.transferItems.contains(where: { !$0.state.isFinished })
                ? "请先完成或取消当前传输，再新建文件夹" : "其他文件操作正在占用，请稍候"
        }
        return "新建文件夹"
    }

    private var panelHeader: some View {
        VStack(spacing: 16) {
            HStack(spacing: 4) {
                Text("文件").font(.system(size: 18, weight: .regular))
                Spacer()
                if model.isLoading { ProgressView().controlSize(.mini) }
                Button(action: model.goBack) { Image(systemName: "arrow.left").font(.system(size: 14)) }
                    .buttonToolTip("后退").accessibilityLabel("后退").disabled(!model.canGoBack)
                Button(action: model.goForward) { Image(systemName: "arrow.right").font(.system(size: 14)) }
                    .buttonToolTip("前进").accessibilityLabel("前进").disabled(!model.canGoForward)
                Button(action: browseParent) { Image(systemName: "arrow.up").font(.system(size: 14)) }
                    .buttonToolTip("上级目录").accessibilityLabel("上级目录").disabled(!canBrowseParent)
                Button(action: refreshDirectory) { Image(systemName: "arrow.clockwise").font(.system(size: 14)) }
                    .buttonToolTip("刷新目录").accessibilityLabel("刷新目录")
                    .disabled(!canRefreshDirectory)
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 14)) }
                    .buttonToolTip("收起文件面板").accessibilityLabel("收起文件面板")
            }.buttonStyle(WorkspaceIconButton())
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    pathField
                    bookmarkButton
                    Menu { pathMenu } label: {
                        Image(systemName: "chevron.down").font(.system(size: 11)).frame(width: 32, height: 32)
                            .background(WorkspaceAppearance.inputFill, in: RoundedRectangle(cornerRadius: 5))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(WorkspaceAppearance.inputBorder))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(WorkspaceAppearance.secondary)
                    .buttonToolTip("目录导航与收藏").accessibilityLabel("目录导航与收藏")
                    .disabled(model.path.isEmpty && bookmarks.paths(for: session.profile).isEmpty)
                    Button { model.setFollowing(!model.following) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: model.following ? "link" : "link.badge.plus").font(.system(size: 17))
                            Text(!model.following ? "恢复跟随" : model.followSuspension != nil ? "跟随暂缓" : model.reportedPath == nil ? "等待目录" : "跟随终端")
                                .font(.system(size: 12, weight: .medium))
                        }.foregroundStyle(model.following ? WorkspaceAppearance.accent : WorkspaceAppearance.secondary)
                    }.buttonStyle(.plain).fixedSize().disabled(!model.isConnected)
                }
                if hasPathDraft {
                    Text("路径草稿 · 回车前往，Esc 取消")
                        .font(.system(size: 11)).foregroundStyle(WorkspaceAppearance.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack(spacing: 8) {
                Button { upload() } label: { Image(systemName: "tray.and.arrow.up").font(.system(size: 17, weight: .light)) }
                    .disabled(!model.canEnqueue)
                    .buttonToolTip("上传")
                    .accessibilityLabel("上传")
                Button { download(selectedFiles) } label: { Image(systemName: "tray.and.arrow.down").font(.system(size: 17, weight: .light)) }
                    .disabled(!model.canDownload(selectedFiles))
                    .buttonToolTip("下载").accessibilityLabel("下载")
                Button { editName() } label: { Image(systemName: "folder.badge.plus") }
                    .buttonToolTip(createDirectoryHelp).accessibilityLabel("新建文件夹").disabled(!canTransfer)
                Spacer(minLength: 12)
                Button { showFilter.toggle() } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .foregroundStyle(showFilter || !browser.query.isEmpty ? WorkspaceAppearance.accent : WorkspaceAppearance.text)
                }.buttonToolTip("筛选").accessibilityLabel("筛选文件")
                Menu { fileMenu } label: { Image(systemName: "ellipsis").font(.system(size: 16)).frame(width: 32, height: 32) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .foregroundStyle(WorkspaceAppearance.text).tint(WorkspaceAppearance.text).accessibilityLabel("更多文件操作")
            }.buttonStyle(WorkspaceIconButton())
            if showFilter {
                filterBar
            } else if !browser.query.isEmpty {
                HStack(spacing: 4) {
                    Button { showFilter = true } label: {
                        Text("筛选：\(browser.query)").lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.font(.caption).buttonStyle(.plain).foregroundStyle(WorkspaceAppearance.accent)
                    Button { browser.query = "" } label: { Image(systemName: "xmark").font(.system(size: 13)) }
                        .buttonStyle(WorkspaceIconButton()).buttonToolTip("清除筛选").accessibilityLabel("清除筛选")
                }.padding(.leading, 10).padding(.trailing, 4)
                    .background(WorkspaceAppearance.inputFill, in: RoundedRectangle(cornerRadius: 5))
            }
            if model.following, let reason = model.followSuspension {
                Text("\(reason)\n文件面板仍属于 \(model.server)")
                    .font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 12)
    }

    private var pathField: some View {
        TextField("远程路径", text: $pathInput).textFieldStyle(.plain)
            .font(.system(size: 14, weight: .regular)).onSubmit {
                if !pathInput.isEmpty, model.browse(pathInput) { submittedPath = pathInput }
            }
            .focused($pathFocused)
            .onExitCommand {
                pathInput = model.path
                submittedPath = nil
                pathFocused = false
                returnToTerminal()
            }
            .foregroundStyle(pathFocused ? WorkspaceAppearance.text : .clear)
            .overlay {
                if !pathFocused {
                    // 只省略展示前缀，原生输入与提交始终保留完整路径。
                    GeometryReader { geometry in
                        Text(verbatim: pathInput.isEmpty ? "远程路径" : pathInput)
                            .font(.system(size: 14, weight: .regular)).lineLimit(1).truncationMode(.head)
                            .foregroundStyle(WorkspaceAppearance.text)
                            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .disabled(!model.isConnected || model.isManagingFiles)
            .accessibilityLabel(hasPathDraft ? "远程路径草稿，尚未前往" : "远程路径")
            .help(hasPathDraft ? "草稿：\(pathInput)\n当前目录：\(model.path)\n回车前往，Esc 取消" : pathInput)
            .padding(.horizontal, 10).frame(height: 40)
            .background(WorkspaceAppearance.inputFill, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(hasPathDraft ? WorkspaceAppearance.accent.opacity(0.65) : WorkspaceAppearance.inputBorder))
    }

    private var bookmarkButton: some View {
        let bookmarked = bookmarks.contains(model.path, profile: session.profile)
        let title = bookmarked ? "取消收藏当前目录" : "收藏当前目录"
        return Button {
            guard canToggleBookmark else { return }
            do { try bookmarks.toggle(model.path, profile: session.profile); bookmarkError = nil }
            catch { bookmarkError = error.localizedDescription }
        } label: {
            Image(systemName: bookmarked ? "star.fill" : "star").font(.system(size: 15))
        }
        .buttonStyle(WorkspaceIconButton(foreground: bookmarked ? WorkspaceAppearance.accent : WorkspaceAppearance.text))
        .background(bookmarked ? WorkspaceAppearance.accent.opacity(0.1) : WorkspaceAppearance.inputFill, in: RoundedRectangle(cornerRadius: 5))
        .buttonToolTip(title).accessibilityLabel(title).disabled(!canToggleBookmark)
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceAppearance.secondary)
                TextField("筛选当前目录", text: $browser.query).textFieldStyle(.plain)
                    .focused($filterFocused).onAppear {
                        // 输入框加入窗口后再请求焦点，否则原输入框会保留键盘输入。
                        DispatchQueue.main.async { if showFilter { filterFocused = true } }
                    }
                    .onExitCommand { browser.query = ""; showFilter = false }
                    .accessibilityLabel("筛选当前目录文件")
                Button { browser.query = ""; showFilter = false } label: { Image(systemName: "xmark").font(.system(size: 13)) }
                    .buttonStyle(WorkspaceIconButton()).accessibilityLabel("清除并关闭筛选")
            }.font(.system(size: 14)).padding(.leading, 10).padding(.trailing, 4).frame(height: 40)
                .background(WorkspaceAppearance.inputFill, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(filterFocused ? WorkspaceAppearance.accent.opacity(0.65) : WorkspaceAppearance.inputBorder))
            Button("搜子目录…") { searchPresented = model.prepareSearch(initialQuery: browser.query) }
                .buttonStyle(WorkspaceFormButtonStyle()).fixedSize().disabled(!model.canSearch)
        }
    }

    @ViewBuilder private var pathMenu: some View {
        let breadcrumbs = RemoteNavigationState.breadcrumbs(for: model.path)
        if !breadcrumbs.isEmpty {
            Section("目录层级") {
                ForEach(breadcrumbs) { part in
                    Button { model.browse(part.path) } label: { Text(verbatim: part.path) }
                        .disabled(!model.isConnected || model.isManagingFiles)
                }
            }
        }
        let paths = bookmarks.paths(for: session.profile)
        if !paths.isEmpty {
            Section("收藏目录") {
                ForEach(paths, id: \.self) { path in
                    Button { model.browse(path) } label: { Label(path, systemImage: "star") }
                        .disabled(!model.isConnected || model.isManagingFiles)
                }
            }
        }
    }

    private func browseParent() {
        guard canBrowseParent else { return }
        let parent = (model.path as NSString).deletingLastPathComponent
        model.browse(parent.isEmpty ? "/" : parent)
    }

    private func refreshDirectory() {
        if canRefreshDirectory { model.refresh() }
    }

    @ViewBuilder private var fileMenu: some View {
        Button("刷新", action: refreshDirectory).disabled(!canRefreshDirectory)
        Button("搜索当前目录及子目录…") { searchPresented = model.prepareSearch() }
            .disabled(!model.canSearch)
        Picker("排序", selection: $browser.sortField) {
            ForEach(RemoteBrowserState.SortField.allCases) { Text($0.title).tag($0) }
        }
        Toggle("升序", isOn: $browser.ascending)
        Toggle("显示隐藏文件", isOn: $browser.showHidden)
        Divider()
        Button("复制路径") { copyPaths(selectedFiles) }.disabled(selectedFiles.isEmpty)
        Button("属性…") { if let file = selectedFiles.first { properties(file) } }.disabled(selectedFiles.count != 1)
        Button("复制到…") { relocate(selectedFiles, copy: true) }.disabled(!model.canManage(selectedFiles))
        Button("移动到…") { relocate(selectedFiles, copy: false) }.disabled(!model.canManage(selectedFiles))
        Button("重命名…") { if let file = selectedFiles.first { editName(file) } }.disabled(selectedFiles.count != 1 || !model.canManage(selectedFiles))
        Button("删除…", role: .destructive) { delete(selectedFiles) }.disabled(!model.canManage(selectedFiles))
        Divider()
        Button("传输管理与待恢复任务", action: showTransfers)
        Button("取消所有正在传输的任务", action: model.cancelTransfer)
            .disabled(!model.isTransferring || model.isManagingFiles)
    }

    var body: some View {
        let files = visibleFiles
        let listedNames = model.locationValidated ? Set(files.map(\.name)) : nil
        VStack(spacing: 0) {
            panelHeader
            Rectangle().fill(WorkspaceAppearance.line).frame(height: 1)
            HStack {
                sortHeader(.name)
                Spacer()
                sortHeader(showModifiedTime ? .modified : .size)
                    .foregroundStyle(showModifiedTime ? WorkspaceAppearance.accent : WorkspaceAppearance.secondary)
                    .frame(width: RemoteFileTable.valueColumnWidth(showModifiedTime: showModifiedTime) - 18, alignment: .trailing)
            }.font(.system(size: 14)).foregroundStyle(WorkspaceAppearance.secondary)
                .padding(.horizontal, 18).frame(height: 38)
            Rectangle().fill(WorkspaceAppearance.line).frame(height: 1)
            if !model.isConnected {
                ContentUnavailableView("连接后浏览文件", systemImage: "folder", description: Text("文件传输复用当前 SSH 登录。"))
            } else {
                RemoteFileTable(model: model, displayedFiles: files, showModifiedTime: showModifiedTime,
                                selection: tableSelection, isDropTargeted: $isDropTargeted,
                                download: download, createDirectory: { editName() }, rename: { editName($0) }, delete: delete,
                                properties: properties, copyPaths: copyPaths, relocate: { relocate($0, copy: $1) },
                                upload: upload, copyCurrentPath: copyCurrentPath)
                .overlay { if files.isEmpty && !model.isLoading && model.error == nil {
                    VStack(spacing: 10) {
                        Image(systemName: browser.query.isEmpty || model.files.isEmpty ? "folder" : "magnifyingglass").font(.system(size: 24, weight: .light))
                        Text(model.files.isEmpty ? "此目录为空" : !browser.query.isEmpty ? "未找到匹配文件" : "当前目录仅有隐藏项目")
                            .font(.system(size: 14))
                        if !browser.query.isEmpty {
                            Button("清除筛选") { browser.query = "" }
                                .buttonStyle(.plain).foregroundStyle(WorkspaceAppearance.accent)
                        }
                    }.foregroundStyle(WorkspaceAppearance.secondary).padding(18)
                } }
            }
            panelFooter
        }
        .background(WorkspaceAppearance.panel)
        .overlay {
            if isDropTargeted && model.canEnqueue {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(WorkspaceAppearance.accent.opacity(0.12))
                    RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceAppearance.accent, style: StrokeStyle(lineWidth: 2, dash: [7]))
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.up.doc.fill").font(.largeTitle).foregroundStyle(WorkspaceAppearance.accent)
                        Text("松开即可上传").font(.headline)
                        Text(model.path).font(.caption).lineLimit(3).multilineTextAlignment(.center)
                    }.padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding(24)
                }.padding(4).allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], delegate: RemoteUploadDropDelegate(model: model, isTargeted: $isDropTargeted))
        .onAppear { pathInput = model.path }
        .onChange(of: Array(model.path.utf8)) { previous, path in
            if pathInput.utf8.elementsEqual(previous) { pathInput = String(decoding: path, as: UTF8.self) }
            selection = nil
        }
        .onChange(of: model.isLoading) { _, loading in
            if !loading, let submittedPath {
                // 成功提交后显示规范路径；请求期间继续编辑的内容仍属于新草稿。
                if model.locationValidated, pathInput == submittedPath { pathInput = model.path }
                self.submittedPath = nil
            }
        }
        .onChange(of: listedNames) { _, names in
            // 刷新中的空列表只是占位。收到已验证列表后才移除消失或被筛掉的名称。
            if let names { selection?.names.formIntersection(names) }
        }
        .onChange(of: model.connectionID) { _, _ in
            selection = nil; searchPresented = false; submittedPath = nil; pathInput = model.path
        }
        .onChange(of: showFilter) { _, visible in
            if !visible {
                filterFocused = false
                returnToTerminal()
            }
        }
        .sheet(isPresented: $searchPresented) { RemoteSearchView(model: model.search, files: model) }
        .sheet(item: $fileDialog) { dialog in
            switch dialog {
            case .name(let edit): RemoteNameSheet(model: model, edit: edit)
            case .relocation(let edit): RemoteRelocationSheet(model: model, edit: edit)
            case .properties(let edit): RemotePermissionsView(model: model, edit: edit)
            }
        }
    }

    private func sortHeader(_ field: RemoteBrowserState.SortField) -> some View {
        Button { browser.sortBy(field) } label: {
            HStack(spacing: 4) {
                Text(field.title)
                if browser.sortField == field {
                    Image(systemName: browser.ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(WorkspaceAppearance.accent)
                }
            }.frame(height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("按\(field.title)排序")
    }

    private func returnToTerminal() {
        // 先让 SwiftUI 完成输入框失焦，避免随后把刚恢复的终端焦点清掉。
        DispatchQueue.main.async { session.terminal.window?.makeFirstResponder(session.terminal) }
    }

    private var panelFooter: some View {
        let activeItem = model.transferItems.first(where: { !$0.state.isFinished })
        let selectedCount = selectedFiles.count
        // 只把对应活动任务的提示并入卡片，排队、并行任务与拖入准备仍独立显示。
        let compactSummary = activeItem.flatMap {
            $0.id == model.soleActiveTransferID && !model.isPreparingUpload && model.error == nil ? model.message : nil
        }
        return VStack(alignment: .leading, spacing: 8) {
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).lineLimit(6).help(error)
            } else if let message = model.message, compactSummary == nil {
                Text(message).font(.caption).foregroundStyle(WorkspaceAppearance.secondary).lineLimit(2).help(message)
            }
            if let error = bookmarkError ?? bookmarks.readError {
                Text("常用目录：\(error)").font(.caption).foregroundStyle(.red).lineLimit(2).help(error)
            }
            if model.isManagingFiles {
                HStack {
                    ProgressView().controlSize(.mini)
                    Text("正在处理远程文件…").font(.caption)
                    Spacer()
                    Button("取消", action: model.cancelTransfer)
                }
            }
            if let item = activeItem {
                CompactTransferView(item: item, model: model, summary: compactSummary, showTransfers: showTransfers)
            }
            if activeItem == nil || selectedCount > 0 || !browser.query.isEmpty || visibleFiles.count != model.files.count {
            HStack {
                Text(selectedCount == 0 ? (visibleFiles.count == model.files.count ? "\(visibleFiles.count) 项" : "显示 \(visibleFiles.count) / \(model.files.count) 项") : "已选 \(selectedCount) 项")
                    .help("显示 \(visibleFiles.count) / \(model.files.count) 项 · ⌘/Shift 多选 · 拖入上传 · 拖到 Finder 下载")
                Spacer()
                Button(action: showTransfers) {
                    Label(model.transferItems.isEmpty ? "传输管理" : "传输管理 · \(model.transferItems.count)", systemImage: "arrow.up.arrow.down")
                }.buttonStyle(.plain)
            }.font(.system(size: 12)).foregroundStyle(WorkspaceAppearance.secondary)
            }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(WorkspaceAppearance.line).frame(height: 1) }
    }

    private func upload() {
        guard model.canEnqueue else { return }
        let directory = model.path, connectionID = model.connectionID, revision = model.locationRevision
        let panel = NSOpenPanel()
        panel.title = "上传到 \(model.path)"; panel.prompt = "上传"
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.begin { response in if response == .OK { model.upload(panel.urls, expectedPath: directory, connectionID: connectionID, revision: revision) } }
    }

    private func editName(_ file: RemoteFile? = nil) {
        guard canTransfer else { return }
        if let file, !model.canManage([file]) { return }
        fileDialog = .name(RemoteNameEdit(file: file, location: RemoteFileDialogLocation(model), server: session.profile.destination))
    }

    private func copyPaths(_ selected: [RemoteFile]) {
        guard !selected.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RemoteBrowserState.paths(selected, in: model.path), forType: .string)
    }

    private func copyCurrentPath() {
        guard model.isConnected, model.locationValidated else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.path, forType: .string)
    }

    private func properties(_ file: RemoteFile) {
        let location = RemoteFileDialogLocation(model)
        guard location.matches(model), model.files.contains(file) else { return }
        fileDialog = .properties(RemotePermissionEdit(file: file, location: location,
                                                      server: "\(session.profile.destination):\(session.profile.port)"))
    }

    private func relocate(_ selected: [RemoteFile], copy: Bool) {
        guard model.canManage(selected) else { return }
        fileDialog = .relocation(RemoteRelocationEdit(files: selected, copy: copy, location: RemoteFileDialogLocation(model),
                                                      server: session.profile.destination,
                                                      bookmarks: bookmarks.paths(for: session.profile), recentPaths: navigation.recentPaths))
    }

    private func delete(_ selected: [RemoteFile]) {
        guard model.canManage(selected), let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let directory = model.path, connectionID = model.connectionID, revision = model.locationRevision
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "永久删除 \(selected.count) 项？"
        alert.informativeText = "服务器：\(session.profile.destination)\n文件夹及其全部内容将被永久删除，不进入废纸篓，无法撤销。"
        let list = NSTextView.scrollableTextView()
        list.frame = NSRect(x: 0, y: 0, width: 420, height: 160)
        list.borderType = .bezelBorder
        guard let paths = list.documentView as? NSTextView else { return }
        paths.isEditable = false
        paths.setAccessibilityLabel("待删除的完整路径")
        paths.textContainer?.lineBreakMode = .byCharWrapping
        paths.string = selected.map { String(reflecting: RemoteFile.join(directory, $0.name)) }.joined(separator: "\n")
        alert.accessoryView = list
        // 默认回车取消，只有明确点击永久删除才执行。
        alert.addButton(withTitle: "取消")
        let delete = alert.addButton(withTitle: "永久删除")
        delete.hasDestructiveAction = true; delete.keyEquivalent = ""
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { model.delete(selected, expectedPath: directory, connectionID: connectionID, revision: revision) }
        }
        // AppKit 显示弹窗时会聚焦可选择的路径文本，初始回车应交给窗口的默认取消按钮。
        alert.window.makeFirstResponder(nil)
    }

    private func download(_ selected: [RemoteFile]) {
        guard model.canDownload(selected) else { return }
        let directory = model.path, connectionID = model.connectionID, revision = model.locationRevision
        if selected.count == 1, let file = selected.first {
            let panel = NSSavePanel()
            panel.title = "下载 \(file.name)"; panel.prompt = "下载"
            panel.nameFieldStringValue = file.name; panel.canCreateDirectories = true
            panel.begin { response in if response == .OK, let url = panel.url { model.download(file, to: url, expectedPath: directory, connectionID: connectionID, revision: revision) } }
        } else {
            let panel = NSOpenPanel()
            panel.title = "下载 \(selected.count) 项到本地目录"; panel.prompt = "下载"
            panel.message = "所选文件和文件夹将保留原名，遇到同名项目时询问处理方式。"
            panel.canChooseFiles = false; panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
            panel.begin { response in if response == .OK, let url = panel.url { model.download(selected, into: url, expectedPath: directory, connectionID: connectionID, revision: revision) } }
        }
    }
}

@MainActor
private struct RemoteUploadDropDelegate: DropDelegate {
    let model: RemoteFilesModel
    @Binding var isTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool { model.canEnqueue && info.hasItemsConforming(to: [.fileURL]) }
    func dropEntered(info: DropInfo) { isTargeted = validateDrop(info: info) }
    func dropExited(info: DropInfo) { isTargeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        let accepts = validateDrop(info: info)
        isTargeted = accepts
        return DropProposal(operation: accepts ? .copy : .forbidden)
    }
    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        return model.uploadDroppedItems(info.itemProviders(for: [.fileURL]))
    }
}


struct CompactTransferView: View {
    @ObservedObject var item: TransferQueueItem
    @ObservedObject var model: RemoteFilesModel
    let summary: String?
    let showTransfers: () -> Void

    private var progress: (name: String, position: String)? {
        // 只拆分模型已知的进度格式，文件名内部的冒号和省略号必须原样保留。
        guard let summary, summary.hasSuffix("…"),
              let prefix = summary.range(of: "^正在(?:上传|下载|处理) [0-9]+/[0-9]+：", options: .regularExpression),
              let position = summary[prefix].dropLast().split(separator: " ").last else { return nil }
        return (String(summary[prefix.upperBound...].dropLast()), String(position))
    }

    var title: String { progress?.name ?? item.name }
    var subtitle: String { progress.map { "\(item.direction.rawValue) · \($0.position)" } ?? summary ?? item.direction.rawValue }
    var additionalTransferLabel: String? {
        let count = model.transferItems.count { $0.id != item.id && !$0.state.isFinished }
        return count > 0 ? "+\(count) 项进行中/排队" : nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 9) {
                Button(action: showTransfers) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let additionalTransferLabel {
                            let badge = Text(additionalTransferLabel).font(.system(size: 11, weight: .medium))
                                .foregroundStyle(WorkspaceAppearance.accent)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(WorkspaceAppearance.accent.opacity(0.1), in: Capsule())
                                .overlay(Capsule().stroke(WorkspaceAppearance.accent.opacity(0.3)))
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    transferTitle.fixedSize(horizontal: true, vertical: false)
                                    badge
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    transferTitle
                                    badge
                                }
                            }
                        } else {
                            transferTitle
                        }
                        Text(subtitle).font(.system(size: 12)).foregroundStyle(WorkspaceAppearance.secondary).lineLimit(2)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if let fraction = item.fractionCompleted {
                    ProgressView(value: fraction).progressViewStyle(WorkspaceTransferProgressStyle()).frame(height: 6)
                        .accessibilityLabel("传输进度")
                } else {
                    Capsule().fill(WorkspaceAppearance.line).frame(height: 6)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack {
                        Text(item.isEstimating ? "正在统计…" : "\(bytes(item.bytes))" + (item.estimatedTotalBytes.map { " / \(bytes($0))" } ?? " · 总量未知"))
                            .lineLimit(1).minimumScaleFactor(0.85)
                        Spacer(minLength: 4)
                        Text(item.state == .paused ? "已暂停" : item.isWaitingForConflict ? "等待冲突处理" : item.state == .queued ? "排队中" : item.currentSpeed(at: context.date).map(WorkspaceTransferSpeed.formatted) ?? "等待进展")
                            .lineLimit(1)
                    }.font(.system(size: 12)).foregroundStyle(WorkspaceAppearance.secondary).monospacedDigit()
                }
            }.frame(maxWidth: .infinity)
            HStack(spacing: 2) {
                if item.state == .paused {
                    Button { model.resumeTransfer(item.id) } label: { Image(systemName: "play.fill").font(.system(size: 15)) }
                        .buttonToolTip("继续传输").accessibilityLabel("继续传输")
                } else {
                    Button { model.pauseTransfer(item.id) } label: { Image(systemName: "pause.fill").font(.system(size: 15)) }
                        .buttonToolTip("暂停传输").accessibilityLabel("暂停传输")
                }
                Button { model.cancelQueuedTransfer(item.id) } label: { Image(systemName: "xmark").font(.system(size: 15)) }
                    .buttonToolTip("取消此任务").accessibilityLabel("取消此任务")
            }.buttonStyle(WorkspaceIconButton())
        }.padding(.vertical, 8)
    }

    private var transferTitle: some View {
        Text(title).font(.system(size: 14)).lineLimit(1).truncationMode(.middle)
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}
