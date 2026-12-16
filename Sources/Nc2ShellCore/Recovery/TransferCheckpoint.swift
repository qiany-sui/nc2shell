import Foundation
import Darwin
import CryptoKit

/// 一个队列任务共用一份检查点；回调报告本次调用确认复用的增量字节，不计入网络速度。
public final class TransferCheckpoint: @unchecked Sendable {
    public let fileURL: URL
    let onReusedBytes: @Sendable (UInt64) -> Void
    private let lock = NSLock()
    private var fileLock: StorageFileLock?
    private var original: Data?
    private var document = Document()
    private var journal: Journal?
    package private(set) var retainedLog: URL?
    private var requestedAttributes: TransferAttributeOptions?
    private var metadataKeys: (root: String, allowed: Set<String>)?

    struct Snapshot: Codable, Equatable {
        var directory: Bool
        var size: UInt64?
        var modified: Double?
        var inode: UInt64?
        var digest: String?
        var children: [String: Snapshot]?
        var mode: UInt32?
        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.directory == rhs.directory, lhs.size == rhs.size, lhs.modified == rhs.modified,
                  lhs.inode == rhs.inode, lhs.digest == rhs.digest, lhs.mode == rhs.mode,
                  lhs.children?.count == rhs.children?.count else { return false }
            return lhs.children?.allSatisfy { rhs.children?[path: $0.key] == $0.value } ?? true
        }

        var resumable: Bool { directory ? (children?.values.allSatisfy(\.resumable) ?? false) : size != nil && modified != nil }
    }

    struct LocalIdentity: Codable, Equatable {
        let device: UInt64
        let inode: UInt64
    }

    enum MetadataProgress: String, Codable { case applying, complete }

    struct Record: Codable {
        enum Phase: String, Codable { case prepared, copying, merging, installing, complete, skipped }
        enum Choice: String, Codable { case new, replace, keepBoth, merge, skip }


        let id: UUID
        let source: String
        let requested: String
        let upload: Bool
        let canKeepBoth: Bool
        let sourceSnapshot: Snapshot
        var target: String
        var previous: Snapshot?
        var choice: Choice
        var phase: Phase = .prepared
        var offset: UInt64 = 0
        var prefixDigest: String?
        var localTemporaryIdentity: LocalIdentity?
        var result: Snapshot?
        var bytes: UInt64 = 0
        var skipped: Int = 0
        var temporary: String { Self.join(Self.parent(target), ".nc2shell-\(upload ? "upload" : "download")-\(id.uuidString)") }
        var backup: String { Self.join(Self.parent(target), ".nc2shell-backup-\(id.uuidString)") }

        func downloadDirectoryIdentity() throws -> LocalIdentity {
            // 旧任务没有创建时的证据，不能用续传或清理时看到的同名目录补录。
            guard let localTemporaryIdentity else {
                throw SFTPError.message("缺少下载暂存目录的原始身份，已保留现场，请核对后重新下载：\(temporary)")
            }
            return localTemporaryIdentity
        }

        func validateTarget() throws {
            let samePath = requested.utf8.elementsEqual(target.utf8)
            if choice != .keepBoth {
                guard samePath else { throw SFTPError.message("目标不匹配") }
                return
            }
            let names = CopyName((requested as NSString).lastPathComponent, directory: sourceSnapshot.directory)
            guard canKeepBoth, Self.parent(target).utf8.elementsEqual(Self.parent(requested).utf8),
                  names.matches((target as NSString).lastPathComponent),
                  target.utf8.elementsEqual(Self.join(Self.parent(requested), (target as NSString).lastPathComponent).utf8) else {
                throw SFTPError.message("检查点的保留两份目标无效。")
            }
        }

        func validateState() throws {
            guard skipped >= 0, (phase == .complete) == (result != nil),
                  (choice == .skip) == (phase == .skipped),
                  (phase != .merging || choice == .merge),
                  (choice != .merge || (sourceSnapshot.directory && previous?.directory == true &&
                                        (phase == .merging || phase == .complete))),
                  (choice == .new || choice == .keepBoth) == (previous == nil),
                  (sourceSnapshot.directory ? offset == 0 : sourceSnapshot.size.map { offset <= $0 } ?? true) else {
                throw SFTPError.message("检查点的阶段、冲突选择或文件偏移无效。")
            }
            try validateTarget()
        }

        static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        static func join(_ path: String, _ name: String) -> String { path == "/" ? "/" + name : path + "/" + name }
    }

    // v1–v3 原地写回，只有新登记的 v4 任务使用增量存储。
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    struct Document: Codable {
        var version = 1
        var records: [String: Record] = [:]
        var roots: [String: [String]] = [:]
        var cleanupPlan: TransferCleanupPlan?
        var attributes: TransferAttributeOptions?
        var metadataProgress: [String: [String: MetadataProgress]]?

        mutating func mergeMetadata(_ changes: [String: MetadataProgress], for root: String) {
            if metadataProgress == nil { metadataProgress = [:] }
            metadataProgress?[root, default: [:]].merge(changes) { _, step in step }
        }
    }

    public init(fileURL: URL, attributes: TransferAttributeOptions? = nil,
                onReusedBytes: @escaping @Sendable (UInt64) -> Void = { _ in }) throws {
        self.fileURL = fileURL.standardizedFileURL
        self.onReusedBytes = onReusedBytes
        self.requestedAttributes = attributes
        try reload()
        if let attributes {
            try begin(); defer { end() }
            if self.attributes != attributes {
                guard original == nil, document.records.isEmpty, document.roots.isEmpty, document.cleanupPlan == nil else {
                    throw SFTPError.message("传输属性选项与原检查点不一致，不能改变此任务的恢复方式。")
                }
                var updated = document; updated.version = 3; updated.attributes = attributes
                try persist(updated)
            }
        }
    }

    static func prepare(fileURL: URL, attributes: TransferAttributeOptions, journalID: UUID? = nil) throws {
        let checkpoint = try TransferCheckpoint(fileURL: fileURL)
        try checkpoint.begin(); defer { checkpoint.end() }
        guard checkpoint.original == nil else { throw SFTPError.message("同名检查点已存在，不能覆盖。") }
        var initial = Document()
        if attributes.isEnabled { initial.version = 3; initial.attributes = attributes }
        if let journalID { checkpoint.journal = Journal(fileURL: checkpoint.fileURL, taskID: journalID) }
        try checkpoint.persist(initial)
    }

    func validate(for task: RecoverableTransfer) throws {
        try task.validateCheckpointPresence(original != nil)
        guard journal?.taskID == (task.checkpointFormat == 4 ? task.id : nil) else { throw Journal.invalid }
        guard task.attributes == attributes else { throw SFTPError.message("传输属性选项与检查点不匹配。") }
        requestedAttributes = task.attributes
    }

    static func key(upload: Bool, source: String, requested: String) -> String {
        // JSON 编码避免文件名中的分隔符造成不同来源共用检查点。
        String(data: try! JSONEncoder().encode([upload ? "upload" : "download", source, requested]), encoding: .utf8)!
    }

    func begin(requiringUnchanged: Bool = false) throws {
        guard lock.try() else { throw SFTPError.message("此续传记录正在使用。") }
        do {
            try validateParent()
            fileLock = try StorageFileLock(fileURL.appendingPathExtension("lock"), protecting: "恢复资料")
            if requiringUnchanged {
                // 收尾时只接受刚才实际执行过的那份资料，不能重新载入另一份删除意图。
                try verifyUnchanged()
            } else { try reload() }
        } catch { end(); throw error }
    }

    func verifyUnchanged() throws {
        guard try readData() == original else { throw SFTPError.message("检查点已变化，请重新检查。") }
        try journal?.verify(full: true)
    }

    func end() {
        metadataKeys = nil
        fileLock = nil
        lock.unlock()
    }

    func record(_ key: String) -> Record? { document.records[path: key] }
    var records: [Record] { Array(document.records.values) }
    var cleanupPlan: TransferCleanupPlan? { document.cleanupPlan }
    public var attributes: TransferAttributeOptions { document.attributes ?? .init() }
    func isBoundRoot(_ record: Record) -> Bool {
        document.roots.values.contains { $0.elementsEqual([record.source, record.requested], by: { $0.utf8.elementsEqual($1.utf8) }) }
    }
    func metadataProgress(for root: String) -> [String: MetadataProgress]? { document.metadataProgress?[path: root] }

    func prepareMetadata(for root: String) throws -> [MetadataItem] {
        metadataKeys = nil
        guard fileLock != nil, let record = record(root) else { throw SFTPError.message("缺少属性处理的根记录。") }
        let items = try metadataItems(for: record)
        let allowed = Set(items.map(\.key))
        guard (metadataProgress(for: root) ?? [:]).keys.allSatisfy(allowed.containsPath) else {
            throw SFTPError.message("属性处理状态无效或不属于此传输。")
        }
        // 只在本次持锁、内容记录未变的范围内复用。重新打开检查点时仍核验整棵树。
        metadataKeys = (root, allowed)
        return items
    }

    func recordMetadataChanges(_ changes: [String: MetadataProgress], for root: String) throws {
        guard let metadataKeys, metadataKeys.root.utf8.elementsEqual(root.utf8),
              changes.keys.allSatisfy(metadataKeys.allowed.containsPath),
              changes.allSatisfy({ $0.value == .complete || metadataProgress(for: root)?[$0.key] != .complete }) else {
            throw SFTPError.message("属性处理状态无效或不属于此传输。")
        }
        if journal != nil {
            try writeJournal(.metadata(root, changes)) {
                var snapshot = document
                snapshot.mergeMetadata(changes, for: root)
                return snapshot
            }
            document.mergeMetadata(changes, for: root)
        } else {
            var updated = document
            updated.mergeMetadata(changes, for: root)
            try persist(updated)
        }
    }

    func markCleanupStarted(_ plan: TransferCleanupPlan) throws {
        if let journal, journal.taskID != plan.taskID { throw Journal.invalid }
        if let existing = document.cleanupPlan {
            guard existing == plan else { throw SFTPError.message("清理清单已变化，不能覆盖原始删除意图。") }
            try verifyUnchanged()
            return
        }
        // 旧版本只接受 v1，避免它忽略新字段后把已放弃任务当作普通续传。
        var updated = document; updated.version = attributes.isEnabled ? 3 : 2; updated.cleanupPlan = plan
        try persist(updated, change: .cleanup(plan))
    }

    func requireResumable() throws {
        guard document.cleanupPlan == nil else { throw SFTPError.message("此任务已放弃续传，只能继续检查并清理。") }
        guard requestedAttributes == nil || requestedAttributes == attributes else { throw SFTPError.message("传输属性选项与检查点不匹配。") }
    }

    func cleanupRoots(for task: RecoverableTransfer) throws -> [Record] {
        if let journal, journal.taskID != task.id { throw Journal.invalid }
        guard attributes == task.attributes else { throw SFTPError.message("清理任务的属性选项与检查点不匹配。") }
        let upload = task.direction == .upload
        var roots: [Record] = [], rootKeys = Set<String>(), visited = Set<String>()
        func validateSnapshot(_ snapshot: Snapshot, depth: Int) throws {
            guard depth < 64, snapshot.directory == (snapshot.children != nil) else { throw SFTPError.message("清理记录的目录结构无效。") }
            for (name, child) in snapshot.children ?? [:] {
                try RemoteFile.validateName(name)
                try validateSnapshot(child, depth: depth + 1)
            }
        }
        func visit(source: String, requested: String, canKeepBoth: Bool, expected: Snapshot?, depth: Int) throws {
            let key = Self.key(upload: upload, source: source, requested: requested)
            guard let record = document.records[path: key] else { return }
            guard depth < 64, visited.insert(key).inserted, record.canKeepBoth == canKeepBoth,
                  expected == nil || record.sourceSnapshot == expected else { throw SFTPError.message("清理记录与任务的来源目录不匹配。") }
            try validateSnapshot(record.sourceSnapshot, depth: depth)
            try record.validateTarget()
            let parent = record.choice == .merge ? record.target : record.temporary
            for (name, child) in record.sourceSnapshot.children ?? [:] {
                try visit(source: Record.join(source, name), requested: Record.join(parent, name), canKeepBoth: true, expected: child, depth: depth + 1)
            }
        }
        for root in task.roots {
            let source = upload ? root.localPath : root.remotePath, requested = upload ? root.remotePath : root.localPath
            let key = Self.key(upload: upload, source: source, requested: requested)
            guard rootKeys.insert(key).inserted else { throw SFTPError.message("清理任务包含重复的根路径。") }
            guard let resolved = document.roots[path: key] else { continue }
            let canonical = Self.canonicalLocal(root.localPath)
            let expected = upload ? [canonical, root.remotePath] : [root.remotePath, canonical]
            guard resolved.elementsEqual(expected, by: { $0.utf8.elementsEqual($1.utf8) }) else { throw SFTPError.message("清理任务的规范路径已变化或不匹配。") }
            try visit(source: resolved[0], requested: resolved[1], canKeepBoth: root.allowRootRename, expected: nil, depth: 0)
            if let record = document.records[path: Self.key(upload: upload, source: resolved[0], requested: resolved[1])] { roots.append(record) }
        }
        guard document.roots.keys.allSatisfy(rootKeys.containsPath), visited.count == document.records.count,
              document.records.keys.allSatisfy(visited.containsPath) else {
            throw SFTPError.message("检查点含有不属于此任务的根路径或子项，不能清理。")
        }
        if let plan = document.cleanupPlan {
            guard plan.taskID == task.id, Set(plan.items.map(\.path)).count == plan.items.count else { throw SFTPError.message("清理清单的任务或项目标识无效。") }
            let evidence = try cleanupEvidence(for: roots)
            // 持久化的是原始完整意图；重试时项目可以已不存在，但清单不能漏掉父目录证据。
            guard plan.items.count == evidence.count else { throw SFTPError.message("清理清单与原始暂存范围不匹配。") }
            for item in plan.items {
                guard item.remote == upload, let original = evidence[item.path.pathBytes] else { throw SFTPError.message("清理清单超出任务暂存范围：\(item.path)") }
                try original.validate(item)
            }
        }
        return roots
    }

    func identifier(for key: String) -> UUID {
        let hash = SHA256.hash(data: Data((fileURL.path + "\0" + key).utf8))
        let hex = hash.prefix(16).map { String(format: "%02x", $0) }.joined()
        let value = Array(hex)
        return UUID(uuidString: [String(value[0..<8]), String(value[8..<12]), String(value[12..<16]), String(value[16..<20]), String(value[20..<32])].joined(separator: "-"))!
    }

    // 仅解析父目录（包括系统 /var 别名）。叶子交给 LSTAT/O_NOFOLLOW 校验，不跟随链接。
    package static func canonicalLocal(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }

    // 整批只写一次。首项可能在冲突处停止，后续项下次入队时也必须能核对原位置。
    package func bindRoots(for task: RecoverableTransfer, localPaths: [String]) throws {
        try begin(); defer { end() }
        try requireResumable()
        if let journal, journal.taskID != task.id { throw Journal.invalid }
        let upload = task.direction == .upload
        guard task.roots.count == localPaths.count else { throw SFTPError.message("续传任务与本地路径数量不一致。") }
        try task.requireDistinctRoots(localPaths: localPaths)
        var updated = document
        for (root, local) in zip(task.roots, localPaths) {
            guard Self.canonicalLocal(root.localPath).utf8.elementsEqual(local.utf8) else {
                throw SFTPError.message("本地路径在排队期间已变化，请重新添加传输。")
            }
            try bindRoot(source: upload ? root.localPath : root.remotePath, requested: upload ? root.remotePath : root.localPath,
                         upload: upload, resolvedSource: upload ? local : root.remotePath,
                         resolvedTarget: upload ? root.remotePath : local, in: &updated)
        }
        if updated.roots.count != document.roots.count {
            try persist(updated, change: .roots(updated.roots.filter { document.roots[$0.key] == nil }))
        }
    }

    func bindRoot(source: String, requested: String, upload: Bool, resolvedSource: String, resolvedTarget: String) throws {
        var updated = document
        try bindRoot(source: source, requested: requested, upload: upload, resolvedSource: resolvedSource,
                     resolvedTarget: resolvedTarget, in: &updated)
        if updated.roots.count != document.roots.count {
            let key = Self.key(upload: upload, source: source, requested: requested)
            try persist(updated, change: .roots([key: [resolvedSource, resolvedTarget]]))
        }
    }

    private func bindRoot(source: String, requested: String, upload: Bool, resolvedSource: String,
                          resolvedTarget: String, in updated: inout Document) throws {
        let key = Self.key(upload: upload, source: source, requested: requested)
        let paths = [resolvedSource, resolvedTarget]
        if let original = updated.roots[key] {
            guard updated.roots[path: key] != nil, original.elementsEqual(paths, by: { $0.utf8.elementsEqual($1.utf8) }) else {
                let record = document.records[path: Self.key(upload: upload, source: original[0], requested: original[1])]
                let locations = record.map { "\n暂存：\($0.temporary)\n备份：\($0.backup)" } ?? ""
                throw SFTPError.message("来源或目标目录的规范路径已变化，不能重定向续传。\(locations)")
            }
        } else { updated.roots[key] = paths }
    }

    func save(_ record: Record, key: String) throws {
        metadataKeys = nil
        guard document.records[key] == nil || document.records[path: key] != nil else {
            throw SFTPError.message("检查点中存在不同字节拼写的同形路径，不能覆盖原记录。")
        }
        guard journal != nil else {
            var updated = document
            updated.records[key] = record
            try persist(updated)
            return
        }
        let change: Change
        var next = record
        if var saved = document.records[key] {
            let update = RecordUpdate(record)
            try update.apply(to: &saved)
            next = saved
            change = .update(update)
        } else {
            guard record.id == identifier(for: key),
                  key.utf8.elementsEqual(Self.key(upload: record.upload, source: record.source, requested: record.requested).utf8) else {
                throw Journal.invalid
            }
            try record.validateInitialState()
            change = .create(record)
        }
        // 只有合并快照时才复制整张表。普通过程在清单发布后只改一个条目。
        try writeJournal(change) {
            var snapshot = document
            snapshot.records[key] = next
            return snapshot
        }
        document.records[key] = next
    }

    private func writeJournal(_ change: Change?, snapshot: () -> Document) throws {
        guard var journal, fileLock != nil, document.cleanupPlan == nil else { throw Journal.invalid }
        try validateParent()
        do {
            let data = try journal.commit(change, snapshot: snapshot, encoder: encoder, original: original)
            if let retained = journal.retainedLog { retainedLog = retained }
            self.journal = journal
            original = data
        } catch { throw SFTPError.message("无法保存增量检查点，传输已停止：\(fileURL.path)\n\(error.localizedDescription)") }
    }

    private func persist(_ updated: Document, change: @autoclosure () -> Change? = nil) throws {
        if journal != nil {
            try writeJournal(change()) { updated }
            document = updated
            return
        }
        try validateParent()
        let current = try readData()
        guard current == original else { throw SFTPError.message("续传检查点已被外部修改，已停止写入：\(fileURL.path)") }
        let data = try encoder.encode(updated)
        guard data.count <= CheckpointFile.limit else { throw SFTPError.message("续传检查点过大，已保留上一次记录并停止传输。") }
        do { try data.write(to: fileURL, options: .atomic) }
        catch { throw SFTPError.message("无法保存续传检查点，传输已停止：\(fileURL.path)\n\(error.localizedDescription)") }
        document = updated; original = data
    }

    private func validateParent() throws {
        let parent = fileURL.deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath() == parent,
              (try FileManager.default.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw SFTPError.message("续传记录目录无效或包含符号链接。")
        }
    }

    private func readData() throws -> Data? {
        // 非阻塞打开后再检查类型，避免路径被替换成 FIFO 时阻塞在 open。
        try CheckpointFile.read(fileURL)?.0
    }

    private func reload() throws {
        try validateParent()
        let data = try readData()
        guard original == nil || data != nil else {
            throw SFTPError.message("续传检查点已丢失，不能重新开始：\(fileURL.path)")
        }
        guard let data else { document = Document(); return }
        if let journal, data == original {
            try journal.verify(full: true)
            return
        }
        let prior = (document, journal)
        do {
            struct Version: Decodable { let version: Int }
            let decoder = JSONDecoder()
            if try decoder.decode(Version.self, from: data).version == 4 {
                guard original == nil || journal != nil else { throw Journal.invalid }
                journal = try Journal(fileURL: fileURL, data: data, document: &document)
            } else {
                guard journal == nil else { throw Journal.invalid }
                document = try decoder.decode(Document.self, from: data)
            }
            let legacy = document.attributes == nil && document.metadataProgress == nil
            guard (legacy && ((document.version == 1 && document.cleanupPlan == nil) || (document.version == 2 && document.cleanupPlan != nil))) ||
                    (document.version == 3 && document.attributes?.isEnabled == true),
                  document.roots.values.allSatisfy({ $0.count == 2 }) else { throw SFTPError.message("版本或根路径无效") }
            for (key, record) in document.records {
                guard key.utf8.elementsEqual(Self.key(upload: record.upload, source: record.source, requested: record.requested).utf8),
                      record.id == identifier(for: key) else { throw SFTPError.message("字段无效") }
                try record.validateState()
                for path in [record.source, record.requested, record.target] {
                    guard path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw SFTPError.message("路径无效") }
                }
            }
            for (key, progress) in document.metadataProgress ?? [:] {
                guard let root = document.records[path: key], root.phase == .complete else { throw SFTPError.message("属性处理根记录无效") }
                let allowed = Set(try metadataItems(for: root).map(\.key))
                guard progress.keys.allSatisfy(allowed.containsPath) else {
                    throw SFTPError.message("属性处理状态无效")
                }
            }
            original = data
        } catch {
            (document, journal) = prior
            throw SFTPError.message("续传检查点损坏或不受支持，原文件未覆盖：\(fileURL.path)\n\(error.localizedDescription)")
        }
    }
}
