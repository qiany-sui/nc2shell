import Foundation
import Darwin
import CryptoKit

struct TransferPlan: Sendable {
    enum Collision: Sendable {
        case requireMissing
        case ask(TransferConflictResolver)
    }

    let source: String
    let requested: String
    let upload: Bool
    let canKeepBoth: Bool
    let collision: Collision
    let checkpoint: TransferCheckpoint?
}

/// 单次调用也需核对已安装的子项。无持久化要求时只在本次执行期间保留完成证据。
final class TransferJournal {
    typealias Record = TransferCheckpoint.Record
    let checkpoint: TransferCheckpoint?
    private var completed: [Data: Record] = [:]
    var downloadDirectories: [(path: String, identity: TransferCheckpoint.LocalIdentity)] = []

    init(_ checkpoint: TransferCheckpoint?) { self.checkpoint = checkpoint }

    var attributes: TransferAttributeOptions { checkpoint?.attributes ?? .init() }
    var records: [Record] { checkpoint?.records ?? Array(completed.values) }
    func record(_ key: String) -> Record? { checkpoint?.record(key) ?? completed[key.pathBytes] }
    func identifier(for key: String) -> UUID { checkpoint?.identifier(for: key) ?? UUID() }
    func onReusedBytes(_ count: UInt64) { checkpoint?.onReusedBytes(count) }

    func requireDownloadDirectories(using storage: TransferStorage) throws {
        for directory in downloadDirectories {
            try storage.requireLocalTemporary(directory.path, identity: directory.identity, directory: true)
        }
    }

    func save(_ record: Record, key: String) throws {
        if let checkpoint { try checkpoint.save(record, key: key) }
        else if record.phase == .complete { completed[key.pathBytes] = record }
    }

    // 无断点的下载失败时仅撤掉本次创建且仍能证明归属的内容。不能按名称递归删除陌生文件。
    func discardDownload(_ root: Record, storage: TransferStorage) -> Bool {
        guard checkpoint == nil, !root.upload, root.phase == .copying else { return false }
        func discard(_ record: Record, at path: String) throws -> Bool {
            guard let identity = record.localTemporaryIdentity else { return false }
            try requireDownloadDirectories(using: storage)
            try storage.requireParent(path, remote: false)
            let directory = record.sourceSnapshot.directory
            try storage.requireLocalTemporary(path, identity: identity, directory: directory)
            if directory {
                downloadDirectories.append((path, identity))
                defer { downloadDirectories.removeLast() }
                for name in (record.sourceSnapshot.children ?? [:]).keys {
                    let key = TransferCheckpoint.key(upload: false, source: RemoteFile.join(record.source, name),
                                                     requested: RemoteFile.join(record.temporary, name))
                    guard let child = completed[key.pathBytes] else { continue }
                    guard try discard(child, at: RemoteFile.join(path, name)) else { return false }
                }
                try storage.requireParent(path, remote: false)
                try requireDownloadDirectories(using: storage)
                return Darwin.rmdir(path) == 0
            }
            let handle = try storage.open(path, remote: false, writing: false, identity: identity)
            defer { try? storage.close(handle) }
            guard case .local(let file) = handle, try file.seekToEnd() == record.offset else { return false }
            if record.offset > 0 {
                try file.seek(toOffset: 0)
                var hash = SHA256()
                while let data = try file.read(upToCount: 32768), !data.isEmpty { hash.update(data: data) }
                guard storage.digest(hash) == record.prefixDigest else { return false }
            }
            try storage.requireParent(path, remote: false)
            try requireDownloadDirectories(using: storage)
            try storage.requireLocalTemporary(path, identity: identity)
            return Darwin.unlink(path) == 0
        }
        return (try? discard(root, at: root.temporary)) == true
    }
}
