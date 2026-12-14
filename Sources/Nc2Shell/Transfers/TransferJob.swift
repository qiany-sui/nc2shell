import Foundation
import Nc2ShellCore

/// 登记之后只有请求持有完成回调。排队前失败、取消和写入结束均从这里归还占用。
@MainActor
final class TransferRequest {
    let ticket: TransferRecoveryTicket
    private var completion: ((Error?) -> Void)?

    init(ticket: TransferRecoveryTicket, completion: @escaping (Error?) -> Void) {
        self.ticket = ticket
        self.completion = completion
    }

    func finish(_ error: Error?, beforeReply: () -> Void = {}) async {
        guard let callback = completion else { return }
        completion = nil
        await ticket.manager.finish(ticket, completed: error == nil)
        beforeReply()
        callback(error)
    }
}

@MainActor
final class TransferJob {
    let request: TransferRequest
    let item: TransferQueueItem
    private let progress: TransferProgress
    let batch: RemoteDownloadBatch?
    private let localPaths: [String]
    private let scopesByRoot: [[TransferPathReservations.Scope]]
    var scopes: [TransferPathReservations.Scope] { scopesByRoot.flatMap { $0 } }
    let conflicts: TransferConflictPrompt
    var client: SFTPClient?
    private(set) var cancelRequested = false
    private var record: RecoverableTransfer { request.ticket.record }

    init(request: TransferRequest, directory: RemoteBrowserModel, batch: RemoteDownloadBatch?) throws {
        self.request = request
        self.batch = batch
        let record = request.ticket.record
        let upload = record.direction == .upload
        localPaths = record.roots.map { TransferCheckpoint.canonicalLocal($0.localPath) }
        scopesByRoot = try record.roots.map { try TransferPathReservations.Scope.capture(roots: [$0], upload: upload) }
        let local = record.roots.map(\.localPath).joined(separator: "\n")
        let remote = record.roots.map(\.remotePath).joined(separator: "\n")
        item = TransferQueueItem(connectionID: directory.connectionID, name: record.name,
                                 direction: upload ? .upload : .download, source: upload ? local : remote,
                                 target: upload ? remote : local, recoveryID: record.id)
        progress = TransferProgress(item: item)
        conflicts = batch?.conflicts ?? directory.makeConflictPrompt()
    }

    var label: String {
        if item.isEstimating { return "正在统计传输大小…" }
        if let position = item.position { return "正在处理 \(position.index)/\(position.count)：\(position.name)…" }
        return "正在\(item.direction.rawValue)…"
    }

    func cancel(_ reason: Error, byUser: Bool) {
        cancelRequested = cancelRequested || byUser
        conflicts.cancel()
        batch?.stop(reason)
        client?.cancel()
    }

    func estimate(_ client: SFTPClient) async throws -> UInt64? {
        if record.direction == .upload {
            return try await client.estimateUploadBytes(record.roots.map { URL(fileURLWithPath: $0.localPath) })
        }
        return try await client.estimateDownloadBytes(record.roots.map(\.remotePath))
    }

    private func resolve(_ conflict: TransferConflict) async throws -> TransferConflictChoice {
        progress.flush()
        item.isWaitingForConflict = true; item.resetSpeed()
        defer { item.isWaitingForConflict = false; item.resetSpeed() }
        return try await conflicts.resolve(conflict)
    }

    func transfer(_ client: SFTPClient, onPosition: () throws -> Void) async throws -> TransferResult {
        let checkpoint = try await request.ticket.manager.checkpoint(request.ticket, binding: localPaths) { [progress] in progress.reuse($0) }
        defer { progress.flush() }
        var completed: UInt64 = 0, skipped = 0
        for (index, root) in record.roots.enumerated() {
            let local = URL(fileURLWithPath: root.localPath)
            let name = record.direction == .upload ? local.lastPathComponent : (root.remotePath as NSString).lastPathComponent
            item.position = .init(name: name, index: (batch?.completed ?? index) + 1, count: batch?.count ?? record.roots.count)
            try onPosition()
            // 上一项可能长时间等待冲突选择。每个根开始前再次检查它自己入队时预约的目录。
            for scope in scopesByRoot[index] { try scope.revalidate() }
            let baseline = completed
            let report: SFTPClient.Progress = { [progress] bytes in
                progress.update(baseline.addingProgress(bytes))
            }
            let result: TransferResult
            if record.direction == .upload {
                result = try await client.upload(local: local, remote: root.remotePath, resolveConflict: { try await self.resolve($0) },
                                                 checkpoint: checkpoint, progress: report)
            } else {
                result = try await client.download(remote: root.remotePath, local: local, resolveConflict: { try await self.resolve($0) },
                                                   allowRootRename: root.allowRootRename, checkpoint: checkpoint, progress: report)
            }
            completed = completed.addingProgress(result.bytes)
            let (count, overflow) = skipped.addingReportingOverflow(result.skippedCount)
            guard !overflow else { throw ProfileError("跳过项目数量超出可用范围。") }
            skipped = count
        }
        return TransferResult(bytes: completed, skippedCount: skipped)
    }

    func successMessage(_ result: TransferResult) -> String {
        batch?.skippedCount += result.skippedCount
        let skipped = batch?.skippedCount ?? result.skippedCount
        let count = batch?.count ?? record.roots.count
        let done = batch.map { $0.completed + 1 } ?? count
        if skipped > 0 { return "已处理 \(done)/\(count) 项，跳过 \(skipped) 个同名项目" }
        if record.direction == .download, batch != nil || count > 1 { return "已下载 \(done)/\(count) 项" }
        return "传输完成"
    }
}
