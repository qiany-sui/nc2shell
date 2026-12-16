import CryptoKit
import Darwin
import Foundation

// 只由 test-recovery.py 在隔离子进程中编译和调用。退出点仅插入临时副本。
@main
enum RecoveryProbe {
    static func main() {
        do { try exercise() }
        catch {
            FileHandle.standardError.write(Data("\(CommandLine.arguments[2]) 失败，\(error.localizedDescription)\n".utf8))
            Darwin.exit(1)
        }
    }

    private static func exercise() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        precondition(root.deletingLastPathComponent().lastPathComponent.hasPrefix("nc2shell-recovery-test-")
                     && ["sample", "short"].contains(root.lastPathComponent))
        let mode = CommandLine.arguments[2]
        let store = TransferRecoveryStore(directoryURL: root)
        if mode == "seed" || mode == "short" {
            try seed(store, shortWrite: mode == "short")
            return
        }
        if mode == "orphan" || mode == "cleanup" {
            if mode == "cleanup" {
                let tasks = try store.load()
                precondition(tasks.count == 1)
                try store.remove(tasks[0].id)
            }
            let candidates = try store.orphanedMetadata()
            precondition(candidates.count == 1 && candidates[0].details.count == (mode == "cleanup" ? 2 : 1))
            try store.removeOrphanedMetadata(expected: candidates[0])
            precondition(mode == "orphan")
            return
        }

        let tasks = try store.load()
        precondition(tasks.count == 1)
        let task = tasks[0]
        if mode == "locked" {
            do {
                try store.remove(task.id)
                preconditionFailure("持锁期间不能移除任务")
            } catch { return }
        }
        let checkpoint = try store.checkpoint(for: task)
        if mode == "retry" {
            precondition(checkpoint.records.isEmpty)
            try checkpoint.bindRoots(for: task, localPaths: [task.roots[0].localPath])
            precondition(checkpoint.retainedLog != nil)
            try store.checkpoint(for: task).verifyUnchanged()
            return
        }
        try checkpoint.begin()
        defer { checkpoint.end() }
        guard var record = checkpoint.records.first, checkpoint.records.count == 1,
              record.offset == 32768, checkpoint.cleanupPlan == nil else { preconditionFailure("提交边界不符") }
        switch mode {
        case "advance":
            precondition(record.phase == .copying)
            record.phase = .installing
            let key = TransferCheckpoint.key(upload: true, source: record.source, requested: record.requested)
            try checkpoint.save(record, key: key)
            preconditionFailure("未触发预期的进程中断")
        case "full":
            do {
                try checkpoint.markCleanupStarted(.init(taskID: task.id, items: []))
                preconditionFailure("写入失败时不应发布清理意图")
            } catch {
                precondition(error.localizedDescription.contains(CocoaError(.fileWriteOutOfSpace).localizedDescription))
                precondition(checkpoint.cleanupPlan == nil)
            }
        default:
            precondition(record.phase.rawValue == mode)
            try checkpoint.verifyUnchanged()
        }
    }

    private static func seed(_ store: TransferRecoveryStore, shortWrite: Bool) throws {
        let source = "/local"
        // 让合并后的快照超出清单内嵌上限，实际生成独立日志。
        let target = "/folder/" + String(repeating: String(repeating: "x", count: 90) + "/", count: 9) + "sample"
        let task = RecoverableTransfer(account: .init(profile: .init(name: "test", host: "example.test")),
                                       name: "synthetic", direction: .upload, roots: [.init(localPath: source, remotePath: target)])
        try store.register(task)
        let checkpoint = try store.checkpoint(for: task)
        if shortWrite {
            // 限制只影响这个即将退出的子进程，模拟日志写到一半时空间耗尽。
            signal(SIGXFSZ, SIG_IGN)
            var limit = rlimit()
            precondition(getrlimit(RLIMIT_FSIZE, &limit) == 0)
            limit.rlim_cur = 17
            precondition(setrlimit(RLIMIT_FSIZE, &limit) == 0)
            do { try checkpoint.bindRoots(for: task, localPaths: [source]) }
            catch { Darwin._exit(64) }
            preconditionFailure("短写不应成功")
        }
        try checkpoint.bindRoots(for: task, localPaths: [source])
        try checkpoint.begin()
        defer { checkpoint.end() }
        let key = TransferCheckpoint.key(upload: true, source: source, requested: target)
        let digest = SHA256.hash(data: Data(repeating: 0x55, count: 32768)).map { String(format: "%02x", $0) }.joined()
        var record = TransferCheckpoint.Record(id: checkpoint.identifier(for: key), source: source, requested: target, upload: true,
                                               canKeepBoth: true, sourceSnapshot: .init(directory: false, size: 32768, modified: 100, digest: digest),
                                               target: target, choice: .new)
        try checkpoint.save(record, key: key)
        record.phase = .copying
        record.offset = 32768
        record.prefixDigest = digest
        try checkpoint.save(record, key: key)
    }
}
