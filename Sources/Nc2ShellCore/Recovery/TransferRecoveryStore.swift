import Foundation
import Darwin
import CryptoKit

public struct RecoveryMetadataCandidate: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let path: String
    public let bytes: UInt64
    fileprivate let files: [CheckpointFile]
    package var details: [(path: String, bytes: Int, device: Int32, inode: UInt64, digest: String)] {
        files.map { file in
            (file.url.path, file.revision.size, file.revision.device, file.revision.inode,
             file.digest.map { String(format: "%02x", $0) }.joined())
        }
    }
}

extension ConnectionAccount {
    fileprivate func validate() throws {
        let profile = try ConnectionProfile(id: profileID, name: "续传任务", host: host, port: port, username: username).validated()
        guard matches(profile) else {
            throw ProfileError("续传任务的连接信息无效，请先检查任务记录。")
        }
    }
}

public struct RecoverableTransfer: Codable, Identifiable, Equatable, Sendable {
    public enum Direction: String, Codable, Sendable {
        case upload, download
    }

    public struct Root: Codable, Equatable, Sendable {
        public let localPath: String
        public let remotePath: String
        public let allowRootRename: Bool

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.localPath.utf8.elementsEqual(rhs.localPath.utf8) && lhs.remotePath.utf8.elementsEqual(rhs.remotePath.utf8) &&
                lhs.allowRootRename == rhs.allowRootRename
        }

        public init(localPath: String, remotePath: String, allowRootRename: Bool = true) {
            self.localPath = localPath
            self.remotePath = remotePath
            self.allowRootRename = allowRootRename
        }
    }

    public let id: UUID
    public let account: TransferRecoveryAccount
    public let name: String
    public let direction: Direction
    public let roots: [Root]
    public let requiresDestinationConfirmation: Bool
    public let createdAt: Date
    public var cleanupStartedAt: Date?
    public let attributes: TransferAttributeOptions
    public let requiresCheckpoint: Bool
    let checkpointFormat: Int?

    public init(id: UUID = UUID(), account: TransferRecoveryAccount, name: String, direction: Direction,
                roots: [Root], requiresDestinationConfirmation: Bool = false, createdAt: Date = Date(),
                attributes: TransferAttributeOptions = .init()) {
        self.id = id
        self.account = account
        self.name = name
        self.direction = direction
        self.roots = roots
        self.requiresDestinationConfirmation = requiresDestinationConfirmation
        self.createdAt = createdAt
        self.attributes = attributes
        requiresCheckpoint = true
        checkpointFormat = 4
    }

    private enum CodingKeys: String, CodingKey {
        case id, account, name, direction, roots, requiresDestinationConfirmation, createdAt, cleanupStartedAt, attributes, requiresCheckpoint
        case checkpointFormat
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        account = try values.decode(TransferRecoveryAccount.self, forKey: .account)
        name = try values.decode(String.self, forKey: .name)
        direction = try values.decode(Direction.self, forKey: .direction)
        roots = try values.decode([Root].self, forKey: .roots)
        requiresDestinationConfirmation = try values.decode(Bool.self, forKey: .requiresDestinationConfirmation)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        cleanupStartedAt = try values.decodeIfPresent(Date.self, forKey: .cleanupStartedAt)
        attributes = try values.decodeIfPresent(TransferAttributeOptions.self, forKey: .attributes) ?? .init()
        // 旧版普通任务在首次执行之前没有检查点，已有属性任务从登记起就必须具备 v3。
        requiresCheckpoint = try values.decodeIfPresent(Bool.self, forKey: .requiresCheckpoint) ?? attributes.isEnabled
        checkpointFormat = try values.decodeIfPresent(Int.self, forKey: .checkpointFormat)
        if let checkpointFormat {
            guard checkpointFormat == 4, try values.decode(Bool.self, forKey: .requiresCheckpoint) else {
                throw ProfileError("续传检查点格式或要求无效。")
            }
        }
    }

    fileprivate func validate() throws {
        try account.validate()
        guard !roots.isEmpty else { throw ProfileError("续传任务至少需要一个传输项目。") }
        for root in roots {
            for path in [root.localPath, root.remotePath] {
                let components = path.split(separator: "/")
                guard path.hasPrefix("/"), !path.contains("\0"),
                      !components.contains(".."), !components.contains(".") else {
                    throw ProfileError("续传任务的路径必须是绝对路径，且不能包含 NUL、. 或 .. 路径段。")
                }
            }
        }
    }

    func requireDistinctRoots(localPaths: [String]? = nil) throws {
        // 与检查点和清理的根键保持一致。改名选项不能让同一对路径变成两份任务。
        var pairs = Set<[String]>()
        for (index, root) in roots.enumerated() {
            guard pairs.insert([localPaths?[index] ?? root.localPath, root.remotePath]).inserted else {
                throw ProfileError("续传任务包含重复或无法区分的来源和目标路径。")
            }
        }
    }

    func validateCheckpointPresence(_ present: Bool) throws {
        guard !present else { return }
        if cleanupStartedAt != nil {
            throw ProfileError("任务检查点已丢失，无法确认半成品是否已清理。请先核对原路径，再按需选择“移除记录”。移除记录会保留剩余文件。")
        }
        if requiresCheckpoint { throw ProfileError("任务检查点已丢失，不能重新开始，请检查恢复资料。") }
    }
}

public struct TransferRecoveryStore: Sendable {
    public let directoryURL: URL
    private let journalDirectory: URL
    private let removeCleanupFile: @Sendable (URL) throws -> Void

    public init(directoryURL: URL) {
        self.init(directoryURL: directoryURL) { file in
            // 只移除单个元数据文件，路径在复核后变为目录时也不能递归删除。
            guard Darwin.unlink(file.path) == 0 else {
                throw ProfileError("无法移除 \(file.lastPathComponent)，\(String(cString: strerror(errno)))")
            }
        }
    }

    init(directoryURL: URL, removeCleanupFile: @escaping @Sendable (URL) throws -> Void) {
        self.directoryURL = directoryURL
        self.journalDirectory = directoryURL.appendingPathComponent("v4", isDirectory: true)
        self.removeCleanupFile = removeCleanupFile
    }

    public static var standard: TransferRecoveryStore {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return TransferRecoveryStore(directoryURL: root.appendingPathComponent("Nc2Shell/transfer-recovery"))
    }

    package struct RecordIssue: LocalizedError, Identifiable, Equatable, Sendable {
        package let id: UUID
        package let path: String
        package let reason: String
        package var errorDescription: String? { "无法读取续传任务记录 \(path)：\(reason)" }
    }

    public func load() throws -> [RecoverableTransfer] {
        let catalog = try loadCatalog()
        if let issue = catalog.issues.values.first { throw issue }
        return catalog.records
    }

    package func loadCatalog() throws -> (records: [RecoverableTransfer], issues: [UUID: RecordIssue]) {
        var tasks: [RecoverableTransfer] = []
        var issues: [UUID: RecordIssue] = [:]
        for (id, folder) in try taskDirectories(strict: true) {
            // 清理后必须保留目录和锁。缺少描述的历史目录无需再逐个打开。
            guard try exists(folder.appendingPathComponent("task.json", isDirectory: false), as: .typeRegular) else { continue }
            do {
                if let task = try readTask(id) { tasks.append(task) }
            } catch let issue as RecordIssue { issues[id] = issue }
        }
        tasks.sort(by: Self.isEarlier)
        return (tasks, issues)
    }

    // 首次加载和手动刷新才枚举目录。领取、结束和清理均按 UUID 读取，并复用相同的类型与内容检查。
    package func load(id: UUID) throws -> RecoverableTransfer? {
        guard try exists(directoryURL, as: .typeDirectory) else { return nil }
        return try readTask(id)
    }

    package struct Descriptor: Sendable {
        fileprivate let task: RecoverableTransfer
        fileprivate let data: Data
        fileprivate let revision: CheckpointFile.Revision?
        fileprivate let mode: mode_t
        fileprivate let folder: URL
        fileprivate let alternate: URL
    }

    // 只在相邻登记复核时复用稳定的文件修订。刷新、领取、执行及移除仍读取本次实际字节。
    package func verify(_ tasks: [RecoverableTransfer], reusing previous: [UUID: Descriptor],
                        issues: inout [UUID: RecordIssue]) throws -> [UUID: Descriptor] {
        _ = try exists(directoryURL, as: .typeDirectory)
        _ = try exists(journalDirectory, as: .typeDirectory)
        // 已隔离的描述仍要确认可安全读取，修复、移动后由刷新重新发布。
        for id in issues.keys {
            do { _ = try readTask(id) }
            catch let issue as RecordIssue { issues[id] = issue }
        }
        var checked: [UUID: Descriptor] = [:]
        for task in tasks {
            do {
                guard let descriptor = try readDescriptor(task.id, previous: previous[task.id]), descriptor.task == task else {
                    throw ProfileError("恢复记录已变化，请刷新后重试。")
                }
                checked[task.id] = descriptor
            } catch let issue as RecordIssue {
                issues[task.id] = issue
            }
        }
        return checked
    }

    private static func isEarlier(_ a: RecoverableTransfer, _ b: RecoverableTransfer) -> Bool {
        a.createdAt == b.createdAt ? a.id.uuidString < b.id.uuidString : a.createdAt < b.createdAt
    }

    // 只合并目录核验和排序，每笔登记仍持自己的锁，先写空检查点再发布描述。
    package func register(_ additions: [RecoverableTransfer], records: inout [RecoverableTransfer],
                          verified: inout [UUID: Descriptor], issues: inout [UUID: RecordIssue],
                          locks: inout [UUID: StorageFileLock]) throws -> [UUID: Error] {
        verified = try verify(records, reusing: verified, issues: &issues)
        if !issues.isEmpty { records.removeAll { issues[$0.id] != nil } }
        var failures: [UUID: Error] = [:]
        for record in additions {
            do {
                if let issue = issues[record.id] { throw issue }
                locks[record.id] = try save(record, creating: true)
                records.append(record)
            } catch {
                guard additions.count > 1 else { throw error }
                if let issue = error as? RecordIssue { issues[issue.id] = issue }
                else {
                    // 只允许隔离单笔错误。根目录、链接或其他读取错误必须阻断整组。
                    _ = try loadCatalog()
                }
                failures[record.id] = error
            }
        }
        if additions.count > 1 {
            verified = try verify(records, reusing: verified, issues: &issues)
            if !issues.isEmpty { records.removeAll { issues[$0.id] != nil } }
            for record in additions where failures[record.id] == nil {
                if let issue = issues[record.id] { failures[record.id] = issue }
                else { try requireCheckpoint(for: record) }
            }
        }
        records.sort(by: Self.isEarlier)
        return failures
    }

    private func readTask(_ id: UUID) throws -> RecoverableTransfer? {
        try readDescriptor(id, previous: nil)?.task
    }

    private func readDescriptor(_ id: UUID, previous: Descriptor?) throws -> Descriptor? {
        let folder: URL
        if let previous {
            // 已核对两层根目录，仍逐项排除另一个版本的同 ID。
            guard try !exists(previous.alternate, as: .typeDirectory) else {
                throw ProfileError("任务位置已变化或存在重复的任务 ID：\(id)")
            }
            folder = previous.folder
        } else { folder = try taskDirectory(id) }
        // 相对已打开的任务目录读取，避免目录检查后被换成链接。目录里可能只剩检查点。
        let directory = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0, errno == ENOENT { return nil }
        guard directory >= 0 else { throw ProfileError("无法打开续传任务目录：\(folder.path)") }
        defer { _ = Darwin.close(directory) }
        let file = folder.appendingPathComponent("task.json", isDirectory: false)
        let fd = Darwin.openat(directory, "task.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw ProfileError("无法读取续传任务记录：\(file.path)") }
        defer { _ = Darwin.close(fd) }
        var stat = Darwin.stat()
        guard fstat(fd, &stat) == 0, stat.st_mode & S_IFMT == S_IFREG, stat.st_nlink == 1 else {
            throw ProfileError("续传任务记录不是独立的普通文件：\(file.path)")
        }
        // 必须能重新打开同一个独立文件。粗粒度时间戳或超出修订可表示范围时退回逐字节读取。
        let revision = stat.st_ctimespec.tv_nsec != 0 ? try? CheckpointFile.Revision(stat) : nil
        if let previous, let revision, previous.revision == revision, previous.mode == stat.st_mode,
           try CheckpointFile.Revision.named(file) == revision { return previous }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.readToEnd() ?? Data()
        var named = Darwin.stat()
        guard lstat(file.path, &named) == 0, named.st_dev == stat.st_dev, named.st_ino == stat.st_ino,
              named.st_nlink == 1, named.st_size == stat.st_size, data.count == stat.st_size,
              named.st_mtimespec.tv_sec == stat.st_mtimespec.tv_sec, named.st_mtimespec.tv_nsec == stat.st_mtimespec.tv_nsec,
              named.st_ctimespec.tv_sec == stat.st_ctimespec.tv_sec, named.st_ctimespec.tv_nsec == stat.st_ctimespec.tv_nsec else {
            throw ProfileError("续传任务记录在读取时已变化：\(file.path)")
        }
        let inJournal = folder.deletingLastPathComponent().path == journalDirectory.path
        do {
            let task: RecoverableTransfer
            if let previous, previous.data == data { task = previous.task }
            else { task = try JSONDecoder().decode(RecoverableTransfer.self, from: data) }
            guard task.id == id else { throw ProfileError("续传任务标识与所在目录不匹配。") }
            guard (task.checkpointFormat == 4) == inJournal else { throw ProfileError("任务格式与恢复目录不匹配。") }
            try task.validate()
            let alternate = (inJournal ? directoryURL : journalDirectory).appendingPathComponent(id.uuidString, isDirectory: true)
            return Descriptor(task: task, data: data, revision: revision, mode: stat.st_mode, folder: folder, alternate: alternate)
        } catch {
            let reason = error is DecodingError ? "任务描述损坏或格式不受支持，请检查原文件后刷新。" : error.localizedDescription
            throw RecordIssue(id: id, path: file.path, reason: reason)
        }
    }

    public func save(_ task: RecoverableTransfer) throws {
        try save(task, creating: false)
    }

    package func register(_ task: RecoverableTransfer) throws {
        try save(task, creating: true)
    }

    @discardableResult
    private func save(_ task: RecoverableTransfer, creating: Bool) throws -> StorageFileLock {
        try task.validate()
        try task.requireDistinctRoots()
        let folder = try taskDirectory(task.id, expected: task)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try lockTask(task.id)
        try withMetadataLock(task.id, held: lock) { locked in
            guard locked.path == folder.path else { throw ProfileError("登记期间任务目录已变化。") }
            if let previous = try readTask(task.id) {
                guard !creating else { throw ProfileError("此任务已登记，请通过原恢复记录继续。") }
                if previous.cleanupStartedAt != nil, task.cleanupStartedAt != previous.cleanupStartedAt {
                    throw ProfileError("此任务已经放弃续传，不能恢复旧状态。")
                }
                guard previous.attributes == task.attributes else { throw ProfileError("已保存任务的属性选项不能改变，请发起新传输。") }
                guard previous.requiresCheckpoint == task.requiresCheckpoint else { throw ProfileError("不能更改已登记的检查点要求。") }
                try requireCheckpoint(for: previous)
            } else if task.requiresCheckpoint {
                // 先持久化有效的空文档，只有初始化成功才发布任务描述。
                try TransferCheckpoint.prepare(fileURL: checkpointURL(for: task), attributes: task.attributes,
                                               journalID: task.checkpointFormat == 4 ? task.id : nil)
            }
            try writeTask(task, in: folder)
        }
        return lock
    }

    public func requireCheckpoint(for task: RecoverableTransfer) throws {
        let folder = try taskDirectory(task.id, expected: task)
        try task.validateCheckpointPresence(exists(folder.appendingPathComponent("checkpoint.json", isDirectory: false), as: .typeRegular))
    }

    public func checkpoint(for task: RecoverableTransfer, onReusedBytes: @escaping @Sendable (UInt64) -> Void = { _ in }) throws -> TransferCheckpoint {
        try requireCheckpoint(for: task)
        let checkpoint = try TransferCheckpoint(fileURL: checkpointURL(for: task), onReusedBytes: onReusedBytes)
        try checkpoint.validate(for: task)
        return checkpoint
    }

    private func writeTask(_ task: RecoverableTransfer, in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(task)
        let file = folder.appendingPathComponent("task.json", isDirectory: false)
        guard try taskDirectory(task.id, expected: task).path == folder.path else { throw ProfileError("任务位置已变化。") }
        _ = try exists(folder, as: .typeDirectory)
        _ = try exists(file, as: .typeRegular)
        try data.write(to: file, options: .atomic)
    }

    public func remove(_ id: UUID) throws {
        try remove(id, expected: nil)
    }

    private func checkedTask(_ id: UUID, expected: RecoverableTransfer?) throws -> RecoverableTransfer {
        guard let saved = try readTask(id), expected == nil || saved == expected else {
            throw ProfileError("恢复任务已变化或已移除，请刷新记录后重试。")
        }
        return saved
    }

    package func remove(_ id: UUID, expected: RecoverableTransfer?, held: StorageFileLock? = nil) throws {
        guard try exists(directoryURL, as: .typeDirectory),
              try exists(taskDirectory(id), as: .typeDirectory) else { return }
        try withMetadataLock(id, held: held) { folder in
            let file = folder.appendingPathComponent("task.json", isDirectory: false)
            guard try exists(file, as: .typeRegular) else { return }
            if let expected { _ = try checkedTask(id, expected: expected) }
            // 检查点和传输暂存由其他模块管理，移除描述不意味着删除用户内容。
            try FileManager.default.removeItem(at: file)
        }
    }

    public func markCleanupStarted(_ id: UUID) throws {
        _ = try markCleanupStarted(id, expected: nil)
    }

    package func markCleanupStarted(_ id: UUID, expected: RecoverableTransfer?, held: StorageFileLock? = nil) throws -> RecoverableTransfer {
        try withMetadataLock(id, held: held) { folder in
            var task = try checkedTask(id, expected: expected)
            if task.cleanupStartedAt == nil { task.cleanupStartedAt = Date(); try writeTask(task, in: folder) }
            return task
        }
    }

    /// 仅在本次 executeCleanup 成功返回后调用。持久化的删除清单不能证明清理已完成。
    public func removeCompletedCleanup(_ id: UUID) throws {
        try removeCompletedCleanup(id, expected: nil, completed: nil)
    }

    package struct CheckpointRetained: LocalizedError {
        let reason: String
        package var errorDescription: String? { "半成品已清理，任务记录已移除，但本机检查点未能移除。\n\(reason)" }
    }

    package func removeCompletedCleanup(_ id: UUID, expected: RecoverableTransfer?, completed: TransferCheckpoint?, held: StorageFileLock? = nil) throws {
        try withMetadataLock(id, held: held) { folder in
            let task = try checkedTask(id, expected: expected)
            guard task.cleanupStartedAt != nil else { throw ProfileError("任务尚未明确放弃续传。") }
            let file = folder.appendingPathComponent("checkpoint.json", isDirectory: false).standardizedFileURL
            let checkpoint = try completed ?? TransferCheckpoint(fileURL: file)
            guard checkpoint.fileURL.path.utf8.elementsEqual(file.path.utf8) else { throw ProfileError("清理任务的检查点位置不匹配。") }
            try checkpoint.begin(requiringUnchanged: true); defer { checkpoint.end() }
            try requireCheckpoint(for: task)
            try checkpoint.validate(for: task)
            guard checkpoint.cleanupPlan != nil else { throw ProfileError("缺少已确认的清理清单。") }
            _ = try checkpoint.cleanupRoots(for: task)
            let candidate = try metadataCandidate(id, file: file)
            try checkpoint.verifyUnchanged()
            _ = try checkedTask(id, expected: task)
            // 先撤下描述，最后移除清单。中断时仍可根据清单复核剩下的本机资料。
            try removeCleanupFile(folder.appendingPathComponent("task.json", isDirectory: false))
            do { try removeMetadata(candidate, in: folder) }
            catch { throw CheckpointRetained(reason: error.localizedDescription) }
        }
    }

    public func orphanedMetadata() throws -> [RecoveryMetadataCandidate] {
        let preview = try orphanedCatalog()
        if let issue = preview.issues.first { throw issue }
        return preview.candidates
    }

    package struct MetadataIssue: LocalizedError, Identifiable, Sendable {
        package let id: UUID
        package let path: String
        package let reason: String
        package var errorDescription: String? { "\(path)\n\(reason)" }
    }

    package struct MetadataPreview: Sendable {
        package var candidates: [RecoveryMetadataCandidate] = []
        package var issues: [MetadataIssue] = []
    }

    package func orphanedCatalog() throws -> MetadataPreview {
        var preview = MetadataPreview()
        for (id, location) in try taskDirectories(strict: false) {
            // 运行中的任务持有描述锁。预筛只允许跳过，取得两把锁后才能生成清理证据。
            guard try !exists(location.appendingPathComponent("task.json", isDirectory: false), as: .typeRegular),
                  try exists(location.appendingPathComponent("checkpoint.json", isDirectory: false), as: .typeRegular) else { continue }
            try withMetadataLock(id) { folder in
                let file = folder.appendingPathComponent("checkpoint.json", isDirectory: false).standardizedFileURL
                guard try !exists(folder.appendingPathComponent("task.json", isDirectory: false), as: .typeRegular),
                      try exists(file, as: .typeRegular) else { return }
                let checkpointLock = try StorageFileLock(file.appendingPathExtension("lock"), protecting: "恢复资料")
                try withExtendedLifetime(checkpointLock) {
                    do { preview.candidates.append(try metadataCandidate(id, file: file)) }
                    catch let issue as MetadataIssue { preview.issues.append(issue) }
                }
            }
        }
        preview.candidates.sort { $0.path < $1.path }
        preview.issues.sort { $0.path < $1.path }
        return preview
    }

    public func removeOrphanedMetadata(expected: RecoveryMetadataCandidate) throws {
        try withMetadataLock(expected.id) { folder in
            guard try !exists(folder.appendingPathComponent("task.json", isDirectory: false), as: .typeRegular) else {
                throw ProfileError("此资料已有关联任务，不能作为无任务资料清理。")
            }
            let file = folder.appendingPathComponent("checkpoint.json", isDirectory: false)
            let checkpointLock = try StorageFileLock(file.appendingPathExtension("lock"), protecting: "恢复资料")
            try withExtendedLifetime(checkpointLock) {
                try removeMetadata(expected, in: folder)
            }
        }
    }

    private func metadataCandidate(_ id: UUID, file: URL) throws -> RecoveryMetadataCandidate {
        guard let (data, revision) = try CheckpointFile.read(file) else { throw ProfileError("本地恢复资料已不存在。") }
        var files = [CheckpointFile(url: file, revision: revision, digest: Data(SHA256.hash(data: data)))]
        if file.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == journalDirectory.standardizedFileURL.path {
            guard let head = try? JSONDecoder().decode(TransferCheckpoint.Journal.Manifest.self, from: data),
                  head.version == 4, head.taskID == id, (0...CheckpointFile.limit - data.count).contains(head.length) else {
                throw MetadataIssue(id: id, path: file.path, reason: "无法核对检查点清单，已保留原件。")
            }
            let log = TransferCheckpoint.Journal.logURL(for: file, generation: head.generation)
            // 上次可能已成功移除日志，仅剩清单。绝不能用目录前缀或未提交尾部推断归属。
            let present = try CheckpointFile.Revision.named(log) != nil
            if present || head.length == 0 {
                var document = TransferCheckpoint.Document()
                do {
                    let journal = try TransferCheckpoint.Journal(fileURL: file, data: data, document: &document)
                    if present { files.append(try journal.committedLog()) }
                } catch let error as TransferCheckpoint.Journal.InvalidContent {
                    throw MetadataIssue(id: id, path: file.path, reason: error.reason)
                } catch is DecodingError {
                    throw MetadataIssue(id: id, path: file.path, reason: "无法解析检查点日志，已保留原件。")
                }
            }
        }
        return .init(id: id, path: file.path, bytes: files.reduce(0) { $0 + UInt64($1.revision.size) }, files: files)
    }

    private func removeMetadata(_ candidate: RecoveryMetadataCandidate, in folder: URL) throws {
        let manifest = folder.appendingPathComponent("checkpoint.json", isDirectory: false).standardizedFileURL
        guard try metadataCandidate(candidate.id, file: manifest) == candidate else {
            throw ProfileError("本地资料在检查后已变化，请重新检查。")
        }
        for file in candidate.files.reversed() {
            guard try taskDirectory(candidate.id).path == folder.path,
                  try !exists(folder.appendingPathComponent("task.json", isDirectory: false), as: .typeRegular),
                  try CheckpointFile.evidence(file.url) == file else {
                throw ProfileError("本地资料在清理期间已变化，请重新检查。")
            }
            try removeCleanupFile(file.url)
        }
    }

    package func lockTask(_ id: UUID) throws -> StorageFileLock {
        let folder = try taskDirectory(id)
        guard try exists(folder, as: .typeDirectory) else {
            throw ProfileError("恢复资料目录已不存在。")
        }
        let lock = try StorageFileLock(folder.appendingPathComponent("metadata.lock", isDirectory: false), protecting: "恢复资料")
        guard try taskDirectory(id).path == folder.path else { throw ProfileError("任务目录已变化。") }
        return lock
    }

    package func requireClaim(_ lock: StorageFileLock, for task: RecoverableTransfer) throws {
        try withMetadataLock(task.id, held: lock) { _ in
            _ = try checkedTask(task.id, expected: task)
        }
    }

    private func withMetadataLock<T>(_ id: UUID, held: StorageFileLock? = nil, _ operation: (URL) throws -> T) throws -> T {
        let lock = try held ?? lockTask(id)
        return try withExtendedLifetime(lock) {
            let folder = try taskDirectory(id)
            try lock.requireIdentity(at: folder.appendingPathComponent("metadata.lock", isDirectory: false))
            return try operation(folder)
        }
    }

    public func checkpointURL(for id: UUID) -> URL {
        // 兼容只传 ID 的展示入口。实际读写必须通过可报错的目录核验。
        ((try? taskDirectory(id)) ?? directoryURL.appendingPathComponent(id.uuidString, isDirectory: true)).appendingPathComponent("checkpoint.json", isDirectory: false)
    }

    package func checkpointURL(for task: RecoverableTransfer) -> URL {
        let root = task.checkpointFormat == 4 ? journalDirectory : directoryURL
        return root.appendingPathComponent(task.id.uuidString, isDirectory: true).appendingPathComponent("checkpoint.json", isDirectory: false)
    }

    private func taskDirectories(strict: Bool) throws -> [UUID: URL] {
        guard try exists(directoryURL, as: .typeDirectory) else { return [:] }
        var directories: [UUID: URL] = [:]
        let roots = try exists(journalDirectory, as: .typeDirectory) ? [directoryURL, journalDirectory] : [directoryURL]
        for root in roots {
            for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
                guard id.uuidString == folder.lastPathComponent else {
                    if strict { throw ProfileError("续传任务目录标识无效：\(folder.path)") }
                    continue
                }
                guard try exists(folder, as: .typeDirectory) else { throw ProfileError("续传任务目录已变化，请重新检查。") }
                guard directories.updateValue(folder, forKey: id) == nil else {
                    throw ProfileError("不同版本的恢复目录中存在重复的任务 ID：\(id)")
                }
            }
        }
        return directories
    }

    private func taskDirectory(_ id: UUID, expected: RecoverableTransfer? = nil) throws -> URL {
        let old = directoryURL.appendingPathComponent(id.uuidString, isDirectory: true)
        let current = journalDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        _ = try exists(directoryURL, as: .typeDirectory)
        let legacy = try exists(old, as: .typeDirectory)
        let journal = try exists(journalDirectory, as: .typeDirectory) && exists(current, as: .typeDirectory)
        guard !(legacy && journal) else { throw ProfileError("不同版本的恢复目录中存在重复的任务 ID：\(id)") }
        if let expected {
            let useJournal = expected.checkpointFormat == 4
            guard useJournal ? !legacy : !journal else { throw ProfileError("任务与原恢复目录不匹配，请刷新后重试。") }
            return useJournal ? current : old
        }
        return journal ? current : old
    }

    private func exists(_ url: URL, as expectedType: FileAttributeType) throws -> Bool {
        var info = Darwin.stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw ProfileError("无法检查续传记录的位置：\(url.path)")
        }
        guard info.st_mode & S_IFMT == (expectedType == .typeDirectory ? S_IFDIR : S_IFREG) else {
            throw ProfileError("续传记录的位置不是预期的普通文件或目录，不能使用符号链接：\(url.path)")
        }
        return true
    }
}
