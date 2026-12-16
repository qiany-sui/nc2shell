import Foundation

struct TransferStagingError: LocalizedError {
    let id: UUID
    private let description: String
    var errorDescription: String? { description }

    init(_ cause: Error, record: TransferCheckpoint.Record) {
        id = record.id
        description = "\(cause.localizedDescription)\n目标：\(record.target)\n暂存：\(record.temporary)\n备份：\(record.backup)"
    }
}

struct TransferInstaller {
    let storage: TransferStorage
    let remote: Bool

    func install(_ staging: String, as target: String, backup: String, replacing previous: TransferCheckpoint.Snapshot?,
                 verifyInstalled: () throws -> Void, didRestore: () throws -> Void = {}) throws {
        var backupAttempted = false, installed = false
        do {
            if previous != nil {
                guard try storage.metadata(backup, remote: remote) == nil else { throw SFTPError.message("备份路径已存在。") }
                // 改名可能已执行但回复丢失，只在发起过备份之后才允许按原目标证据尝试恢复。
                backupAttempted = true
                try storage.move(target, to: backup, remote: remote)
            }
            try storage.move(staging, to: target, remote: remote)
            installed = true
            try verifyInstalled()
            if let previous {
                try storage.requireSnapshot(previous, at: backup, remote: remote, content: true)
                if remote { try storage.remoteFS.deleteTree(backup, depth: 0) }
                else { try FileManager.default.removeItem(atPath: backup) }
            }
        } catch {
            var restored = false
            if let previous, backupAttempted, !installed {
                do {
                    try storage.transport.checkCancellation()
                    if try storage.metadata(target, remote: remote) == nil {
                        try storage.requireSnapshot(previous, at: backup, remote: remote, content: true)
                        try storage.move(backup, to: target, remote: remote)
                        restored = true
                        try didRestore()
                    }
                } catch {
                    // 安装意图仍在时，恢复入口将保留现场，拒绝再次覆盖。
                    if restored { throw SFTPError.message("已恢复原目标，但无法保存恢复状态：\(error.localizedDescription)") }
                }
            }
            let state = restored ? "已恢复原目标。" : "安装结果需要检查确认。"
            throw SFTPError.message("\(error.localizedDescription)\n\(state)")
        }
    }
}
