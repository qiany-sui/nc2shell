import Foundation
import Nc2ShellCore

@MainActor
final class RemoteDownloadBatch {
    let directory: String
    let connectionID: UUID
    let locationRevision: UUID
    let count: Int
    let conflicts: TransferConflictPrompt
    var skippedCount = 0
    weak var model: RemoteFilesModel?
    private(set) var completed = 0
    private var started = false
    private var running = false
    private var failure: Error?
    private var pending: [TransferRequest] = []

    init(directory: String, connectionID: UUID, locationRevision: UUID, model: RemoteFilesModel, count: Int) {
        self.directory = directory; self.connectionID = connectionID; self.model = model; self.count = count
        self.locationRevision = locationRevision
        conflicts = model.directory.makeConflictPrompt()
    }

    func enqueue(_ file: RemoteFile, to target: URL, completion: @escaping (Error?) -> Void) {
        if let failure { completion(failure); return }
        do {
            guard let model, model.isConnected, connectionID == model.connectionID else {
                throw ProfileError("连接已变化，请重新拖出文件。")
            }
            if !started {
                guard model.directory.validateSelection(directory, connectionID, revision: locationRevision) else {
                    throw ProfileError(model.error ?? "目录已变化，请重新拖出文件。")
                }
                guard model.canDownload([file]) else {
                    throw ProfileError("当前正在读取目录或操作文件，或所选项目已变化，请完成后重试。")
                }
            }
            // Finder 逐项给出落点。后续请求先登记，即使首项尚未结束也能在中断后找回。
            let root = RecoverableTransfer.Root(localPath: target.path, remotePath: RemoteFile.join(directory, file.name), allowRootRename: false)
            let ticket = try model.scheduler.register(name: file.name, direction: .download, roots: [root], finder: true)
            started = true
            pending.append(TransferRequest(ticket: ticket) { [self] error in
                if let failure { completion(error ?? failure); return }
                if let error { stop(error) } else { completed += 1 }
                completion(error)
                running = false
                startNext()
            })
        } catch { stop(error); completion(error); return }
        startNext()
    }

    func stop(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        conflicts.cancel()
        let remaining = pending; pending.removeAll()
        Task {
            for request in remaining { await request.finish(error) }
        }
    }

    private func startNext() {
        guard !running, !pending.isEmpty else { return }
        guard let model else {
            stop(SFTPError.message("连接已关闭，请重新连接后拖出文件。")); return
        }
        running = true
        model.scheduler.enqueue(pending.removeFirst(), batch: self)
    }
}
