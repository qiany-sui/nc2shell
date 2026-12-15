import Foundation
import Darwin
import CryptoKit

public struct RecoveryMetadataCandidate: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let path: String
    public let bytes: UInt64
    fileprivate let device: Int32
    fileprivate let inode: UInt64
    fileprivate let modified: timespec
    fileprivate let digest: Data

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.path == b.path && a.bytes == b.bytes && a.device == b.device && a.inode == b.inode &&
        a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec && a.digest == b.digest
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
    }

    private enum CodingKeys: String, CodingKey {
        case id, account, name, direction, roots, requiresDestinationConfirmation, createdAt, cleanupStartedAt, attributes, requiresCheckpoint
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
        guard try exists(directoryURL, as: .typeDirectory) else { return ([], [:]) }
        var tasks: [RecoverableTransfer] = []
        var issues: [UUID: RecordIssue] = [:]
        for folder in try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            guard folder.lastPathComponent == id.uuidString else {
                throw ProfileError("续传任务目录标识无效：\(folder.path)")
            }
            do {
                if let task = try readTask(id) { tasks.append(task) }
            } catch let issue as RecordIssue { issues[id] = issue }
        }
        tasks.sort {
            $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt
        }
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
    }

    // 只检查已发布任务，不枚举历史目录。即使同一文件大小和修改时间均未变化，也按实际字节判断是否能复用解码结果。
    package func verify(_ tasks: [RecoverableTransfer], reusing previous: [UUID: Descriptor],
                        issues: inout [UUID: RecordIssue]) throws -> [UUID: Descriptor] {
        _ = try exists(directoryURL, as: .typeDirectory)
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

    private func readTask(_ id: UUID) throws -> RecoverableTransfer? {
        try readDescriptor(id, previous: nil)?.task
    }

    private func readDescriptor(_ id: UUID, previous: Descriptor?) throws -> Descriptor? {
        let folder = taskDirectory(id)
        // 相对已打开的任务目录读取，避免目录检查后被换成链接。目录里可能只剩检查点。
        let directory = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0, errno == ENOENT { return nil }
        guard directory >= 0 else { throw ProfileError("无法打开续传任务目录：\(folder.path)") }
        defer { _ = Darwin.close(directory) }
        let file = folder.appendingPathComponent("task.json")
        let fd = Darwin.openat(directory, "task.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw ProfileError("无法读取续传任务记录：\(file.path)") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var stat = Darwin.stat()
        guard fstat(fd, &stat) == 0, stat.st_mode & S_IFMT == S_IFREG, stat.st_nlink == 1 else {
            throw ProfileError("续传任务记录不是独立的普通文件：\(file.path)")
        }
        // 只有已确认身份且成功读完的文件才允许按内容错误隔离。目录、链接和 I/O 错误仍须阻断操作。
        let data = try handle.readToEnd() ?? Data()
        var named = Darwin.stat()
        guard lstat(file.path, &named) == 0, named.st_dev == stat.st_dev, named.st_ino == stat.st_ino,
              named.st_nlink == 1, named.st_size == stat.st_size, data.count == stat.st_size,
              named.st_mtimespec.tv_sec == stat.st_mtimespec.tv_sec, named.st_mtimespec.tv_nsec == stat.st_mtimespec.tv_nsec else {
            throw ProfileError("续传任务记录在读取时已变化：\(file.path)")
        }
        if let previous, previous.data == data { return previous }
        do {
            let task = try JSONDecoder().decode(RecoverableTransfer.self, from: data)
            guard task.id == id else { throw ProfileError("续传任务标识与所在目录不匹配。") }
            try task.validate()
            return Descriptor(task: task, data: data)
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

    private func save(_ task: RecoverableTransfer, creating: Bool) throws {
        try task.validate()
        let folder = taskDirectory(task.id)
        _ = try exists(directoryURL, as: .typeDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try withMetadataLock(task.id) {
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
                try TransferCheckpoint.prepare(fileURL: checkpointURL(for: task.id), attributes: task.attributes)
            }
            try writeTask(task)
        }
    }

    public func requireCheckpoint(for task: RecoverableTransfer) throws {
        try task.validateCheckpointPresence(exists(checkpointURL(for: task.id), as: .typeRegular))
    }

    public func checkpoint(for task: RecoverableTransfer, onReusedBytes: @escaping @Sendable (UInt64) -> Void = { _ in }) throws -> TransferCheckpoint {
        let checkpoint = try TransferCheckpoint(fileURL: checkpointURL(for: task.id), onReusedBytes: onReusedBytes)
        try checkpoint.validate(for: task)
        return checkpoint
    }

    private func writeTask(_ task: RecoverableTransfer) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(task)
        let folder = taskDirectory(task.id)
        let file = folder.appendingPathComponent("task.json")
        _ = try exists(directoryURL, as: .typeDirectory)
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

    package func remove(_ id: UUID, expected: RecoverableTransfer?) throws {
        guard try exists(directoryURL, as: .typeDirectory),
              try exists(taskDirectory(id), as: .typeDirectory) else { return }
        try withMetadataLock(id) {
            let file = taskDirectory(id).appendingPathComponent("task.json")
            guard try exists(file, as: .typeRegular) else { return }
            if let expected { _ = try checkedTask(id, expected: expected) }
            // 检查点和传输暂存由其他模块管理，移除描述不意味着删除用户内容。
            try FileManager.default.removeItem(at: file)
        }
    }

    public func markCleanupStarted(_ id: UUID) throws {
        _ = try markCleanupStarted(id, expected: nil)
    }

    package func markCleanupStarted(_ id: UUID, expected: RecoverableTransfer?) throws -> RecoverableTransfer {
        try withMetadataLock(id) {
            var task = try checkedTask(id, expected: expected)
            if task.cleanupStartedAt == nil { task.cleanupStartedAt = Date(); try writeTask(task) }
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

    package func removeCompletedCleanup(_ id: UUID, expected: RecoverableTransfer?, completed: TransferCheckpoint?) throws {
        try withMetadataLock(id) {
            let task = try checkedTask(id, expected: expected)
            guard task.cleanupStartedAt != nil else { throw ProfileError("任务尚未明确放弃续传。") }
            let file = checkpointURL(for: id).standardizedFileURL
            let checkpoint = try completed ?? TransferCheckpoint(fileURL: file)
            guard checkpoint.fileURL.path.utf8.elementsEqual(file.path.utf8) else { throw ProfileError("清理任务的检查点位置不匹配。") }
            try checkpoint.begin(requiringUnchanged: true); defer { checkpoint.end() }
            try requireCheckpoint(for: task)
            guard checkpoint.cleanupPlan != nil else { throw ProfileError("缺少已确认的清理清单。") }
            _ = try checkpoint.cleanupRoots(for: task)
            // 任务描述先撤下。两次删除之间中断时只留下可在本机复核的孤立检查点。
            try removeCleanupFile(taskDirectory(id).appendingPathComponent("task.json"))
            do { try removeCleanupFile(file) }
            catch { throw CheckpointRetained(reason: error.localizedDescription) }
        }
    }

    public func orphanedMetadata() throws -> [RecoveryMetadataCandidate] {
        guard try exists(directoryURL, as: .typeDirectory) else { return [] }
        var candidates: [RecoveryMetadataCandidate] = []
        for folder in try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: folder.lastPathComponent), id.uuidString == folder.lastPathComponent else { continue }
            try withMetadataLock(id) {
                guard try !exists(folder.appendingPathComponent("task.json"), as: .typeRegular),
                      try exists(checkpointURL(for: id), as: .typeRegular) else { return }
                let checkpointLock = try StorageFileLock(checkpointURL(for: id).appendingPathExtension("lock"), protecting: "恢复资料")
                try withExtendedLifetime(checkpointLock) { candidates.append(try metadataCandidate(id)) }
            }
        }
        return candidates.sorted { $0.path < $1.path }
    }

    public func removeOrphanedMetadata(expected: RecoveryMetadataCandidate) throws {
        try withMetadataLock(expected.id) {
            guard try !exists(taskDirectory(expected.id).appendingPathComponent("task.json"), as: .typeRegular) else {
                throw ProfileError("此资料已有关联任务，不能作为无任务资料清理。")
            }
            let checkpointLock = try StorageFileLock(checkpointURL(for: expected.id).appendingPathExtension("lock"), protecting: "恢复资料")
            try withExtendedLifetime(checkpointLock) {
                guard try metadataCandidate(expected.id) == expected else { throw ProfileError("本地资料在预览后已变化，请重新检查。") }
                guard Darwin.unlink(expected.path) == 0 else { throw ProfileError("无法清理本地资料：\(expected.path)") }
            }
        }
    }

    private func metadataCandidate(_ id: UUID) throws -> RecoveryMetadataCandidate {
        let path = checkpointURL(for: id).path
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ProfileError("无法读取本地恢复资料：\(path)") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
        var before = Darwin.stat(), after = Darwin.stat(), named = Darwin.stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_size >= 0, before.st_size <= 64 * 1024 * 1024 else { throw ProfileError("本地恢复资料不是有效的普通文件：\(path)") }
        let data = try file.readToEnd() ?? Data()
        guard fstat(fd, &after) == 0, lstat(path, &named) == 0, before.st_dev == named.st_dev, before.st_ino == named.st_ino,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec, data.count == before.st_size else {
            throw ProfileError("本地恢复资料在检查时已变化：\(path)")
        }
        return .init(id: id, path: path, bytes: UInt64(data.count), device: before.st_dev, inode: before.st_ino,
                     modified: before.st_mtimespec, digest: Data(SHA256.hash(data: data)))
    }

    private func withMetadataLock<T>(_ id: UUID, _ operation: () throws -> T) throws -> T {
        guard try exists(directoryURL, as: .typeDirectory), try exists(taskDirectory(id), as: .typeDirectory) else {
            throw ProfileError("恢复资料目录已不存在。")
        }
        let lock = try StorageFileLock(taskDirectory(id).appendingPathComponent("metadata.lock"), protecting: "恢复资料")
        return try withExtendedLifetime(lock, operation)
    }

    public func checkpointURL(for id: UUID) -> URL {
        taskDirectory(id).appendingPathComponent("checkpoint.json")
    }

    private func taskDirectory(_ id: UUID) -> URL {
        directoryURL.appendingPathComponent(id.uuidString)
    }

    private func exists(_ url: URL, as expectedType: FileAttributeType) throws -> Bool {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
        guard attributes[.type] as? FileAttributeType == expectedType else {
            throw ProfileError("续传记录的位置不是预期的普通文件或目录，不能使用符号链接：\(url.path)")
        }
        return true
    }
}
