import SwiftUI
import Nc2ShellCore

struct TransferConflictSheet: View {
    let server: String
    let conflict: TransferConflict
    let reply: TransferConflictPrompt.Reply
    @State private var applyToBatch = false

    private var sameFolders: Bool { conflict.sourceIsDirectory && conflict.destinationIsDirectory }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceFormHeader(title: sameFolders ? "目标已存在同名文件夹" : "目标已存在同名项目",
                                subtitle: server, icon: "exclamationmark.circle")
                .padding(.horizontal, 20).padding(.vertical, 12)
            WorkspaceAppearance.line.frame(height: 1)
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 10) {
                    comparison("来源", path: conflict.sourcePath, directory: conflict.sourceIsDirectory,
                               size: conflict.sourceSize, modifiedTime: conflict.sourceModifiedTime)
                    comparison("目标", path: conflict.destinationPath, directory: conflict.destinationIsDirectory,
                               size: conflict.destinationSize, modifiedTime: conflict.destinationModifiedTime)
                }
                Toggle("对本批同类型冲突使用此选择", isOn: $applyToBatch)
                    .toggleStyle(.checkbox).font(.system(size: 13))
                Text(explanation).font(.system(size: 12)).foregroundStyle(WorkspaceAppearance.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(20)
            WorkspaceAppearance.line.frame(height: 1)
            actions.padding(.horizontal, 20).padding(.vertical, 10)
        }.frame(width: 640)
            .background(WorkspaceAppearance.panel).foregroundStyle(WorkspaceAppearance.text)
            .tint(WorkspaceAppearance.accent).environment(\.colorScheme, .dark)
            .onExitCommand { reply(.cancel, false) }
    }

    private var explanation: String {
        if sameFolders { return "合并保留目标独有内容，并继续处理其中的同名项目。替换会移除目标文件夹原有内容。" }
        if conflict.destinationIsDirectory { return "替换会移除目标文件夹及其全部内容，再写入来源。" }
        return "覆盖会替换目标项目的原有内容。跳过会保留目标，继续处理其余项目。"
    }

    private func comparison(_ title: String, path: String, directory: Bool, size: UInt64?, modifiedTime: UInt32?) -> some View {
        WorkspaceFormSection(title: title, icon: directory ? "folder" : "doc.text") {
            ScrollView {
                Text(verbatim: path).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 52)
            metadata("大小", value: size.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) }
                     ?? (directory ? "未统计" : "未知"))
            metadata("修改时间", value: modifiedTime.map {
                Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .numeric, time: .standard)
            } ?? "未知")
        }
    }

    private func metadata(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(WorkspaceAppearance.secondary)
            Spacer(minLength: 6)
            Text(verbatim: value).monospacedDigit()
        }.font(.system(size: 12))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("取消本批") { reply(.cancel, false) }
                .buttonStyle(WorkspaceFormButtonStyle()).keyboardShortcut(.defaultAction)
            Spacer(minLength: 16)
            Button("跳过") { reply(.skip, applyToBatch) }
                .buttonStyle(WorkspaceFormButtonStyle())
            if conflict.canKeepBoth {
                Button("保留两份") { reply(.keepBoth, applyToBatch) }
                    .buttonStyle(WorkspaceFormButtonStyle(primary: !sameFolders))
            }
            if sameFolders {
                Button("合并文件夹") { reply(.merge, applyToBatch) }
                    .buttonStyle(WorkspaceFormButtonStyle(primary: true))
            }
            Button(conflict.destinationIsDirectory ? "替换整个文件夹" : "覆盖", role: .destructive) { reply(.replace, applyToBatch) }
                .buttonStyle(WorkspaceFormButtonStyle(destructive: true))
        }
    }
}
