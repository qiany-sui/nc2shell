import Foundation
import Darwin
import CryptoKit

struct TransferEngine: Sendable {
    typealias Progress = SFTPClient.Progress
    typealias Snapshot = TransferCheckpoint.Snapshot
    typealias Record = TransferCheckpoint.Record

    let storage: TransferStorage
    var remoteFS: RemoteFileSystem { storage.remoteFS }
    var transport: SFTPTransport { storage.transport }

    func execute(_ plan: TransferPlan, progress: @escaping Progress) async throws -> TransferResult {
        try await transport.perform {
            try Execution(engine: self, plan: plan, progress: progress).run()
        }
    }
}

extension TransferEngine {
    // 每个根项目独享一次执行的累计进度与检查点。所有访问都在对应 SFTP 通道的串行队列上。
    final class Execution {
        private let engine: TransferEngine
        private let plan: TransferPlan
        private let progress: Progress
        private let journal: TransferJournal
        private var bytes: UInt64 = 0
        private var skipped = 0
        private var upload: Bool { plan.upload }
        private var storage: TransferStorage { engine.storage }
        private var transport: SFTPTransport { engine.transport }

        init(engine: TransferEngine, plan: TransferPlan, progress: @escaping Progress) {
            self.engine = engine
            self.plan = plan
            self.progress = progress
            journal = TransferJournal(plan.checkpoint)
        }

        func run() throws -> TransferResult {
            let canKeepBoth = plan.canKeepBoth
            try plan.checkpoint?.begin(); defer { plan.checkpoint?.end() }
            try plan.checkpoint?.requireResumable()
            let originalSource = plan.source, originalTarget = plan.requested
            let source = upload ? TransferCheckpoint.canonicalLocal(originalSource) : originalSource
            let requested = upload ? originalTarget : TransferCheckpoint.canonicalLocal(originalTarget)
            try plan.checkpoint?.bindRoot(source: originalSource, requested: originalTarget, upload: upload, resolvedSource: source, resolvedTarget: requested)
            let key = TransferCheckpoint.key(upload: upload, source: source, requested: requested)
            do {
                if let checkpoint = plan.checkpoint, checkpoint.metadataProgress(for: key) != nil, let completed = checkpoint.record(key) {
                    guard completed.canKeepBoth == canKeepBoth, completed.sourceSnapshot.resumable else {
                        throw SFTPError.message("来源缺少大小/修改时间，或目标改名策略已变化，不能安全恢复属性：\(source)")
                    }
                    try storage.requireSnapshot(completed.sourceSnapshot, at: source, remote: !upload, content: upload)
                    try engine.finishTransferMetadata(completed, checkpoint: checkpoint)
                    bytes = completed.bytes; skipped = completed.skipped
                    checkpoint.onReusedBytes(bytes); progress(bytes)
                } else {
                    try transferNode(source: source, requested: requested, canKeepBoth: canKeepBoth, depth: 0)
                    if let checkpoint = plan.checkpoint, checkpoint.attributes.isEnabled, let completed = checkpoint.record(key), completed.phase == .complete {
                        try engine.finishTransferMetadata(completed, checkpoint: checkpoint)
                    }
                }
            } catch {
                if let record = journal.record(key),
                   record.phase != .complete,
                   (error as? TransferStagingError)?.id != record.id {
                    throw TransferStagingError(error, record: record)
                }
                throw error
            }
            return TransferResult(bytes: bytes, skippedCount: skipped)
        }

        func transferNode(source: String, requested: String, canKeepBoth: Bool, depth: Int, mergeParent: Snapshot? = nil) throws {
            try transport.checkCancellation()
            guard depth < 64 else { throw SFTPError.message("文件夹嵌套超过 64 层。") }
            try RemoteFile.validateName((requested as NSString).lastPathComponent)
            let key = TransferCheckpoint.key(upload: upload, source: source, requested: requested)
            guard let currentSource = try storage.snapshot(source, remote: !upload, content: upload, depth: depth, includePermissions: journal.attributes.isEnabled) else {
                throw SFTPError.message("续传来源不存在：\(source)")
            }
            let saved = journal.record(key)
            var record = try resolve(saved, source: source, requested: requested, currentSource: currentSource,
                                     canKeepBoth: canKeepBoth, depth: depth, key: key, mergeParent: mergeParent)
            do {
                let initialBytes = bytes, initialSkipped = skipped
                switch record.phase {
                case .installing:
                    throw SFTPError.message("上次安装结果不明，已停止续传，请先检查目标、暂存及备份。")
                case .complete:
                    try storage.requireSnapshot(record.result, at: record.target, remote: upload, content: true)
                    let (total, overflow) = bytes.addingReportingOverflow(record.bytes)
                    let (count, tooMany) = skipped.addingReportingOverflow(record.skipped)
                    guard !overflow, !tooMany else { throw SFTPError.message("检查点累计进度超出可用范围。") }
                    bytes = total
                    skipped = count
                    journal.onReusedBytes(record.bytes)
                    progress(bytes)
                    return
                case .skipped:
                    // 本次选择刚刚完成内容复核。只有从检查点复用选择时才需要重新取得快照。
                    if saved != nil { try storage.requireSnapshot(record.previous, at: record.target, remote: upload, content: true) }
                    guard skipped < Int.max else { throw SFTPError.message("跳过项目数量超出可用范围。") }
                    skipped += 1
                    return
                case .merging:
                    try merge(record, depth: depth)
                case .prepared, .copying:
                    // 首次覆盖刚在冲突答复后完整复核了旧目标，续传及改名目标必须独立核对。
                    if saved != nil || record.choice != .replace {
                        try storage.requireSnapshot(record.previous, at: record.target, remote: upload, content: true)
                    }
                    try stageAndInstall(&record, key: key, depth: depth)
                }
                try storage.requireSnapshot(currentSource, at: source, remote: !upload, content: upload)
                if record.choice == .merge {
                    guard let result = try storage.snapshot(record.target, remote: upload, content: true, depth: depth, includePermissions: journal.attributes.isEnabled) else {
                        throw SFTPError.message("合并目标已变化。")
                    }
                    record.result = result
                }
                record.bytes = bytes - initialBytes; record.skipped = skipped - initialSkipped
                record.phase = .complete; try journal.save(record, key: key)
            } catch {
                if journal.discardDownload(record, storage: storage) { throw error }
                throw TransferStagingError(error, record: record)
            }
        }

        private func resolve(_ saved: Record?, source: String, requested: String, currentSource: Snapshot,
                             canKeepBoth: Bool, depth: Int, key: String, mergeParent: Snapshot?) throws -> Record {
            if let saved {
                guard saved.canKeepBoth == canKeepBoth, saved.sourceSnapshot.resumable,
                      saved.sourceSnapshot == currentSource else { throw SFTPError.message("来源已变化或缺少大小/修改时间，不能安全续传：\(source)") }
                try saved.validateTarget()
                return saved
            }
            if case .requireMissing = plan.collision {
                try storage.requireParent(requested, remote: upload)
                if upload { try engine.remoteFS.requireMissing(requested) }
                else if try storage.localItem(URL(fileURLWithPath: requested)) != nil {
                    throw SFTPError.message("本地已存在同名文件或目录，请换一个名称。")
                }
            }
            let previous = try storage.snapshot(requested, remote: upload, content: true, depth: depth, includePermissions: journal.attributes.isEnabled)
            if let mergeParent, mergeParent.children?[path: (requested as NSString).lastPathComponent] != previous {
                throw SFTPError.message("合并目标目录成员已变化：\(requested)")
            }
            var target = requested, existing = previous
            var choice: Record.Choice = .new
            if let previous {
                guard case .ask(let resolver) = plan.collision else { throw SFTPError.message("目标已存在，请更换名称。") }
                let conflict = TransferConflict(
                    sourcePath: source, destinationPath: requested,
                    sourceIsDirectory: currentSource.directory, destinationIsDirectory: previous.directory,
                    canKeepBoth: canKeepBoth,
                    sourceSize: currentSource.directory ? nil : currentSource.size,
                    destinationSize: previous.directory ? nil : previous.size,
                    sourceModifiedTime: currentSource.directory ? nil : TransferStorage.conflictModificationTime(currentSource.modified),
                    destinationModifiedTime: previous.directory ? nil : TransferStorage.conflictModificationTime(previous.modified)
                )
                let selected = try TransferConflictPolicy(transport: transport).resolve(conflict, with: resolver)
                try storage.requireSnapshot(currentSource, at: source, remote: !upload, content: upload)
                try storage.requireSnapshot(previous, at: requested, remote: upload, content: true)
                switch selected {
                case .replace: choice = .replace
                case .skip: choice = .skip
                case .merge: choice = .merge
                case .keepBoth:
                    choice = .keepBoth
                    let names = CopyName((requested as NSString).lastPathComponent, directory: currentSource.directory)
                    target = try names.available(in: storage.parent(requested)) { try storage.metadata($0, remote: upload) != nil }
                    existing = nil
                case .cancel: throw SFTPError.message("传输已取消。")
                }
            }
            var record = Record(id: journal.identifier(for: key), source: source, requested: requested, upload: upload, canKeepBoth: canKeepBoth,
                                  sourceSnapshot: currentSource, target: target, previous: existing, choice: choice)
            if choice == .skip { record.phase = .skipped; record.skipped = 1 }
            if choice == .merge { record.phase = .merging }
            try journal.save(record, key: key)
            return record
        }

        private func merge(_ record: Record, depth: Int) throws {
            let source = record.source, currentSource = record.sourceSnapshot
            guard let current = try storage.metadata(record.target, remote: upload), current.directory,
                  upload || current.inode == record.previous?.inode else { throw SFTPError.message("合并目标目录已变化。") }
            var allowed = Set((record.previous?.children ?? [:]).keys).union((currentSource.children ?? [:]).keys)
            for child in journal.records where storage.parent(child.requested).utf8.elementsEqual(record.target.utf8) {
                allowed.formUnion([child.target, child.temporary, child.backup].map { ($0 as NSString).lastPathComponent })
            }
            guard try storage.names(record.target, remote: upload).allSatisfy(allowed.containsPath) else { throw SFTPError.message("合并目标目录成员已变化。") }
            // 非来源成员不会被本任务修改；恢复前必须仍保持原内容。
            for (name, old) in record.previous?.children ?? [:] where currentSource.children?[path: name] == nil {
                try storage.requireSnapshot(old, at: RemoteFile.join(record.target, name), remote: upload, content: true)
            }
            for name in (currentSource.children ?? [:]).keys.sorted() {
                let childSource = RemoteFile.join(source, name), childTarget = RemoteFile.join(record.target, name)
                try transferNode(source: childSource, requested: childTarget, canKeepBoth: true, depth: depth + 1, mergeParent: record.previous)
            }
        }

        private func stageAndInstall(_ record: inout Record, key: String, depth: Int) throws {
            let source = record.source, currentSource = record.sourceSnapshot
            try journal.requireDownloadDirectories(using: storage)
            if record.phase == .prepared {
                guard try storage.metadata(record.temporary, remote: upload) == nil else {
                    throw SFTPError.message("暂存创建结果不明，不能覆盖现有内容。")
                }
                if currentSource.directory {
                    if upload { try engine.remoteFS.makeDirectory(record.temporary) }
                    else {
                        guard mkdir(record.temporary, 0o700) == 0 else { throw SFTPError.message("无法创建下载暂存目录。") }
                        record.localTemporaryIdentity = try storage.localDirectoryIdentity(record.temporary)
                    }
                } else {
                    let created = try storage.open(record.temporary, remote: upload, writing: true, create: true)
                    defer { try? storage.close(created) }
                    if case .local(let file) = created { record.localTemporaryIdentity = try storage.localIdentity(file) }
                }
                record.phase = .copying; try journal.save(record, key: key)
            }
            if currentSource.directory {
                if !upload {
                    let identity = try record.downloadDirectoryIdentity()
                    try storage.requireLocalTemporary(record.temporary, identity: identity, directory: true)
                    journal.downloadDirectories.append((record.temporary, identity))
                }
                defer { if !upload { journal.downloadDirectories.removeLast() } }
                let expectedNames = Set((currentSource.children ?? [:]).keys)
                let childTemporaryNames = journal.records.filter { storage.parent($0.temporary).utf8.elementsEqual(record.temporary.utf8) }.map { ($0.temporary as NSString).lastPathComponent }
                let allowed = expectedNames.union(childTemporaryNames)
                guard try storage.names(record.temporary, remote: upload).allSatisfy(allowed.containsPath) else { throw SFTPError.message("续传暂存目录成员已变化。") }
                for name in expectedNames.sorted() {
                    try journal.requireDownloadDirectories(using: storage)
                    let childSource = RemoteFile.join(source, name), childTarget = RemoteFile.join(record.temporary, name)
                    if journal.record(TransferCheckpoint.key(upload: upload, source: childSource, requested: childTarget)) == nil,
                       try storage.metadata(childTarget, remote: upload) != nil {
                        throw SFTPError.message("续传暂存目录出现未经确认的内容：\(childTarget)")
                    }
                    try transferNode(source: childSource, requested: childTarget, canKeepBoth: true, depth: depth + 1)
                }
            } else {
                try engine.transferFile(&record, key: key, journal: journal, bytes: &bytes, progress: progress)
            }
            try storage.requireSnapshot(currentSource, at: source, remote: !upload, content: upload)
            try storage.requireSnapshot(record.previous, at: record.target, remote: upload, content: true)
            let staging = upload ? nil : try verifiedDownload(record, at: record.temporary, depth: depth)
            try transport.checkCancellation()
            // 先持久化安装意图，任何 rename 的响应丢失都不能在重试时盲目覆盖。
            record.phase = .installing; try journal.save(record, key: key)
            try TransferInstaller(storage: storage, remote: upload).install(
                record.temporary, as: record.target, backup: record.backup,
                replacing: record.previous
            ) {
                // 安装后再次核对，确认新内容前保留旧目标备份。
                if let staging {
                    let installed = try verifiedDownload(record, at: record.target, depth: depth)
                    guard installed == staging else { throw SFTPError.message("下载目标在安装时已变化。") }
                    record.result = installed
                } else {
                    // 在备份仍可用时核对实际覆盖的内容。整目录替换只在替换根回读一次。
                    let verifyContent = record.choice == .replace
                    guard let installed = try storage.snapshot(record.target, remote: true, content: verifyContent,
                                                               depth: depth, includePermissions: journal.attributes.isEnabled) else {
                        throw SFTPError.message("上传目标在安装后已变化。")
                    }
                    record.result = try Self.remoteResult(currentSource, installed: installed, verifyContent: verifyContent)
                }
            } didRestore: {
                record.phase = .copying
                record.result = nil
                try journal.save(record, key: key)
            }
        }

        private func verifiedDownload(_ record: Record, at path: String, depth: Int) throws -> Snapshot {
            try journal.requireDownloadDirectories(using: storage)
            guard let identity = record.localTemporaryIdentity else { throw SFTPError.message("缺少下载暂存身份：\(path)") }
            try storage.requireLocalTemporary(path, identity: identity, directory: record.sourceSnapshot.directory)
            guard let snapshot = try storage.snapshot(path, remote: false, content: true, depth: depth, includePermissions: journal.attributes.isEnabled),
                  snapshot.directory == record.sourceSnapshot.directory else { throw SFTPError.message("下载暂存类型已变化。") }
            if snapshot.directory {
                guard let children = snapshot.children, let expected = record.sourceSnapshot.children,
                      children.count == expected.count else { throw SFTPError.message("下载暂存目录成员已变化。") }
                for name in expected.keys {
                    let key = TransferCheckpoint.key(upload: false, source: RemoteFile.join(record.source, name),
                                                     requested: RemoteFile.join(record.temporary, name))
                    guard let child = journal.record(key), let result = child.result, child.phase == .complete,
                          children[path: name] == result else { throw SFTPError.message("已下载的目录成员校验失败：\(name)") }
                }
            } else {
                let digest = record.offset == 0 ? storage.digest(SHA256()) : record.prefixDigest
                guard snapshot.size == record.offset, snapshot.digest == digest else {
                    throw SFTPError.message("下载内容校验失败，暂存文件已变化：\(path)")
                }
            }
            return snapshot
        }

        static func remoteResult(_ source: Snapshot, installed: Snapshot, verifyContent: Bool) throws -> Snapshot {
            guard source.directory == installed.directory else { throw SFTPError.message("远端目标类型已变化。") }
            var result = installed
            if source.directory {
                guard let expected = source.children, let actual = installed.children, expected.count == actual.count else {
                    throw SFTPError.message("远端目标目录成员已变化。")
                }
                var children: [String: Snapshot] = [:]
                for (name, child) in expected {
                    guard let item = actual[path: name] else { throw SFTPError.message("远端目标目录成员已变化。") }
                    children[name] = try remoteResult(child, installed: item, verifyContent: verifyContent)
                }
                result.children = children
            } else {
                guard let digest = source.digest, installed.size == nil || source.size == installed.size else {
                    throw SFTPError.message("远端目标长度已变化。")
                }
                if verifyContent {
                    guard installed.digest == digest else { throw SFTPError.message("远端目标内容校验失败，已停止删除备份。") }
                } else {
                    result.digest = digest
                }
            }
            return result
        }
    }
}
