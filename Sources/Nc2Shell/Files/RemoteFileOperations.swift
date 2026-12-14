import Foundation
import Nc2ShellCore

@MainActor
final class RemoteFileOperations {
    private let directory: RemoteBrowserModel
    private let scheduler: TransferScheduler
    private let reservations = TransferPathReservations.shared
    private var active: SFTPClient?
    private var prompt: TransferConflictPrompt?
    private var cancelRequested = false
    private(set) var transferredBytes: UInt64 = 0

    init(directory: RemoteBrowserModel, scheduler: TransferScheduler) {
        self.directory = directory
        self.scheduler = scheduler
    }

    var canManageFiles: Bool { directory.canEnqueue && scheduler.isIdle && reservations.isIdle }

    func canManage(_ selected: [RemoteFile]) -> Bool {
        canManageFiles && !selected.isEmpty && selected.allSatisfy {
            directory.files.contains($0) && ($0.kind == .file || $0.kind == .directory)
        }
    }

    func createDirectory(_ name: String, expectedPath: String, connectionID: UUID, revision: UUID) {
        guard validateFileOperation(expectedPath, connectionID, revision: revision) else { return }
        transfer("正在新建文件夹…", successMessage: "已新建文件夹：\(name)") { client, _ in
            try await client.createDirectory(in: expectedPath, name: name)
            return 0
        }
    }

    func rename(_ file: RemoteFile, to name: String, expectedPath: String, connectionID: UUID, revision: UUID) {
        guard validateFileOperation(expectedPath, connectionID, revision: revision, selected: [file]) else { return }
        transfer("正在重命名…", successMessage: "已重命名为：\(name)") { client, _ in
            try await client.rename(file, in: expectedPath, to: name)
            return 0
        }
    }

    func setPermissions(_ file: RemoteFile, to text: String, expectedPath: String, connectionID: UUID, revision: UUID) {
        guard validateFileOperation(expectedPath, connectionID, revision: revision, selected: [file]) else { return }
        let permissions: UInt32
        do { permissions = try RemotePermissions.parse(text) }
        catch { self.directory.error = error.localizedDescription; return }
        transfer("正在修改权限…", successMessage: "已修改权限：\(file.name)") { client, _ in
            try await client.setPermissions(file, in: expectedPath, permissions: permissions)
            return 0
        }
    }

    func delete(_ selected: [RemoteFile], expectedPath: String, connectionID: UUID, revision: UUID) {
        guard !selected.isEmpty, validateFileOperation(expectedPath, connectionID, revision: revision, selected: selected) else { return }
        transfer("正在删除 \(selected.count) 项…", successMessage: "已删除 \(selected.count) 项") { client, _ in
            do {
                for file in selected { try await client.delete(file, in: expectedPath) }
            } catch {
                throw SFTPError.message("\(error.localizedDescription)\n已停止剩余删除，部分内容可能已永久删除，无法撤销。")
            }
            return 0
        }
    }

    private func validateFileOperation(_ expectedPath: String, _ connectionID: UUID, revision: UUID, selected: [RemoteFile] = []) -> Bool {
        guard directory.validateSelection(expectedPath, connectionID, revision: revision) else { return false }
        guard canManageFiles else { directory.error = "当前有传输或文件操作，请完成后重试。"; return false }
        guard selected.isEmpty || canManage(selected) else {
            directory.error = "请选择当前目录中的普通文件或文件夹，项目可能已变化。"; return false
        }
        return true
    }

    func relocate(_ selected: [RemoteFile], toDirectory: String, copy: Bool, expectedPath: String, connectionID: UUID, revision: UUID) {
        guard !selected.isEmpty, validateFileOperation(expectedPath, connectionID, revision: revision, selected: selected) else { return }
        let conflicts = directory.makeConflictPrompt()
        transfer(copy ? "正在复制…" : "正在移动…", itemCount: selected.count, successMessage: "已\(copy ? "复制" : "移动") \(selected.count) 项",
                 conflicts: conflicts) { client, progress in
            var total: UInt64 = 0, skipped = 0
            for file in selected {
                let baseline = total
                let result: TransferResult
                if copy {
                    result = try await client.copy(file, from: expectedPath, toDirectory: toDirectory,
                                                   resolveConflict: { try await conflicts.resolve($0) }) { progress(baseline.addingProgress($0)) }
                } else {
                    result = try await client.move(file, from: expectedPath, toDirectory: toDirectory,
                                                   resolveConflict: { try await conflicts.resolve($0) }) { progress(baseline.addingProgress($0)) }
                }
                total = total.addingProgress(result.bytes)
                skipped += result.skippedCount
            }
            return skipped
        }
    }

    func cancel() {
        cancelRequested = true
        prompt?.cancel()
        active?.cancel()
    }

    func disconnect() {
        guard directory.isManagingFiles else { return }
        cancel()
        active = nil; prompt = nil
        directory.error = "文件操作已中断，部分更改可能已生效。"
    }

    private func transfer(_ label: String, itemCount: Int? = nil, successMessage: String,
                          conflicts: TransferConflictPrompt? = nil,
                          action: @escaping @MainActor (SFTPClient, @escaping SFTPClient.Progress) async throws -> Int) {
        let id = UUID()
        guard canManageFiles, let makeClient = directory.makeClient, reservations.acquireExclusive(id: id) else {
            directory.error = "当前有传输或文件操作，请完成后重试。"; return
        }
        directory.beginFileOperation(id)
        prompt = conflicts; cancelRequested = false; transferredBytes = 0
        directory.error = nil; directory.message = label
        let connection = directory.connectionID
        Task {
            // 即使断线也要等真实的写入工作结束，才能交还全局独占预约。
            defer { reservations.release(id: id) }
            guard directory.fileOperationID == id else { return }
            do {
                let client = try makeClient()
                active = client
                defer { client.cancel() }
                if cancelRequested { client.cancel() }
                let skipped = try await action(client) { [weak self] bytes in
                    Task { @MainActor in
                        guard let self, self.directory.fileOperationID == id else { return }
                        self.transferredBytes = bytes
                    }
                }
                guard directory.fileOperationID == id else { return }
                if skipped > 0, let count = itemCount {
                    directory.message = "已处理 \(count)/\(count) 项，跳过 \(skipped) 个同名项目"
                } else { directory.message = successMessage }
            } catch {
                let detail = "\(error.localizedDescription)\n操作可能已生效，请刷新目录确认结果。"
                guard directory.fileOperationID == id else {
                    if !directory.isConnected, connection == directory.lastDisconnectedID {
                        directory.error = "文件操作已中断：\(detail)"
                    }
                    return
                }
                directory.error = detail; directory.message = nil
            }
            active = nil; prompt = nil
            directory.endFileOperation(id)
        }
    }
}
