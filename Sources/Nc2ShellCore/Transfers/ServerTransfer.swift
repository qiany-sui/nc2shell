import Foundation
import CryptoKit

extension TransferEngine {
    func relocate(_ file: RemoteFile, from directory: String, toDirectory: String, copying: Bool,
                          resolver: @escaping TransferConflictResolver, progress: @escaping Progress) async throws -> TransferResult {
        try RemoteFile.validateName(file.name)
        guard toDirectory.hasPrefix("/"), !toDirectory.contains("\0") else { throw SFTPError.message("目标目录必须是绝对路径。") }
        return try await transport.perform {
            try self.remoteFS.requireDirectory(directory)
            let destination = try self.remoteFS.canonicalPath(toDirectory)
            let source = RemoteFile.join(directory, file.name), target = RemoteFile.join(destination, file.name)
            try self.remoteFS.requireDirectory(destination)
            let current = try self.remoteFS.stat(source)
            guard self.remoteFS.matchesSelectedAttributes(file, current: current) else {
                throw SFTPError.message("来源项目已变化，请刷新后重试：\(source)")
            }
            try self.remoteFS.requireTransferable(file, at: source)
            guard !source.utf8.elementsEqual(target.utf8), !source.utf8.starts(with: (target + "/").utf8),
                  !(file.kind == .directory && (destination.utf8.elementsEqual(source.utf8) || destination.utf8.starts(with: (source + "/").utf8))) else {
                throw SFTPError.message("不能将项目移动或复制到自身、后代目录或覆盖其父目录。")
            }
            // 目录 rename 也先检查整棵树，避免绕过复制流程中的链接与特殊文件限制。
            _ = try self.inspectRemoteTree(source, depth: 0)
            try self.remoteFS.requireRemoteSnapshot(current, at: source)
            let validateLocation = {
                try self.remoteFS.requireDirectory(directory)
                guard try self.remoteFS.canonicalPath(toDirectory).utf8.elementsEqual(destination.utf8) else { throw SFTPError.message("目标目录在操作期间已变化。") }
                try self.remoteFS.requireDirectory(destination)
            }
            var bytes: UInt64 = 0, skipped = 0
            do {
                try self.relocateResolving(source, target, copying: copying, depth: 0, bytes: &bytes, skipped: &skipped,
                                           resolver: resolver, progress: progress, validateLocation: validateLocation)
                return TransferResult(bytes: bytes, skippedCount: skipped)
            } catch {
                throw SFTPError.message("\(copying ? "复制" : "移动")未完成：\(error.localizedDescription)\n来源：\(source)\n目标：\(target)\n部分项目可能已生效，请刷新确认；已完成内容不会回滚。")
            }
        }
    }

    private func inspectRemoteTree(_ path: String, depth: Int) throws -> UInt64 {
        guard depth < 64 else { throw SFTPError.message("文件夹嵌套超过 64 层。") }
        try remoteFS.requireDirectory((path as NSString).deletingLastPathComponent)
        let item = try remoteFS.stat(path)
        try remoteFS.requireTransferable(item, at: path)
        if item.kind == .file { return item.size }
        try remoteFS.requireDirectory(path)
        var bytes: UInt64 = 0
        for child in try remoteFS.readDirectory(path) {
            let size = try inspectRemoteTree(RemoteFile.join(path, child.name), depth: depth + 1)
            let (total, overflow) = bytes.addingReportingOverflow(size)
            guard !overflow else { throw SFTPError.message("远程目录大小超出可用范围。") }
            bytes = total
        }
        return bytes
    }

    private func relocateResolving(_ source: String, _ requested: String, copying: Bool, depth: Int,
                                   bytes: inout UInt64, skipped: inout Int, resolver: @escaping TransferConflictResolver,
                                   progress: Progress, validateLocation: () throws -> Void) throws {
        guard depth < 64 else { throw SFTPError.message("文件夹嵌套超过 64 层。") }
        try validateLocation()
        let sourceParent = (source as NSString).deletingLastPathComponent
        let parent = (requested as NSString).deletingLastPathComponent
        try remoteFS.requireDirectory(sourceParent); try remoteFS.requireDirectory(parent)
        let item = try remoteFS.stat(source)
        try remoteFS.requireTransferable(item, at: source)
        var target = requested, existing = try remoteFS.remoteItem(target)
        var previous: Snapshot?
        if let destination = existing {
            try remoteFS.requireTransferable(destination, at: target)
            // 必须能发现等待选择期间的子项改写。旧内容不可读时仍允许跳过、合并或保留两份。
            let evidence = Result { try storage.snapshot(target, remote: true, content: true, depth: depth, includePermissions: true) }
            try transport.checkCancellation()
            let choice = try TransferConflictPolicy(transport: transport).resolve(TransferConflict(sourcePath: source, destinationPath: target,
                                                      sourceIsDirectory: item.kind == .directory, destinationIsDirectory: destination.kind == .directory,
                                                      canKeepBoth: true, sourceSize: item.conflictSize,
                                                      destinationSize: destination.conflictSize,
                                                      sourceModifiedTime: item.conflictModifiedTime,
                                                      destinationModifiedTime: destination.conflictModifiedTime), with: resolver)
            try validateLocation()
            try remoteFS.requireDirectory(sourceParent); try remoteFS.requireDirectory(parent)
            try remoteFS.requireRemoteSnapshot(item, at: source); try remoteFS.requireRemoteSnapshot(destination, at: target)
            if choice == .skip { skipped += 1; return }
            if choice == .merge {
                try remoteFS.requireDirectory(source); try remoteFS.requireDirectory(target)
                for child in try remoteFS.readDirectory(source) {
                    try remoteFS.requireDirectory(source); try remoteFS.requireDirectory(target)
                    try relocateResolving(RemoteFile.join(source, child.name), RemoteFile.join(target, child.name), copying: copying,
                                          depth: depth + 1, bytes: &bytes, skipped: &skipped, resolver: resolver,
                                          progress: progress, validateLocation: validateLocation)
                }
                if !copying {
                    try remoteFS.requireDirectory(source)
                    // 跳过及外部新增内容留在源目录；只用 RMDIR 删除已空目录，绝不递归清源。
                    if try remoteFS.readDirectory(source).isEmpty {
                        try remoteFS.remove(source, directory: true)
                    }
                }
                return
            }
            if choice == .keepBoth {
                let names = CopyName(item.name, directory: item.kind == .directory)
                target = try names.available(in: parent) { try remoteFS.remoteItem($0) != nil }
                existing = nil
            } else {
                guard let snapshot = try evidence.get() else { throw SFTPError.message("原目标已变化，请刷新后重试。") }
                previous = snapshot
            }
        }
        func revalidate() throws {
            if let previous { try storage.requireSnapshot(previous, at: target, remote: true, content: true) }
            try validateLocation(); try remoteFS.requireDirectory(parent); try remoteFS.requireDirectory(sourceParent)
            try remoteFS.requireRemoteSnapshot(item, at: source); try remoteFS.requireRemoteSnapshot(existing, at: target)
        }
        if copying {
            let temporary = RemoteFile.join(parent, ".nc2shell-copy-\(UUID().uuidString)")
            do {
                let copied = try copyRemoteTree(source, temporary, depth: depth, total: &bytes, progress: progress, verify: previous != nil)
                try revalidate()
                if let previous {
                    try replaceRemote(temporary, target, previous: previous) {
                        guard let installed = try storage.snapshot(target, remote: true, content: true, depth: depth) else {
                            throw SFTPError.message("复制目标已变化。")
                        }
                        _ = try Execution.remoteResult(copied, installed: installed, verifyContent: true)
                    }
                }
                else { try remoteFS.renamePath(temporary, to: target) }
            } catch {
                throw SFTPError.message("\(error.localizedDescription)\n未完成内容可能保留在：\(temporary)")
            }
        } else {
            let movedBytes = try inspectRemoteTree(source, depth: depth)
            let (total, overflow) = bytes.addingReportingOverflow(movedBytes)
            guard !overflow else { throw SFTPError.message("远程目录大小超出可用范围。") }
            try revalidate()
            if let previous {
                guard let moved = try storage.snapshot(source, remote: true, content: false, depth: depth, includePermissions: true) else {
                    throw SFTPError.message("移动来源已变化。")
                }
                try replaceRemote(source, target, previous: previous) {
                    try storage.requireSnapshot(moved, at: target, remote: true, content: false)
                }
            }
            else { try remoteFS.renamePath(source, to: target) }
            bytes = total; progress(bytes)
        }
    }

    private func copyRemoteTree(_ source: String, _ target: String, depth: Int, total: inout UInt64, progress: Progress, verify: Bool) throws -> Snapshot {
        guard depth < 64 else { throw SFTPError.message("文件夹嵌套超过 64 层。") }
        try remoteFS.requireDirectory((source as NSString).deletingLastPathComponent)
        try remoteFS.requireDirectory((target as NSString).deletingLastPathComponent)
        let item = try remoteFS.stat(source)
        try remoteFS.requireTransferable(item, at: source)
        var result = Snapshot(directory: item.kind == .directory)
        if item.kind == .directory {
            try remoteFS.requireDirectory(source)
            try remoteFS.makeDirectory(target)
            if verify { result.children = [:] }
            for child in try remoteFS.readDirectory(source) {
                let copied = try copyRemoteTree(RemoteFile.join(source, child.name), RemoteFile.join(target, child.name),
                                                depth: depth + 1, total: &total, progress: progress, verify: verify)
                result.children?[child.name] = copied
            }
        } else {
            let readHandle = try remoteFS.open(source, writing: false)
            defer { try? remoteFS.close(readHandle) }
            let writeHandle = try remoteFS.open(target, writing: true, create: true)
            var closed = false
            defer { if !closed { try? remoteFS.close(writeHandle) } }
            var pending: [(offset: UInt64, data: Data)] = []
            var hash = SHA256()
            result.size = try transport.readPayload(readHandle, limit: item.hasSize ? item.size : nil) { offset, data in
                if verify { hash.update(data: data) }
                pending.append((offset, data))
                if pending.count >= min(transport.payloadWindow(.upload), transport.payloadWindow(.download)) {
                    try transport.writePayload(pending, handle: writeHandle) { _, data in total += UInt64(data.count); progress(total) }
                    pending.removeAll(keepingCapacity: true)
                }
            }
            if !pending.isEmpty {
                try transport.writePayload(pending, handle: writeHandle) { _, data in total += UInt64(data.count); progress(total) }
            }
            try remoteFS.close(writeHandle); closed = true
            if verify { result.digest = storage.digest(hash) }
        }
        try remoteFS.requireDirectory((source as NSString).deletingLastPathComponent)
        try remoteFS.requireRemoteSnapshot(item, at: source)
        return result
    }

    private func replaceRemote(_ temporary: String, _ target: String, previous: Snapshot, verifyInstalled: () throws -> Void) throws {
        let parent = (target as NSString).deletingLastPathComponent
        let backup = RemoteFile.join(parent, ".nc2shell-backup-\(UUID().uuidString)")
        do {
            try TransferInstaller(storage: storage, remote: true).install(temporary, as: target, backup: backup,
                                                                         replacing: previous, verifyInstalled: verifyInstalled)
        } catch {
            throw SFTPError.message("\(error.localizedDescription)\n目标：\(target)\n备份：\(backup)")
        }
    }
}

private extension RemoteFile {
    var conflictSize: UInt64? { kind == .file && hasSize ? size : nil }
    var conflictModifiedTime: UInt32? { kind == .file ? modifiedTime : nil }
}
