import AppKit
import SwiftUI
import Nc2ShellCore

struct RemotePermissionEdit: Identifiable {
    let id = UUID()
    let file: RemoteFile
    let location: RemoteFileDialogLocation
    let server: String

    var fullPath: String { RemoteFile.join(location.directory, file.name) }
    var supportsPermissions: Bool { file.kind == .file || file.kind == .directory }

    @MainActor
    func canApply(_ octal: String, to model: RemoteFilesModel) -> Bool {
        guard supportsPermissions, location.matches(model), model.canManage([file]),
              let permissions = try? RemotePermissions.parse(octal) else { return false }
        return permissions != file.mode & 0o777
    }

    @MainActor
    func apply(_ octal: String, to model: RemoteFilesModel) -> Bool {
        guard canApply(octal, to: model) else { return false }
        model.setPermissions(file, to: octal, expectedPath: location.directory,
                             connectionID: location.connectionID, revision: location.revision)
        return true
    }
}

struct RemotePermissionsView: View {
    @ObservedObject var model: RemoteFilesModel
    let edit: RemotePermissionEdit
    @Environment(\.dismiss) private var dismiss
    @State private var octal: String

    init(model: RemoteFilesModel, edit: RemotePermissionEdit) {
        self.model = model; self.edit = edit
        _octal = State(initialValue: String(format: "%03o", edit.file.mode & 0o777))
    }

    private var permissions: UInt32? { try? RemotePermissions.parse(octal) }
    private var canEdit: Bool { edit.location.matches(model) && model.canManage([edit.file]) }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceFormHeader(title: edit.supportsPermissions ? "属性与权限" : "远程项目属性",
                                subtitle: edit.file.name, icon: "info.circle")
                .padding(.horizontal, 20).padding(.vertical, 10)
            WorkspaceAppearance.line.frame(height: 1)
            ScrollView {
                VStack(spacing: 8) {
                    properties
                    if edit.supportsPermissions { permissionsSection }
                    else {
                        Text("符号链接和特殊项目的属性仅供查看。")
                            .font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.horizontal, 20).padding(.vertical, 10)
            }
            WorkspaceAppearance.line.frame(height: 1)
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(WorkspaceFormButtonStyle())
                if edit.supportsPermissions {
                    Button("应用权限") { if edit.apply(octal, to: model) { dismiss() } }
                        .buttonStyle(WorkspaceFormButtonStyle(primary: true))
                        .disabled(!edit.canApply(octal, to: model))
                }
            }.padding(.horizontal, 20).padding(.vertical, 10)
        }
        .frame(width: 600)
        .frame(minHeight: edit.supportsPermissions ? 465 : 300, idealHeight: edit.supportsPermissions ? 535 : 340, maxHeight: 660)
        .background(WorkspaceAppearance.panel).foregroundStyle(WorkspaceAppearance.text)
        .tint(WorkspaceAppearance.accent).environment(\.colorScheme, .dark)
    }

    private var properties: some View {
        WorkspaceFormSection(title: "基本信息", icon: "doc.text") {
            HStack(alignment: .top, spacing: 12) {
                VStack {
                    property("名称", edit.file.name)
                    property("大小", edit.file.kind == .directory ? "未统计" : edit.file.hasSize ? "\(edit.file.size) 字节" : "未知")
                }
                VStack {
                    property("类型", RemoteBrowserState.kind(edit.file))
                    property("修改时间", RemoteBrowserState.modified(edit.file))
                }
            }
            property("服务器", edit.server)
            property("路径", edit.fullPath)
            property("当前权限", RemoteBrowserState.permissions(edit.file))
        }
    }

    private func property(_ label: String, _ value: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(WorkspaceAppearance.secondary).frame(width: 58, alignment: .leading)
            Text(verbatim: value).font(.system(size: 12)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 13))
            }
            .buttonStyle(WorkspaceIconButton()).buttonToolTip("复制\(label)").accessibilityLabel("复制\(label)")
        }
    }

    private var permissionsSection: some View {
        WorkspaceFormSection(title: "权限", icon: "lock") {
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 12) {
                GridRow {
                    Text("用户")
                    Text("读取")
                    Text("写入")
                    Text("执行")
                }.font(.headline)
                permissionRow("所有者", shift: 6)
                permissionRow("组", shift: 3)
                permissionRow("其他用户", shift: 0)
            }.padding(.vertical, 8)
                .disabled(!canEdit)
            HStack {
                Text("八进制权限")
                TextField("000–777", text: $octal).modifier(WorkspaceFormFieldStyle()).frame(width: 90)
                    .disabled(!canEdit)
                    .accessibilityLabel("八进制权限")
                if let permissions, let mode = try? RemotePermissions.mode(original: edit.file.mode, permissions: permissions) {
                    Text(String(format: "%04o → %04o", edit.file.mode & 0o7777, mode)).font(.system(.body, design: .monospaced))
                }
            }
            if !edit.location.matches(model) || !model.files.contains(edit.file) {
                WorkspaceFormMessage(message: "目录、连接或文件状态已变化，请关闭后重新选择。")
            } else if !canEdit {
                WorkspaceFormMessage(message: "当前有传输或文件操作，请完成后再修改权限。")
            } else if permissions == nil {
                WorkspaceFormMessage(message: "请输入三位八进制数（000–777）。")
            }
            Text("仅修改此项。文件夹内的内容和已有特殊权限位会保留。减少权限可能使此项无法访问。")
                .font(.caption).foregroundStyle(WorkspaceAppearance.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func permissionRow(_ name: String, shift: UInt32) -> some View {
        GridRow {
            Text(name)
            permissionToggle(name + "读取", bit: 4 << shift)
            permissionToggle(name + "写入", bit: 2 << shift)
            permissionToggle(name + "执行", bit: 1 << shift)
        }
    }

    private func permissionToggle(_ label: String, bit: UInt32) -> some View {
        Toggle(label, isOn: Binding(get: { (permissions ?? edit.file.mode) & bit != 0 }, set: { checked in
            guard let permissions else { return }
            octal = String(format: "%03o", checked ? permissions | bit : permissions & ~bit)
        })).labelsHidden().toggleStyle(.checkbox).accessibilityLabel(label).disabled(permissions == nil)
    }
}
