import Foundation
import CryptoKit
import Darwin

extension TransferCheckpoint.Record {
    func validateInitialState() throws {
        guard phase == .prepared || phase == .merging || phase == .skipped,
              offset == 0, prefixDigest == nil, localTemporaryIdentity == nil else { throw TransferCheckpoint.Journal.invalid }
        try validateState()
    }
}

extension TransferCheckpoint {
    // 来源树和冲突选择只在创建文件记录时出现，后续阶段只更新可变的执行证据。
    struct RecordUpdate: Codable {
        let id: UUID
        let phase: Record.Phase
        let offset: UInt64
        let prefixDigest: String?
        let localTemporaryIdentity: LocalIdentity?
        let result: Snapshot?
        let bytes: UInt64
        let skipped: Int

        init(_ record: Record) {
            id = record.id
            phase = record.phase
            offset = record.offset
            prefixDigest = record.prefixDigest
            localTemporaryIdentity = record.localTemporaryIdentity
            result = record.result
            bytes = record.bytes
            skipped = record.skipped
        }

        func apply(to record: inout Record) throws {
            guard id == record.id, offset >= record.offset,
                  record.localTemporaryIdentity == nil || localTemporaryIdentity == record.localTemporaryIdentity else {
                throw Journal.invalid
            }
            switch (record.phase, phase) {
            case (.prepared, .copying), (.copying, .copying), (.copying, .installing),
                 (.installing, .copying), (.installing, .complete), (.merging, .complete): break
            default: throw Journal.invalid
            }
            record.phase = phase
            record.offset = offset
            record.prefixDigest = prefixDigest
            record.localTemporaryIdentity = localTemporaryIdentity
            record.result = result
            record.bytes = bytes
            record.skipped = skipped
            try record.validateState()
        }
    }

    enum Change: Codable {
        case snapshot(taskID: UUID, generation: UUID, document: Document)
        case roots([String: [String]])
        case create(Record)
        case update(RecordUpdate)
        case metadata(String, [String: MetadataProgress])
        case cleanup(TransferCleanupPlan)

        var copyingID: UUID? {
            if case .update(let state) = self, state.phase == .copying { return state.id }
            return nil
        }

        func replay(into document: inout Document, keys: inout [UUID: String], taskID: UUID) throws {
            guard document.cleanupPlan == nil else { throw Journal.invalid }
            switch self {
            case .snapshot: throw Journal.invalid
            case .roots(let roots):
                for (key, paths) in roots {
                    guard paths.count == 2, document.roots[key] == nil else { throw Journal.invalid }
                    document.roots[key] = paths
                }
            case .create(let record):
                let key = TransferCheckpoint.key(upload: record.upload, source: record.source, requested: record.requested)
                guard keys[record.id] == nil, document.records[key] == nil else { throw Journal.invalid }
                try record.validateInitialState()
                keys[record.id] = key
                document.records[key] = record
            case .update(let state):
                guard let key = keys[state.id], document.records[key] != nil else { throw Journal.invalid }
                try state.apply(to: &document.records[key]!)
            case .metadata(let root, let changes):
                guard document.attributes?.isEnabled == true, document.records[path: root]?.phase == .complete else {
                    throw Journal.invalid
                }
                if document.metadataProgress == nil { document.metadataProgress = [:] }
                var progress = document.metadataProgress?[path: root] ?? [:]
                for (key, step) in changes {
                    guard progress[key] != .complete || step == .complete else { throw Journal.invalid }
                    progress[key] = step
                }
                document.metadataProgress?[root] = progress
            case .cleanup(let plan):
                guard plan.taskID == taskID else { throw Journal.invalid }
                document.version = document.attributes == nil ? 2 : 3
                document.cleanupPlan = plan
            }
        }
    }

    struct Journal {
        struct Manifest: Codable {
            let version: Int
            let taskID: UUID
            let generation: UUID
            var sequence: Int
            var length: Int
            var tail: Data
            var digest: Data
        }

        private struct Entry: Codable {
            let sequence: Int
            let change: Change
        }

        static let invalid = ProfileError("检查点日志的归属、顺序或内容无效，已保留现场。")
        private var head: Manifest
        private var prefix = SHA256()
        private var revision: CheckpointFile.Revision?
        private var snapshotSize = 0
        private var copyingID: UUID?
        private(set) var retainedLog: URL?
        private let fileURL: URL

        var taskID: UUID { head.taskID }
        let logURL: URL

        static func logURL(for file: URL, generation: UUID) -> URL {
            file.deletingLastPathComponent().appendingPathComponent("checkpoint-\(generation).log", isDirectory: false)
        }

        func committedLog() throws -> CheckpointFile {
            guard head.length > 0, let revision, !extraBytes else {
                throw ProfileError("检查点日志含未确认的数据，已保留原件：\(logURL.path)")
            }
            return CheckpointFile(url: logURL, revision: revision, digest: Data(prefix.finalize()))
        }
        private var extraBytes: Bool { (revision?.size ?? 0) > head.length }

        init(fileURL: URL, taskID: UUID) {
            self.fileURL = fileURL
            let generation = UUID()
            logURL = Self.logURL(for: fileURL, generation: generation)
            head = Manifest(version: 4, taskID: taskID, generation: generation, sequence: -1,
                            length: 0, tail: Data(), digest: Data())
        }

        // 长度也纳入摘要，不能通过挪动提交边界把未发布的追加字节当成已确认进度。
        private func digest() -> Data {
            var hash = prefix
            hash.update(data: Data("\(head.length):".utf8))
            hash.update(data: head.tail)
            return Data(hash.finalize())
        }

        init(fileURL: URL, data: Data, document: inout Document) throws {
            let decoder = JSONDecoder()
            self.fileURL = fileURL
            head = try decoder.decode(Manifest.self, from: data)
            logURL = Self.logURL(for: fileURL, generation: head.generation)
            let folder = fileURL.deletingLastPathComponent()
            guard head.version == 4, head.taskID.uuidString == folder.lastPathComponent,
                  folder.deletingLastPathComponent().lastPathComponent == "v4", fileURL.lastPathComponent == "checkpoint.json",
                  head.sequence >= 0, head.sequence < Int.max, (0...CheckpointFile.limit).contains(head.length),
                  head.length + data.count <= CheckpointFile.limit else { throw Self.invalid }
            var content = Data()
            if let (bytes, info) = try CheckpointFile.read(logURL, maximumSize: CheckpointFile.limit - data.count) {
                guard bytes.count >= head.length else { throw Self.invalid }
                revision = info
                content = bytes.prefix(head.length)
                prefix.update(data: content)
            } else if head.length != 0 { throw Self.invalid }
            guard head.digest == digest() else { throw Self.invalid }
            content.append(head.tail)
            var keys: [UUID: String] = [:]
            var previous: Int?
            var start = content.startIndex
            while start < content.endIndex {
                guard let end = content[start...].firstIndex(of: 10), end > start else { throw Self.invalid }
                let entry = try decoder.decode(Entry.self, from: content[start..<end])
                guard entry.sequence >= 0, entry.sequence <= head.sequence else { throw Self.invalid }
                if let previous {
                    guard entry.sequence == previous + 1 else { throw Self.invalid }
                    try entry.change.replay(into: &document, keys: &keys, taskID: head.taskID)
                } else {
                    guard case let .snapshot(id, generation, saved) = entry.change,
                          id == head.taskID, generation == head.generation,
                          saved.cleanupPlan == nil || saved.cleanupPlan?.taskID == id else { throw Self.invalid }
                    document = saved
                    snapshotSize = end + 1
                    for (key, record) in document.records {
                        guard keys.updateValue(key, forKey: record.id) == nil else { throw Self.invalid }
                    }
                }
                if start == head.length { copyingID = entry.change.copyingID }
                else if end >= head.length { throw Self.invalid }
                previous = entry.sequence
                start = end + 1
            }
            guard previous == head.sequence else { throw Self.invalid }
        }

        func verify(full: Bool) throws {
            guard try CheckpointFile.Revision.named(logURL) == revision else { throw Self.invalid }
            if full, head.length > 0 {
                guard let (bytes, current) = try CheckpointFile.read(logURL), current == revision,
                      SHA256.hash(data: bytes.prefix(head.length)) == prefix.finalize() else { throw Self.invalid }
            }
        }

        // 同一文件复制期间，最后一条状态连同前缀摘要直接在小清单里原子替换。
        // 进入下一阶段才把这条状态追加到日志。上一个清单不引用任何未同步的数据。
        mutating func commit(_ change: Change?, snapshot: () -> Document, encoder: JSONEncoder, original: Data?) throws -> Data {
            let previous = self
            guard head.sequence < Int.max - 1, try CheckpointFile.read(fileURL)?.0 == original else { throw Self.invalid }
            var compact = extraBytes || head.length > max(256 * 1024, snapshotSize * 2)
            var encoded = try encode(change, snapshot: snapshot, encoder: encoder, compact: compact)
            // 追加完成到发布清单之间仍可能中断，此时必须能按旧清单重新打开整个日志。
            if !compact, head.length + max(original?.count ?? 0, encoded.manifest.count) > CheckpointFile.limit {
                self = previous
                compact = true
                encoded = try encode(change, snapshot: snapshot, encoder: encoder, compact: true)
            }
            let (data, append) = encoded
            guard head.length + data.count <= CheckpointFile.limit else {
                throw ProfileError("续传检查点过大，已保留上一次记录并停止传输。")
            }
            if case .cleanup = change { try previous.verify(full: true) }
            else { try previous.verify(full: compact) }
            if !append.isEmpty { try appendAndSync(append) }
            if compact {
                try verify(full: true)
                try previous.verify(full: true)
            }
            if !append.isEmpty || compact {
                guard try CheckpointFile.read(fileURL)?.0 == original else { throw Self.invalid }
                try verify(full: false)
            }
            try data.write(to: fileURL, options: .atomic)
            if compact, previous.revision != nil {
                // 新一代已经发布。旧代有未提交尾部、身份变化或无法移除时，保留位置供用户核对。
                if previous.extraBytes || !publishedDurably(data) || (try? previous.verify(full: true)) == nil ||
                    Darwin.unlink(previous.logURL.path) != 0 {
                    retainedLog = previous.logURL
                }
            }
            return data
        }

        // 旧日志是上一个清单的唯一数据来源。清单和目录项都同步后才能回收它。
        private func publishedDurably(_ data: Data) -> Bool {
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            let file = Darwin.open(fileURL.path, flags)
            guard file >= 0 else { return false }
            defer { _ = Darwin.close(file) }
            let folder = Darwin.open(fileURL.deletingLastPathComponent().path, flags | O_DIRECTORY)
            guard folder >= 0 else { return false }
            defer { _ = Darwin.close(folder) }
            return fsync(file) == 0 && fsync(folder) == 0 &&
                (try? CheckpointFile.read(fileURL)?.0) == data && (try? verify(full: true)) != nil
        }

        private mutating func encode(_ change: Change?, snapshot: () -> Document, encoder: JSONEncoder,
                                     compact: Bool) throws -> (manifest: Data, append: Data) {
            let sequence = head.sequence
            if compact { self = Journal(fileURL: fileURL, taskID: head.taskID) }
            let entryChange: Change
            if head.sequence == -1 {
                entryChange = .snapshot(taskID: head.taskID, generation: head.generation, document: snapshot())
            } else if let change { entryChange = change }
            else { throw Self.invalid }
            let replacing = copyingID != nil && copyingID == entryChange.copyingID
            head.sequence = sequence + (replacing ? 0 : 1)
            var frame = try encoder.encode(Entry(sequence: head.sequence, change: entryChange))
            frame.append(10)
            if case .snapshot = entryChange { snapshotSize = frame.count }
            var append = replacing ? Data() : head.tail
            if frame.count <= 2048 {
                head.tail = frame
                copyingID = entryChange.copyingID
            } else {
                append.append(frame)
                head.tail = Data()
                copyingID = nil
            }
            if !append.isEmpty {
                prefix.update(data: append)
                head.length += append.count
            }
            head.digest = digest()
            return (try encoder.encode(head), append)
        }

        private mutating func appendAndSync(_ bytes: Data) throws {
            let flags = O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            let fd = Darwin.open(logURL.path, revision == nil ? flags | O_CREAT | O_EXCL : flags, 0o600)
            guard fd >= 0 else { throw ProfileError("无法打开检查点日志：\(logURL.path)") }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            let before = try CheckpointFile.Revision.opened(fd)
            guard before.size == head.length - bytes.count, revision == nil || before == revision,
                  try CheckpointFile.Revision.named(logURL) == before else { throw Self.invalid }
            try file.write(contentsOf: bytes)
            try file.synchronize()
            let after = try CheckpointFile.Revision.opened(fd)
            guard after.size == head.length, try CheckpointFile.Revision.named(logURL) == after else { throw Self.invalid }
            revision = after
        }
    }
}
