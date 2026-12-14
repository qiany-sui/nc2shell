import Foundation

/// OpenSSH 承担认证与加密；这里只处理 SFTP 子系统的有长度数据，文件名不进入 Shell。
public final class SFTPClient: Sendable {
    public typealias Progress = @Sendable (UInt64) -> Void
    let remoteFS: RemoteFileSystem
    var transport: SFTPTransport { remoteFS.transport }
    var transfers: TransferEngine { TransferEngine(storage: TransferStorage(remoteFS: remoteFS)) }

    public init(profile: ConnectionProfile, controlPath: String, bandwidthLimiter: TransferBandwidthLimiter? = nil,
                requestWindow: Int = 16) throws {
        let arguments = try Self.arguments(profile: profile, controlPath: controlPath)
        remoteFS = RemoteFileSystem(transport: SFTPTransport(arguments: arguments, bandwidthLimiter: bandwidthLimiter, requestWindow: requestWindow))
    }

    public static func arguments(profile: ConnectionProfile, controlPath: String) throws -> [String] {
        try SSHCommand.childArguments(profile: profile, controlPath: controlPath, child: .sftp)
    }

    public func list(path: String) async throws -> (path: String, files: [RemoteFile]) {
        try await remoteFS.list(path: path)
    }

    public func search(directory: String, query: String, includeHidden: Bool,
                       progress: @escaping @Sendable (RemoteSearchSnapshot) -> Void = { _ in }) async throws -> RemoteSearchSnapshot {
        try await remoteFS.search(directory: directory, query: query, includeHidden: includeHidden, progress: progress)
    }

    public func estimateUploadBytes(_ urls: [URL]) async throws -> UInt64? {
        try await transfers.estimateUploadBytes(urls)
    }

    public func estimateDownloadBytes(_ paths: [String]) async throws -> UInt64? {
        try await transfers.estimateDownloadBytes(paths)
    }

    public func createDirectory(in directory: String, name: String) async throws {
        try await remoteFS.createDirectory(in: directory, name: name)
    }

    public func rename(_ file: RemoteFile, in directory: String, to name: String) async throws {
        try await remoteFS.rename(file, in: directory, to: name)
    }

    public func setPermissions(_ file: RemoteFile, in directory: String, permissions: UInt32) async throws {
        try await remoteFS.setPermissions(file, in: directory, permissions: permissions)
    }

    public func delete(_ file: RemoteFile, in directory: String) async throws {
        try await remoteFS.delete(file, in: directory)
    }

    @discardableResult
    public func upload(local: URL, remote: String, progress: @escaping Progress = { _ in }) async throws -> UInt64 {
        try await transfers.execute(TransferPlan(source: local.path, requested: remote, upload: true, canKeepBoth: false,
                                                 collision: .requireMissing, checkpoint: nil), progress: progress).bytes
    }

    public func download(remote: String, local: URL, progress: @escaping Progress = { _ in }) async throws {
        _ = try await transfers.execute(TransferPlan(source: remote, requested: local.path, upload: false, canKeepBoth: false,
                                                     collision: .requireMissing, checkpoint: nil), progress: progress)
    }

    @discardableResult
    public func upload(local: URL, remote: String, resolveConflict: @escaping TransferConflictResolver,
                       checkpoint: TransferCheckpoint? = nil, progress: @escaping Progress = { _ in }) async throws -> TransferResult {
        try await transfers.execute(TransferPlan(source: local.path, requested: remote, upload: true, canKeepBoth: true,
                                                 collision: .ask(resolveConflict), checkpoint: checkpoint), progress: progress)
    }

    @discardableResult
    public func download(remote: String, local: URL, resolveConflict: @escaping TransferConflictResolver,
                         allowRootRename: Bool = true, checkpoint: TransferCheckpoint? = nil, progress: @escaping Progress = { _ in }) async throws -> TransferResult {
        try await transfers.execute(TransferPlan(source: remote, requested: local.path, upload: false, canKeepBoth: allowRootRename,
                                                 collision: .ask(resolveConflict), checkpoint: checkpoint), progress: progress)
    }

    @discardableResult
    public func move(_ file: RemoteFile, from directory: String, toDirectory: String,
                     resolveConflict: @escaping TransferConflictResolver, progress: @escaping Progress = { _ in }) async throws -> TransferResult {
        try await transfers.relocate(file, from: directory, toDirectory: toDirectory, copying: false, resolver: resolveConflict, progress: progress)
    }

    @discardableResult
    public func copy(_ file: RemoteFile, from directory: String, toDirectory: String,
                     resolveConflict: @escaping TransferConflictResolver, progress: @escaping Progress = { _ in }) async throws -> TransferResult {
        try await transfers.relocate(file, from: directory, toDirectory: toDirectory, copying: true, resolver: resolveConflict, progress: progress)
    }

    public func setPaused(_ paused: Bool) { transport.setPaused(paused) }
    public func cancel() { transport.cancel() }

    public func inspectCleanup(task: RecoverableTransfer, checkpoint: TransferCheckpoint) async throws -> TransferCleanupPlan {
        try await transfers.inspectCleanup(task: task, checkpoint: checkpoint)
    }

    public func executeCleanup(task: RecoverableTransfer, checkpoint: TransferCheckpoint, expectedPlan: TransferCleanupPlan) async throws {
        try await transfers.executeCleanup(task: task, checkpoint: checkpoint, expectedPlan: expectedPlan)
    }
}
