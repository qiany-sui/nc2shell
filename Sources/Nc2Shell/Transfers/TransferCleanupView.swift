import SwiftUI
import Nc2ShellCore

struct TransferCleanupView: View {
    @ObservedObject var controller: TransferCleanupController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceFormHeader(title: "清理传输半成品", subtitle: controller.record?.name ?? "检查暂存内容后再确认清理。", icon: "trash")
                .padding(.horizontal, 20).padding(.vertical, 10)
            WorkspaceAppearance.line.frame(height: 1)
            VStack(alignment: .leading, spacing: 12) {
                if let record = controller.record {
                    Text(verbatim: "\(record.account.username)@\(record.account.host):\(record.account.port)")
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(WorkspaceAppearance.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                cleanupStatus
            }.padding(.horizontal, 20).padding(.vertical, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                Spacer()
                Button(controller.isWorking ? "停止" : controller.phase == .ready ? "取消" : "关闭") {
                    if controller.isWorking { controller.cancel() }
                    else { controller.cancel(); dismiss() }
                }.keyboardShortcut(.cancelAction).buttonStyle(WorkspaceFormButtonStyle()).disabled(controller.phase == .cancelling)
                if controller.phase == .ready {
                    Button("永久清理并放弃续传", role: .destructive, action: controller.confirm)
                        .buttonStyle(WorkspaceFormButtonStyle(destructive: true))
                }
            }.padding(.horizontal, 20).padding(.vertical, 10)
                .overlay(alignment: .top) { WorkspaceAppearance.line.frame(height: 1) }
        }
        .frame(width: 680, height: 440)
        .background(WorkspaceAppearance.panel).foregroundStyle(WorkspaceAppearance.text)
        .tint(WorkspaceAppearance.accent).environment(\.colorScheme, .dark)
        .interactiveDismissDisabled(controller.isWorking)
        .onChange(of: controller.isConnected) { _, connected in if !connected { dismiss() } }
        .onDisappear { controller.cancel() }
    }

    @ViewBuilder private var cleanupStatus: some View {
        if controller.phase == .ready, let plan = controller.plan {
            WorkspaceFormSection(title: "清理预览", icon: "list.bullet") {
                Text(plan.items.isEmpty ? "未发现需要删除的半成品。确认后将放弃续传并清理本任务的恢复资料。" : "将永久删除下面列出的半成品，并放弃本任务的续传。删除无法撤销，清理中断时已删除的部分不会恢复。")
                    .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                Text("\(plan.items.count) 个文件或文件夹 · \(ByteCountFormatter.string(fromByteCount: Int64(clamping: plan.bytes), countStyle: .file))")
                    .font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                if !plan.items.isEmpty {
                    CleanupPathList {
                        ForEach(plan.items) { item in
                            Label {
                                Text(verbatim: "\(item.remote ? "远程" : "本地")：\(item.path)")
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: item.isDirectory ? "folder" : "doc")
                            }
                        }
                    }
                }
            }
        } else if controller.isWorking {
            WorkspaceFormSection(title: "当前进度", icon: "clock") {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(controller.phase == .inspecting ? "正在校验任务与暂存内容…" : controller.phase == .cancelling ? "正在停止，等待文件操作结束…" : "正在清理…")
                }.font(.system(size: 13))
                Text("文件较大时，内容校验可能需要一些时间。").font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
            }
        } else if controller.phase == .done {
            WorkspaceFormSection(title: "清理结果", icon: "checkmark.circle") {
                Text("清理完成，任务恢复资料已移除。").font(.system(size: 13))
            }
        } else if controller.phase == .checkpointRetained, let warning = controller.error {
            WorkspaceFormSection(title: "清理结果", icon: "exclamationmark.triangle") {
                Text(warning).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        } else if let error = controller.error {
            ScrollView { WorkspaceFormMessage(message: error) }
        }
    }
}

struct RecoveryMetadataCleanupView: View {
    let manager: TransferRecoveryManager
    @Environment(\.dismiss) private var dismiss
    @State private var preview: TransferRecoveryStore.MetadataPreview?
    @State private var working = false
    @State private var error: String?
    @State private var done = false

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceFormHeader(title: "清理无任务的本地恢复资料",
                                subtitle: "只清理预览中核实的本机检查点。来源、下载文件及服务器上的内容均会保留。", icon: "externaldrive")
                .padding(.horizontal, 20).padding(.vertical, 10)
            WorkspaceAppearance.line.frame(height: 1)
            cleanupStatus.padding(.horizontal, 20).padding(.vertical, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                if error != nil || preview?.issues.isEmpty == false {
                    Button("重新检查", action: inspect).buttonStyle(WorkspaceFormButtonStyle()).disabled(working)
                }
                Spacer()
                Button(done ? "关闭" : "取消") { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(WorkspaceFormButtonStyle()).disabled(working)
                if let candidates = preview?.candidates, !candidates.isEmpty, !done {
                    Button("永久清理这些资料", role: .destructive) { clean(candidates) }
                        .buttonStyle(WorkspaceFormButtonStyle(destructive: true)).disabled(working)
                }
            }.padding(.horizontal, 20).padding(.vertical, 10)
                .overlay(alignment: .top) { WorkspaceAppearance.line.frame(height: 1) }
        }.frame(width: 680, height: 400)
            .background(WorkspaceAppearance.panel).foregroundStyle(WorkspaceAppearance.text)
            .tint(WorkspaceAppearance.accent).environment(\.colorScheme, .dark)
            .interactiveDismissDisabled(working)
            .task { inspect() }
    }

    private var cleanupStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            if working { ProgressView("正在检查或清理…").controlSize(.small) }
            if let error {
                ScrollView { WorkspaceFormMessage(message: error) }
            }
            if done {
                WorkspaceFormSection(title: "清理结果", icon: "checkmark.circle") {
                    Text("已清理预览中核实的资料。").font(.system(size: 13))
                }
            } else if let candidates = preview?.candidates {
                WorkspaceFormSection(title: "清理预览", icon: "list.bullet") {
                    Text("\(candidates.count) 份资料 · \(ByteCountFormatter.string(fromByteCount: Int64(clamping: candidates.reduce(0) { $0 + $1.bytes }), countStyle: .file))")
                        .font(.caption).foregroundStyle(WorkspaceAppearance.secondary)
                    if !candidates.isEmpty {
                        CleanupPathList {
                            ForEach(candidates) { candidate in
                                ForEach(candidate.details, id: \.path) { file in
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: file.path)
                                        Text("\(file.bytes) 字节 · 设备 \(file.device) · inode \(String(file.inode))")
                                            .foregroundStyle(WorkspaceAppearance.secondary)
                                        Text(verbatim: "SHA-256 \(file.digest)")
                                            .foregroundStyle(WorkspaceAppearance.secondary)
                                    }.fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            }
            if let issues = preview?.issues, !issues.isEmpty {
                WorkspaceFormSection(title: "已保留 \(issues.count) 份异常资料，不参与清理", icon: "exclamationmark.triangle") {
                    CleanupPathList {
                        ForEach(issues) { issue in
                            Text(verbatim: issue.localizedDescription).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private func inspect() {
        guard !working else { return }
        working = true; error = nil; done = false; preview = nil
        Task {
            do { preview = try await manager.orphanedMetadata() }
            catch { self.error = error.localizedDescription }
            working = false
        }
    }

    private func clean(_ candidates: [RecoveryMetadataCandidate]) {
        working = true; error = nil
        Task {
            do {
                try await manager.removeOrphanedMetadata(candidates)
                done = true
            } catch { self.error = "清理已停止；此前已清理的资料不会恢复。\n\(error.localizedDescription)"; preview = nil }
            working = false
        }
    }
}

private struct CleanupPathList<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                content
            }.frame(maxWidth: .infinity, alignment: .leading)
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
    }
}
