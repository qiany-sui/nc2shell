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

struct TransferPaths: Sendable {
    typealias Scope = TransferPathReservations.Scope
    // 串行采集并按提交顺序交给主线程，避免不同窗格中较小的任务先占用相同目标。
    static let queue = DispatchQueue(label: "nc2shell.transfer-paths", qos: .userInitiated)
    let localPaths: [String]
    let localURLs: [URL]
    let scopesByRoot: [[Scope]]
    let scopes: TransferPathReservations.ScopeSet

    init(record: RecoverableTransfer, confirmedDestination: URL?) throws {
        if let confirmedDestination {
            guard record.roots.count == 1,
                  confirmedDestination.standardizedFileURL.resolvingSymlinksInPath() ==
                    URL(fileURLWithPath: record.roots[0].localPath).standardizedFileURL.resolvingSymlinksInPath() else {
                throw ProfileError("Finder 断点与原下载位置绑定，请重新确认原目标后续传；更换目标请重新下载。")
            }
        }
        localPaths = record.roots.map { TransferCheckpoint.canonicalLocal($0.localPath) }
        localURLs = record.roots.map { URL(fileURLWithPath: $0.localPath) }
        scopesByRoot = try record.roots.map { try Scope.capture(roots: [$0], upload: record.direction == .upload) }
        let all = scopesByRoot.flatMap { $0 }
        scopes = .init(all)
        for scope in all { try scope.revalidate() }
    }

    func revalidate(root index: Int? = nil) async throws {
        let selected = index.map { scopesByRoot[$0...$0] } ?? scopesByRoot[...]
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(with: Result {
                    for group in selected {
                        for scope in group { try scope.revalidate() }
                    }
                })
            }
        }
    }
}

@MainActor
final class TransferJob {
    let request: TransferRequest
    let item: TransferQueueItem
    private let progress: TransferProgress
    let batch: RemoteDownloadBatch?
    var paths: TransferPaths?
    var stoppedWhilePreparing: Error?
    var pausedInQueue = false
    let conflicts: TransferConflictPrompt
    var client: SFTPClient?
    private(set) var cancelRequested = false
    private(set) var retainedLog: URL?
    private var record: RecoverableTransfer { request.ticket.record }

    init(request: TransferRequest, directory: RemoteBrowserModel, batch: RemoteDownloadBatch?) {
        self.request = request
        self.batch = batch
        let record = request.ticket.record
        let upload = record.direction == .upload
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

    func estimate(_ client: SFTPClient, paths: TransferPaths) async throws -> UInt64? {
        if record.direction == .upload {
            return try await client.estimateUploadBytes(paths.localURLs)
        }
        return try await client.estimateDownloadBytes(record.roots.map(\.remotePath))
    }

    private func resolve(_ conflict: TransferConflict) async throws -> TransferConflictChoice {
        progress.flush()
        item.isWaitingForConflict = true; item.resetSpeed()
        defer { item.isWaitingForConflict = false; item.resetSpeed() }
        return try await conflicts.resolve(conflict)
    }

    func transfer(_ client: SFTPClient, paths: TransferPaths, requireCurrent: () throws -> Void,
                  onPosition: () -> Void) async throws -> TransferResult {
        let checkpoint = try await request.ticket.manager.checkpoint(request.ticket, binding: paths.localPaths) { [progress] in progress.reuse($0) }
        defer { retainedLog = checkpoint.retainedLog }
        defer { progress.flush() }
        var completed: UInt64 = 0, skipped = 0
        for (index, root) in record.roots.enumerated() {
            // 上一项可能长时间等待冲突选择。每个根开始前再次检查预约目录和当前连接。
            try requireCurrent()
            try await paths.revalidate(root: index)
            try requireCurrent()
            let local = paths.localURLs[index]
            let name = record.direction == .upload ? local.lastPathComponent : (root.remotePath as NSString).lastPathComponent
            item.position = .init(name: name, index: (batch?.completed ?? index) + 1, count: batch?.count ?? record.roots.count)
            onPosition()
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
