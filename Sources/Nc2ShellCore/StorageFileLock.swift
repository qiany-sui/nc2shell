import Foundation
import Darwin

/// 不删除锁文件，避免另一进程仍锁着旧 inode 时出现两把不同的锁。
package final class StorageFileLock: Sendable {
    private let descriptor: Int32

    package init(_ url: URL, protecting name: String, shared: Bool = false) throws {
        let parent = url.deletingLastPathComponent().standardizedFileURL
        guard parent.resolvingSymlinksInPath() == parent else { throw ProfileError("\(name)目录包含符号链接：\(parent.path)") }
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProfileError("无法打开\(name)锁：\(url.path)") }
        var opened = Darwin.stat(), named = Darwin.stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, opened.st_nlink == 1,
              opened.st_size == 0, flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0,
              lstat(url.path, &named) == 0, opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
            _ = Darwin.close(fd)
            throw ProfileError("\(name)正在使用，或锁文件身份异常，请稍后重试：\(url.path)")
        }
        descriptor = fd
    }

    func requireIdentity(at url: URL) throws {
        var opened = Darwin.stat(), named = Darwin.stat()
        guard fstat(descriptor, &opened) == 0, opened.st_nlink == 1, opened.st_size == 0,
              lstat(url.path, &named) == 0, named.st_dev == opened.st_dev, named.st_ino == opened.st_ino else {
            throw ProfileError("锁文件已变化，请停止操作并重新核对：\(url.path)")
        }
    }

    deinit { _ = flock(descriptor, LOCK_UN); _ = Darwin.close(descriptor) }
}
