import Foundation
import Darwin
import CryptoKit

/// 描述、检查点和日志都可能在持锁期间被应用以外的程序替换。
struct CheckpointFile: Equatable, Sendable {
    static let limit = 64 * 1024 * 1024

    struct Revision: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ info: Darwin.stat) throws {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, (0...Int64(limit)).contains(info.st_size) else {
                throw ProfileError("检查点不是独立的普通文件，或超过大小限制。")
            }
            device = info.st_dev
            inode = info.st_ino
            size = Int(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }

        static func named(_ url: URL) throws -> Revision? {
            var info = Darwin.stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw ProfileError("无法检查本地恢复资料：\(url.path)")
            }
            return try Revision(info)
        }

        static func opened(_ fd: Int32) throws -> Revision {
            var info = Darwin.stat()
            guard fstat(fd, &info) == 0 else { throw ProfileError("无法检查本地恢复资料。") }
            return try Revision(info)
        }
    }

    let url: URL
    let revision: Revision
    let digest: Data

    static func read(_ url: URL, maximumSize: Int = limit) throws -> (Data, Revision)? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw ProfileError("无法读取续传检查点：\(url.path)")
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let before = try Revision.opened(fd)
        guard before.size <= maximumSize else { throw ProfileError("检查点资料超过大小限制。") }
        var bytes = Data()
        while bytes.count < before.size {
            guard let part = try file.read(upToCount: before.size - bytes.count + 1), !part.isEmpty else { break }
            if bytes.isEmpty { bytes = part } else { bytes.append(part) }
        }
        guard bytes.count == before.size, try Revision.opened(fd) == before, try Revision.named(url) == before else {
            throw ProfileError("本地恢复资料在读取期间变化：\(url.path)")
        }
        return (bytes, before)
    }

    static func evidence(_ url: URL) throws -> CheckpointFile {
        guard let (bytes, revision) = try read(url) else { throw ProfileError("本地恢复资料已丢失：\(url.path)") }
        return CheckpointFile(url: url, revision: revision, digest: Data(SHA256.hash(data: bytes)))
    }
}
