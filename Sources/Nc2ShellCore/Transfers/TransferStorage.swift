import Foundation
import Darwin
import CryptoKit

/// 上传和下载使用相同的快照规则；本地句柄另校验设备、inode 和链接数。
struct TransferStorage: Sendable {
    typealias Snapshot = TransferCheckpoint.Snapshot
    let remoteFS: RemoteFileSystem
    var transport: SFTPTransport { remoteFS.transport }

    static func conflictModificationTime(_ seconds: TimeInterval?) -> UInt32? {
        // 冲突界面按 SFTP v3 的整秒展示，保留未知或超出范围的本地时间。
        seconds.flatMap { UInt32(exactly: $0.rounded(.down)) }
    }

    struct LocalSnapshot: Equatable {
        let type: FileAttributeType
        let size: UInt64?
        let inode: UInt64
        let modified: Date?
        var isDirectory: Bool { type == .typeDirectory }
    }

    func localSnapshot(_ url: URL) throws -> LocalSnapshot {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return LocalSnapshot(type: attrs[.type] as? FileAttributeType ?? .typeUnknown,
                             size: (attrs[.size] as? NSNumber)?.uint64Value,
                             inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                             modified: attrs[.modificationDate] as? Date)
    }

    func localItem(_ url: URL) throws -> LocalSnapshot? {
        do { return try localSnapshot(url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
    }

    func requireLocalTransferable(_ item: LocalSnapshot, at url: URL) throws {
        guard item.type == .typeRegular || item.isDirectory else {
            throw SFTPError.message("暂不传输或覆盖符号链接及特殊文件：\(url.path)")
        }
    }

    enum Handle { case local(FileHandle), remote(Data) }

    func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

    func requireParent(_ path: String, remote: Bool) throws {
        let parent = self.parent(path)
        if remote { try remoteFS.requireDirectory(parent) }
        else {
            let url = URL(fileURLWithPath: parent)
            guard url.resolvingSymlinksInPath() == url, try localSnapshot(url).isDirectory else {
                throw SFTPError.message("本地目录已变化或包含符号链接：\(parent)")
            }
        }
    }

    func names(_ path: String, remote: Bool) throws -> [String] {
        if remote { try remoteFS.requireDirectory(path); return try remoteFS.readDirectory(path).map(\.name).sorted() }
        let url = URL(fileURLWithPath: path)
        guard try localSnapshot(url).isDirectory, url.resolvingSymlinksInPath() == url else {
            throw SFTPError.message("本地目录已变化：\(path)")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
        for name in names { try RemoteFile.validateName(name) }
        return names
    }

    func metadata(_ path: String, remote: Bool, includePermissions: Bool = false) throws -> Snapshot? {
        try requireParent(path, remote: remote)
        if remote {
            guard let item = try remoteFS.remoteItem(path) else { return nil }
            try remoteFS.requireTransferable(item, at: path)
            return Snapshot(directory: item.kind == .directory, size: item.kind == .file && item.hasSize ? item.size : nil,
                                  modified: item.modifiedTime.map(Double.init), inode: nil, digest: nil, children: nil,
                                  mode: includePermissions ? item.mode & 0o7777 : nil)
        }
        guard let item = try localItem(URL(fileURLWithPath: path)) else { return nil }
        try requireLocalTransferable(item, at: URL(fileURLWithPath: path))
        var mode: UInt32?
        if includePermissions {
            var info = Darwin.stat()
            guard lstat(path, &info) == 0, UInt64(info.st_ino) == item.inode,
                  info.st_mode & S_IFMT == (item.isDirectory ? S_IFDIR : S_IFREG) else { throw SFTPError.message("读取属性时本地项目已变化：\(path)") }
            mode = UInt32(info.st_mode) & 0o7777
        }
        return Snapshot(directory: item.isDirectory, size: item.isDirectory ? nil : item.size,
                              modified: item.modified?.timeIntervalSince1970, inode: item.inode, digest: nil, children: nil, mode: mode)
    }

    func open(_ path: String, remote: Bool, writing: Bool, create: Bool = false,
                    identity: TransferCheckpoint.LocalIdentity? = nil) throws -> Handle {
        try requireParent(path, remote: remote)
        if remote {
            return .remote(try remoteFS.open(path, writing: writing, create: create))
        }
        // 先前通过检查的文件可能已变成 FIFO。打开不能等另一端，否则取消和退出都无法完成。
        let flags = (writing ? O_WRONLY : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = Darwin.open(path, flags | (create ? O_CREAT | O_EXCL : 0), 0o600)
        guard fd >= 0 else { throw SFTPError.message("无法\(writing ? "写入" : "读取")续传文件：\(path)") }
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            _ = Darwin.close(fd); throw SFTPError.message("续传路径不是普通文件：\(path)")
        }
        if let identity {
            do {
                guard try localIdentity(info) == identity else { throw SFTPError.message("本地续传暂存文件身份已变化：\(path)") }
            } catch { _ = Darwin.close(fd); throw error }
        }
        return .local(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
    }

    func localIdentity(_ info: Darwin.stat, directory: Bool = false) throws -> TransferCheckpoint.LocalIdentity {
        guard directory ? info.st_mode & S_IFMT == S_IFDIR : (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) else {
            throw SFTPError.message("本地续传暂存文件已变化或存在硬链接，已停止写入。")
        }
        return TransferCheckpoint.LocalIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
    }

    func localIdentity(_ file: FileHandle) throws -> TransferCheckpoint.LocalIdentity {
        var info = Darwin.stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw SFTPError.message("无法校验本地续传文件句柄。") }
        return try localIdentity(info)
    }

    func localDirectoryIdentity(_ path: String) throws -> TransferCheckpoint.LocalIdentity {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else { throw SFTPError.message("无法校验下载暂存目录。") }
        return try localIdentity(info, directory: true)
    }

    func requireLocalTemporary(_ path: String, identity: TransferCheckpoint.LocalIdentity, directory: Bool = false) throws {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0, try localIdentity(info, directory: directory) == identity else {
            throw SFTPError.message("本地续传暂存路径或文件身份已变化：\(path)")
        }
    }

    func read(_ handle: Handle, offset: UInt64, count: Int = 32768) throws -> Data {
        try transport.waitUntilResumed()
        switch handle {
        case .local(let file): try file.seek(toOffset: offset); return try file.read(upToCount: count) ?? Data()
        case .remote(let handle):
            return try transport.readChunk(handle, offset: offset, count: count)
        }
    }

    func readExactly(_ handle: Handle, offset: UInt64, count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            let part = try read(handle, offset: offset + UInt64(result.count), count: count - result.count)
            guard !part.isEmpty else { throw SFTPError.message("续传校验片段长度已变化。") }
            result.append(part)
        }
        return result
    }

    func write(_ data: Data, to file: FileHandle, offset: UInt64,
               localPath: String, identity: TransferCheckpoint.LocalIdentity?, synchronize: Bool) throws {
        try transport.waitUntilResumed()
        guard let identity, try localIdentity(file) == identity else { throw SFTPError.message("本地续传暂存文件身份已变化。") }
        try requireLocalTemporary(localPath, identity: identity)
        try file.seek(toOffset: offset); try file.write(contentsOf: data)
        if synchronize { try file.synchronize() }
    }

    func close(_ handle: Handle) throws {
        switch handle { case .local(let file): try file.close(); case .remote(let data): try remoteFS.close(data) }
    }

    func hash(_ path: String, remote: Bool, limit: UInt64? = nil, requireEOF: Bool = false) throws -> (SHA256, UInt64) {
        let handle = try open(path, remote: remote, writing: false)
        defer { try? close(handle) }
        var hash = SHA256(), offset: UInt64 = 0
        if case .remote(let handle) = handle {
            offset = try transport.readPayload(handle, limit: limit) { _, data in hash.update(data: data) }
            // 完整摘要按已知长度发请求，再核对末尾。续传前缀不应要求 EOF。
            if requireEOF, let limit, try !transport.readChunk(handle, offset: limit, count: 1).isEmpty {
                throw SFTPError.message("校验期间文件已变化：\(path)")
            }
        } else {
            while limit == nil || offset < limit! {
                let count = Int(min(UInt64(32768), limit.map { $0 - offset } ?? 32768))
                let data = try read(handle, offset: offset, count: count)
                if data.isEmpty { break }
                hash.update(data: data); offset += UInt64(data.count)
            }
        }
        if let limit, offset != limit { throw SFTPError.message("续传片段长度已变化：\(path)") }
        return (hash, offset)
    }

    private static let hex = Array("0123456789abcdef".utf8)

    func digest(_ hash: SHA256) -> String {
        var result = [UInt8]()
        result.reserveCapacity(64)
        for byte in hash.finalize() {
            result.append(Self.hex[Int(byte >> 4)])
            result.append(Self.hex[Int(byte & 0x0f)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    func snapshot(_ path: String, remote: Bool, content: Bool, depth: Int = 0, includePermissions: Bool = false) throws -> Snapshot? {
        guard depth < 64 else { throw SFTPError.message("文件夹嵌套超过 64 层。") }
        guard var item = try metadata(path, remote: remote, includePermissions: includePermissions) else { return nil }
        let before = item
        if item.directory {
            let names = try self.names(path, remote: remote)
            var children: [String: Snapshot] = [:]
            for name in names {
                guard let child = try snapshot(RemoteFile.join(path, name), remote: remote, content: content, depth: depth + 1, includePermissions: includePermissions) else {
                    throw SFTPError.message("目录成员已变化：\(path)")
                }
                guard children[name] == nil else { throw SFTPError.message("目录包含无法区分的同形名称。") }
                children[name] = child
            }
            guard try self.names(path, remote: remote).elementsEqual(names, by: { $0.utf8.elementsEqual($1.utf8) }) else { throw SFTPError.message("目录成员已变化：\(path)") }
            item.children = children
        } else if content {
            let hash = try hash(path, remote: remote, limit: remote ? item.size : nil, requireEOF: true)
            item.digest = digest(hash.0)
        } else {
            // 普通文件只需元数据时，两次连续 LSTAT 之间没有要校验的内容读取。
            return item
        }
        guard try metadata(path, remote: remote, includePermissions: includePermissions) == before else { throw SFTPError.message("校验期间文件已变化：\(path)") }
        return item
    }

    func requireSnapshot(_ expected: Snapshot?, at path: String, remote: Bool, content: Bool) throws {
        guard try snapshot(path, remote: remote, content: content, includePermissions: expected?.mode != nil) == expected else {
            throw SFTPError.message("来源、目标或已完成内容已变化，不能安全续传：\(path)")
        }
    }

    func move(_ source: String, to target: String, remote: Bool) throws {
        try transport.waitUntilResumed()
        try requireParent(source, remote: remote); try requireParent(target, remote: remote)
        if remote { try remoteFS.renamePath(source, to: target) }
        else { try FileManager.default.moveItem(atPath: source, toPath: target) }
    }
}
