import SwiftUI
import Nc2ShellCore

struct RemoteFileDialogLocation {
    let directory: String
    let connectionID: UUID
    let revision: UUID

    @MainActor
    init(_ model: RemoteFilesModel) {
        directory = model.path
        connectionID = model.connectionID
        revision = model.locationRevision
    }

    @MainActor
    func matches(_ model: RemoteFilesModel) -> Bool {
        model.isConnected && model.locationValidated && model.connectionID == connectionID
            && model.locationRevision == revision && model.path.utf8.elementsEqual(directory.utf8)
    }
}

struct RemoteNameEdit: Identifiable {
    let id = UUID()
    let file: RemoteFile?
    let location: RemoteFileDialogLocation
    let server: String

    var placeholder: String { file == nil || file?.kind == .directory ? "文件夹名称" : "文件名称" }
    var action: String { file == nil ? "新建" : "重命名" }

    func validationError(for name: String) -> String? {
        do { try RemoteFile.validateName(name) }
        catch { return error.localizedDescription }
        return nil
    }

    func inlineValidationError(for name: String, hasEdited: Bool) -> String? {
        guard file != nil || hasEdited || !name.isEmpty else { return nil }
        return validationError(for: name)
    }

    @MainActor
    func canSubmit(_ name: String, to model: RemoteFilesModel) -> Bool {
        guard location.matches(model), validationError(for: name) == nil else { return false }
        if let file { return !name.utf8.elementsEqual(file.name.utf8) && model.canManage([file]) }
        return model.canManageFiles
    }

    @MainActor
    func submit(_ name: String, to model: RemoteFilesModel) -> Bool {
        guard canSubmit(name, to: model) else { return false }
        if let file {
            model.rename(file, to: name, expectedPath: location.directory, connectionID: location.connectionID, revision: location.revision)
        } else {
            model.createDirectory(name, expectedPath: location.directory, connectionID: location.connectionID, revision: location.revision)
        }
        return true
    }
}

struct RemoteRelocationEdit: Identifiable {
    let id = UUID()
    let files: [RemoteFile]
    let copy: Bool
    let location: RemoteFileDialogLocation
    let server: String
    let bookmarks: [String]
    let recentPaths: [String]

    var action: String { copy ? "复制" : "移动" }

    func validationError(for target: String) -> String? {
        guard target.hasPrefix("/"), !target.contains("\0") else { return "目标目录必须是绝对路径，且不能包含空字符。" }
        return nil
    }

    @MainActor
    func canSubmit(_ target: String, to model: RemoteFilesModel) -> Bool {
        validationError(for: target) == nil && !target.utf8.elementsEqual(location.directory.utf8)
            && location.matches(model) && model.canManage(files)
    }

    @MainActor
    func submit(_ target: String, to model: RemoteFilesModel) -> Bool {
        guard canSubmit(target, to: model) else { return false }
        model.relocate(files, toDirectory: target, copy: copy, expectedPath: location.directory,
                       connectionID: location.connectionID, revision: location.revision)
        return true
    }
}

struct RemoteNameSheet: View {
    @ObservedObject var model: RemoteFilesModel
    let edit: RemoteNameEdit
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var hasEditedName = false
    @FocusState private var nameFocused: Bool

    init(model: RemoteFilesModel, edit: RemoteNameEdit) {
        self.model = model
        self.edit = edit
        _name = State(initialValue: edit.file?.name ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceFormHeader(title: edit.file == nil ? "新建远程文件夹" : edit.action, subtitle: edit.server,
                                icon: edit.file == nil ? "folder.badge.plus" : "pencil")
                .padding(.horizontal, 20).padding(.vertical, 10)
            WorkspaceAppearance.line.frame(height: 1)
            ScrollView {
                WorkspaceFormSection(title: edit.placeholder, icon: "textformat") {
                    Text("目录").font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                    Text(verbatim: edit.location.directory).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    TextField(edit.placeholder, text: $name)
                        .modifier(WorkspaceFormFieldStyle(focus: $nameFocused))
                        .onChange(of: name) { _, _ in hasEditedName = true }
                    Text("同名项目会保留。").font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                    if !edit.location.matches(model) {
                        WorkspaceFormMessage(message: "目录或连接已变化，请关闭后重新打开。")
                    } else if let error = edit.inlineValidationError(for: name, hasEdited: hasEditedName) {
                        WorkspaceFormMessage(message: error)
                    }
                }.padding(.horizontal, 20).padding(.vertical, 10)
            }
            WorkspaceAppearance.line.frame(height: 1)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(WorkspaceFormButtonStyle())
                Button(edit.action) { if edit.submit(name, to: model) { dismiss() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(WorkspaceFormButtonStyle(primary: true))
                    .disabled(!edit.canSubmit(name, to: model))
            }.padding(.horizontal, 20).padding(.vertical, 10)
        }
        .frame(width: 560).frame(minHeight: 300, idealHeight: 335, maxHeight: 540)
        .background(WorkspaceAppearance.panel).foregroundStyle(WorkspaceAppearance.text)
        .tint(WorkspaceAppearance.accent).environment(\.colorScheme, .dark)
        .onAppear { nameFocused = true }
    }
}

struct RemoteRelocationSheet: View {
    @ObservedObject var model: RemoteFilesModel
    let edit: RemoteRelocationEdit
    @Environment(\.dismiss) private var dismiss
    @State private var target: String
    @FocusState private var pathFocused: Bool

    init(model: RemoteFilesModel, edit: RemoteRelocationEdit) {
        self.model = model
        self.edit = edit
        _target = State(initialValue: edit.location.directory)
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceFormHeader(title: "\(edit.action) \(edit.files.count) 项到远程目录", subtitle: edit.server,
                                icon: "folder")
                .padding(.horizontal, 20).padding(.vertical, 10)
            WorkspaceAppearance.line.frame(height: 1)
            ScrollView {
                VStack(spacing: 8) {
                    WorkspaceFormSection(title: "来源", icon: "doc.text") {
                        Text(verbatim: edit.location.directory).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Text(verbatim: edit.files.prefix(8).map { String(reflecting: $0.name) }.joined(separator: "\n"))
                            .font(.caption).foregroundStyle(WorkspaceAppearance.secondary).textSelection(.enabled)
                        if edit.files.count > 8 {
                            Text("另有 \(edit.files.count - 8) 项").font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                        }
                    }
                    WorkspaceFormSection(title: "目标目录", icon: "folder") {
                        HStack(spacing: 8) {
                            TextField("目标远程目录", text: $target)
                                .modifier(WorkspaceFormFieldStyle(focus: $pathFocused))
                            Menu {
                                if !edit.bookmarks.isEmpty {
                                    Section("收藏目录") {
                                        directoryChoices(edit.bookmarks, symbol: "star")
                                    }
                                }
                                if !edit.recentPaths.isEmpty {
                                    Section("最近访问") {
                                        directoryChoices(edit.recentPaths, symbol: "clock")
                                    }
                                }
                            } label: { Label("快捷目录", systemImage: "chevron.down") }
                                .menuStyle(.button).menuIndicator(.hidden)
                                .buttonStyle(WorkspaceFormButtonStyle()).fixedSize()
                                .disabled(edit.bookmarks.isEmpty && edit.recentPaths.isEmpty)
                        }
                        Text("填写同一服务器上目标文件夹的绝对路径。存在同名项目时会询问处理方式。")
                            .font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                        Text(edit.copy ? "原文件保留。" : "已移动的项目会从来源目录移走。中途失败时，已完成项会保留在目标目录。")
                            .font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                        if !edit.location.matches(model) {
                            WorkspaceFormMessage(message: "目录或连接已变化，请关闭后重新选择。")
                        } else if let error = edit.validationError(for: target) {
                            WorkspaceFormMessage(message: error)
                        }
                    }
                }.padding(.horizontal, 20).padding(.vertical, 10)
            }
            WorkspaceAppearance.line.frame(height: 1)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(WorkspaceFormButtonStyle())
                Button(edit.action) { if edit.submit(target, to: model) { dismiss() } }
                    .buttonStyle(WorkspaceFormButtonStyle(primary: true))
                    .disabled(!edit.canSubmit(target, to: model))
            }.padding(.horizontal, 20).padding(.vertical, 10)
        }
        .frame(width: 600).frame(minHeight: 370, idealHeight: 430, maxHeight: 620)
        .background(WorkspaceAppearance.panel).foregroundStyle(WorkspaceAppearance.text)
        .tint(WorkspaceAppearance.accent).environment(\.colorScheme, .dark)
        .onExitCommand { dismiss() }
        .onAppear { pathFocused = true }
    }

    private func directoryChoices(_ paths: [String], symbol: String) -> some View {
        ForEach(paths.indices, id: \.self) { index in
            let path = paths[index]
            Button { target = path } label: {
                Label { Text(verbatim: path) } icon: { Image(systemName: symbol) }
            }
        }
    }
}
