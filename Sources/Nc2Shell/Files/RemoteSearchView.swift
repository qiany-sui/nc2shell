import SwiftUI
import AppKit
import Nc2ShellCore

struct RemoteSearchView: View {
    @ObservedObject var model: RemoteSearchModel
    @ObservedObject var files: RemoteFilesModel
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Data?
    @FocusState private var queryFocused: Bool

    private var selected: RemoteSearchMatch? { model.snapshot.matches.first { $0.path.pathBytes == selection } }
    private var canOpen: Bool { model.isConnected && files.isConnected && !files.isManagingFiles && model.connectionID == files.connectionID }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceFormHeader(title: "搜索远程文件",
                                subtitle: "包含子目录 · 不区分大小写 · 不跟随符号链接 · 最多 1,000 条结果", icon: "magnifyingglass")
                .padding(.horizontal, 20).padding(.vertical, 10)
            WorkspaceAppearance.line.frame(height: 1)
            VStack(spacing: 12) {
                searchScope
                WorkspaceFormSection(title: "搜索结果", icon: "list.bullet") {
                    resultsList
                    searchStatus
                }
            }.padding(.horizontal, 20).padding(.vertical, 12)
            HStack {
                Button("打开所在目录") { if let selected { open(selected) } }.disabled(selected == nil || !canOpen)
                Button("复制路径") { if let selected { copy(selected) } }.disabled(selected == nil)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.buttonStyle(WorkspaceFormButtonStyle()).padding(.horizontal, 20).padding(.vertical, 10)
                .overlay(alignment: .top) { WorkspaceAppearance.line.frame(height: 1) }
        }.frame(width: 740, height: 600)
            .background(WorkspaceAppearance.panel).foregroundStyle(WorkspaceAppearance.text)
            .tint(WorkspaceAppearance.accent).environment(\.colorScheme, .dark)
            .onAppear { queryFocused = true }
            .onDisappear { model.cancel() }
            .onChange(of: model.snapshot.matches.isEmpty) { _, empty in if empty { selection = nil } }
    }

    private var searchScope: some View {
        WorkspaceFormSection(title: "搜索范围", icon: "folder") {
            pathPreview(model.directory, maximumHeight: 64)
            HStack(spacing: 10) {
                TextField("文件名包含…", text: $model.query)
                    .modifier(WorkspaceFormFieldStyle(focus: $queryFocused))
                    .onSubmit { model.start() }.disabled(model.isRunning)
                Toggle("包含隐藏项目", isOn: $model.includeHidden)
                    .font(.system(size: 13)).fixedSize().disabled(model.isRunning)
                if model.isRunning {
                    Button("停止", action: model.cancel).buttonStyle(WorkspaceFormButtonStyle())
                } else {
                    Button("搜索", action: model.start).buttonStyle(WorkspaceFormButtonStyle(primary: true))
                        .disabled(!model.isConnected || model.directory.isEmpty || model.query.isEmpty)
                }
            }
        }
    }

    private var resultsList: some View {
        List(selection: $selection) {
            ForEach(model.snapshot.matches, id: \.path.pathBytes) { result in
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: result.file.kind == .directory ? "folder" : result.file.kind == .symbolicLink ? "link" : "doc")
                        .frame(width: 20).foregroundStyle(WorkspaceAppearance.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: result.file.name).lineLimit(1)
                        Text(verbatim: result.path).font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                            .fixedSize(horizontal: false, vertical: true).help(result.path)
                    }
                    Spacer()
                    Text(RemoteBrowserState.kind(result.file)).font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                }.padding(.vertical, 3).tag(result.path.pathBytes)
                    .contextMenu {
                        Button("打开所在目录") { open(result) }.disabled(!canOpen)
                        Button("复制路径") { copy(result) }
                    }
                    .onTapGesture(count: 2) { open(result) }
            }
        }.listStyle(.plain).scrollContentBackground(.hidden)
            .background(Color(nsColor: WorkspaceAppearance.terminal).opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if model.snapshot.matches.isEmpty {
                    Text(model.isRunning ? "正在查找…" : "暂无结果").foregroundStyle(WorkspaceAppearance.secondary).allowsHitTesting(false)
                }
            }.overlay(RoundedRectangle(cornerRadius: 6).stroke(WorkspaceAppearance.line).allowsHitTesting(false))
    }

    @ViewBuilder private var searchStatus: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if model.isRunning { ProgressView().controlSize(.small) }
                Text("已检查 \(model.snapshot.scannedCount) 项 · 找到 \(model.snapshot.matches.count) 项 · 跳过 \(model.snapshot.skippedCount) 个目录")
            }
            if model.isRunning, !model.snapshot.currentDirectory.isEmpty {
                pathPreview(model.snapshot.currentDirectory, maximumHeight: 44)
            }
            Text(model.status)
        }.font(.caption).foregroundStyle(WorkspaceAppearance.secondary).frame(maxWidth: .infinity, alignment: .leading)
        if let error = model.error {
            ViewThatFits(in: .vertical) {
                WorkspaceFormMessage(message: error).fixedSize(horizontal: false, vertical: true)
                ScrollView { WorkspaceFormMessage(message: error) }
            }.frame(maxHeight: 72)
        }
        if !model.snapshot.issues.isEmpty {
            DisclosureGroup("未能搜索的目录（显示前 \(model.snapshot.issues.count) 个）") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.snapshot.issues.indices, id: \.self) { index in
                            let issue = model.snapshot.issues[index]
                            Text(verbatim: issue.path + "：" + issue.reason)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 80)
            }.font(.caption)
        }
    }

    private func pathPreview(_ path: String, maximumHeight: CGFloat) -> some View {
        let text = Text(verbatim: path).font(.system(.caption, design: .monospaced))
            .foregroundStyle(WorkspaceAppearance.secondary).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        return ViewThatFits(in: .vertical) {
            text
            ScrollView { text }
        }.frame(maxHeight: maximumHeight)
    }

    private func open(_ result: RemoteSearchMatch) {
        if files.openSearchResult(result) { dismiss() }
    }

    private func copy(_ result: RemoteSearchMatch) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.path, forType: .string)
    }
}
