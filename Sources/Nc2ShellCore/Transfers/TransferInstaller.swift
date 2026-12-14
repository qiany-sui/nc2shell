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
    enum Previous {
        case snapshot(TransferCheckpoint.Snapshot)
        case entry(RemoteFile)
    }

    let storage: TransferStorage
    let remote: Bool

    func install(_ staging: String, as target: String, backup: String, replacing previous: Previous?,
                 verifyInstalled: () throws -> Void = {}, didRestore: () throws -> Void = {}) throws {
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
                try verifyBackup(backup, previous: previous)
                if remote { try storage.remoteFS.deleteTree(backup, depth: 0) }
                else { try FileManager.default.removeItem(atPath: backup) }
            }
        } catch {
            var restored = false
            if let previous, backupAttempted, !installed {
                do {
                    try storage.transport.checkCancellation()
                    if try storage.metadata(target, remote: remote) == nil {
                        try verifyBackup(backup, previous: previous)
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
            let paths: String
            if case .entry = previous { paths = "\n目标：\(target)\n备份：\(backup)" }
            else { paths = "" }
            throw SFTPError.message("\(error.localizedDescription)\n\(state)\(paths)")
        }
    }

    private func verifyBackup(_ path: String, previous: Previous) throws {
        switch previous {
        case .snapshot(let expected):
            try storage.requireSnapshot(expected, at: path, remote: remote, content: true)
        case .entry(let entry):
            let current = try storage.remoteFS.stat(path)
            guard storage.remoteFS.matchesSelectedAttributes(entry, current: current) else {
                throw SFTPError.message("备份目标已变化，已停止处理：\(path)")
            }
        }
    }
}
