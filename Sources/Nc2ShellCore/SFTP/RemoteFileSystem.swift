import Foundation

/// 所有远端目录、属性与文件句柄操作都在所属通道的队列上执行。
struct RemoteFileSystem: Sendable {
    let transport: SFTPTransport

    func list(path: String) async throws -> (path: String, files: [RemoteFile]) {
        try await transport.perform {
            let canonical = try self.canonicalPath(path)
            return (canonical, try self.readDirectory(canonical))
        }
    }

    func search(directory: String, query: String, includeHidden: Bool,
                       progress: @escaping @Sendable (RemoteSearchSnapshot) -> Void = { _ in }) async throws -> RemoteSearchSnapshot {
        guard !query.isEmpty, !query.contains("\0") else { throw SFTPError.message("搜索名称不能为空或包含空字符。") }
        return try await transport.perform {
            var result = RemoteSearchSnapshot()
            var lastReport = ProcessInfo.processInfo.systemUptime
            func skip(_ path: String, _ reason: String) {
                result.skippedCount += 1
                if result.issues.count < 100 { result.issues.append(.init(path: path, reason: reason)) }
            }
            func scan(_ path: String, depth: Int) throws {
                try self.transport.checkCancellation()
                guard depth < 64 else { skip(path, "文件夹嵌套达到 64 层，未继续深入。"); return }
                result.currentDirectory = path
                if ProcessInfo.processInfo.systemUptime - lastReport >= 0.1 {
                    progress(result); lastReport = ProcessInfo.processInfo.systemUptime
                }
                let entries: [RemoteFile]
                do {
                    // 每层重新检查规范路径和类型，避免按目录列表中的旧类型进入链接。
                    try self.requireDirectory(path)
                    entries = try self.readDirectory(path)
                } catch SFTPError.status(let code, let reason) where depth > 0 && (code == 2 || code == 3) {
                    skip(path, SFTPError.status(code, reason).localizedDescription)
                    return
                }
                for entry in entries where includeHidden || !entry.name.hasPrefix(".") {
                    try self.transport.checkCancellation()
                    result.scannedCount += 1
                    let child = RemoteFile.join(path, entry.name)
                    if entry.name.range(of: query, options: .caseInsensitive) != nil {
                        result.matches.append(.init(path: child, file: entry))
                        if result.matches.count == 1000 { result.truncated = true; return }
                    }
                    if entry.kind == .directory { try scan(child, depth: depth + 1) }
                    if result.truncated { return }
                    if ProcessInfo.processInfo.systemUptime - lastReport >= 0.1 {
                        progress(result); lastReport = ProcessInfo.processInfo.systemUptime
                    }
                }
            }
            do { try scan(directory, depth: 0) }
            catch { progress(result); throw error }
            progress(result)
            return result
        }
    }

    func createDirectory(in directory: String, name: String) async throws {
        try RemoteFile.validateName(name)
        try await transport.perform {
            try self.requireDirectory(directory)
            let target = RemoteFile.join(directory, name)
            try self.requireMissing(target)
            try self.makeDirectory(target)
        }
    }

    func rename(_ file: RemoteFile, in directory: String, to name: String) async throws {
        try RemoteFile.validateName(file.name); try RemoteFile.validateName(name)
        try await transport.perform {
            try self.requireDirectory(directory)
            let source = RemoteFile.join(directory, file.name)
            guard !file.name.utf8.elementsEqual(name.utf8) else { return }
            let target = RemoteFile.join(directory, name)
            try self.requireMissing(target)
            try self.requireSelected(file, current: self.stat(source), at: source)
            // 使用 v3 RENAME 的不覆盖语义，不启用 posix-rename 扩展。
            try self.renamePath(source, to: target)
        }
    }

    func setPermissions(_ file: RemoteFile, in directory: String, permissions: UInt32) async throws {
        try RemoteFile.validateName(file.name)
        let mode = try RemotePermissions.mode(original: file.mode, permissions: permissions)
        guard file.kind == .file || file.kind == .directory else { throw SFTPError.message("只能修改普通文件或文件夹的权限。") }
        try await transport.perform {
            try self.requireDirectory(directory)
            let path = RemoteFile.join(directory, file.name)
            guard try self.matchesSelectedAttributes(file, current: self.stat(path)) else {
                throw SFTPError.message("远程项目已变化，请刷新后重新确认：\(path)")
            }
            guard mode != file.mode & 0o7777 else { return }
            var body = SFTPWriter(); body.text(path); body.uint32(4); body.uint32(mode)
            do {
                // 只发送权限字段，不能顺带改变长度、所有者或时间。
                _ = try self.transport.request(9, body, expecting: 101)
                let actual = try self.stat(path)
                guard actual.kind == file.kind, actual.mode & 0o7777 == mode else {
                    throw SFTPError.message("服务器返回的权限与所设权限不一致。")
                }
            } catch {
                throw SFTPError.message("修改权限未确认完成：\(path)\n\(error.localizedDescription)\n权限可能已生效，请刷新确认。")
            }
        }
    }

    func delete(_ file: RemoteFile, in directory: String) async throws {
        try RemoteFile.validateName(file.name)
        try await transport.perform {
            try self.requireDirectory(directory)
            let target = RemoteFile.join(directory, file.name)
            do { try self.deleteTree(target, depth: 0, selected: file) }
            catch { throw SFTPError.message("删除 \(target) 未完成：\(error.localizedDescription)\n部分内容可能已永久删除，无法撤销。") }
        }
    }

    func close(_ handle: Data) throws {
        var body = SFTPWriter(); body.string(handle)
        _ = try transport.request(4, body, expecting: 101)
    }

    func stat(_ path: String) throws -> RemoteFile {
        var body = SFTPWriter(); body.text(path)
        var response = try transport.request(7, body, expecting: 105)
        let attrs = try response.attributes()
        return RemoteFile(name: (path as NSString).lastPathComponent, size: attrs.size, mode: attrs.mode, modifiedTime: attrs.modifiedTime, hasSize: attrs.hasSize)
    }

    func canonicalPath(_ path: String) throws -> String {
        var body = SFTPWriter(); body.text(path)
        var response = try transport.request(16, body, expecting: 104)
        guard try response.uint32() == 1 else { throw response.malformed("服务器返回了无效的目录路径。") }
        let canonical = try response.text()
        guard canonical.hasPrefix("/"), !canonical.contains("\0") else { throw SFTPError.message("目录路径必须是绝对路径。") }
        return canonical
    }

    func requireDirectory(_ directory: String) throws {
        guard directory.hasPrefix("/"), !directory.contains("\0"),
              !directory.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw SFTPError.message("目录路径无效，请刷新后重试。")
        }
        // 目录或其祖先被换成链接时拒绝操作，避免递归进入另一个目标。
        guard try canonicalPath(directory).utf8.elementsEqual(directory.utf8), try stat(directory).kind == .directory else {
            throw SFTPError.message("远程目录已变化，请刷新后重试。")
        }
    }

    private func requireSelected(_ file: RemoteFile, current: RemoteFile, at path: String, allowLink: Bool = false) throws {
        guard file.kind == .file || file.kind == .directory || (allowLink && file.kind == .symbolicLink) else {
            throw SFTPError.message("暂不操作符号链接或特殊文件。")
        }
        guard matchesSelectedAttributes(file, current: current) else {
            throw SFTPError.message("远程项目已变化，请刷新后重新确认：\(path)")
        }
    }

    func matchesSelectedAttributes(_ selected: RemoteFile, current: RemoteFile) -> Bool {
        // READDIR 可以缺少可选属性，只比较用户选择时实际已知的值。
        current.mode == selected.mode &&
            (!selected.hasSize || (current.hasSize && current.size == selected.size)) &&
            (selected.modifiedTime == nil || current.modifiedTime == selected.modifiedTime)
    }

    func deleteTree(_ path: String, depth: Int, selected: RemoteFile? = nil) throws {
        try transport.checkCancellation()
        guard depth < 64 else { throw SFTPError.message("文件夹嵌套超过 64 层。") }
        try requireDirectory((path as NSString).deletingLastPathComponent)
        let entry = try stat(path)
        // 只在进入时比对目录快照，删除子项本身就可能改变父目录的大小和时间。
        if let selected { try requireSelected(selected, current: entry, at: path, allowLink: depth > 0) }
        if entry.kind == .directory {
            try requireDirectory(path)
            for child in try readDirectory(path) {
                try deleteTree(RemoteFile.join(path, child.name), depth: depth + 1, selected: child)
            }
            try requireDirectory(path)
            try remove(path, directory: true)
        } else if entry.kind == .file || entry.kind == .symbolicLink {
            // REMOVE 删除链接本身；绝不遍历链接指向的文件或目录。
            try remove(path, directory: false)
        } else { throw SFTPError.message("暂不删除特殊文件：\(path)") }
    }

    func requireMissing(_ path: String) throws {
        do { _ = try stat(path) }
        catch SFTPError.status(2, _) { return }
        throw SFTPError.message("远端已存在同名文件或目录，请更换名称或目标目录。")
    }

    func readDirectory(_ path: String) throws -> [RemoteFile] {
        var body = SFTPWriter(); body.text(path)
        var opened = try transport.request(11, body, expecting: 102)
        let handle = try opened.string()
        defer { try? close(handle) }
        body = SFTPWriter(); body.string(handle)
        var files: [RemoteFile] = [], names = Set<String>()
        while true {
            var response: SFTPReader
            do { response = try transport.request(12, body, expecting: 104) }
            catch SFTPError.status(1, _) { break }
            let count = try response.uint32()
            guard count > 0 else { throw response.malformed("服务器返回了空的目录数据包。") }
            guard count <= 100_000, files.count + Int(count) <= 100_000 else { throw SFTPError.message("目录条目过多或响应无效。") }
            for _ in 0..<count {
                let name = try response.text(); _ = try response.string()
                let attrs = try response.attributes()
                if name == "." || name == ".." { continue }
                try RemoteFile.validateName(name)
                // 检查点的 JSON 字典不能同时表示规范等价的两个键，整份列表须拒绝歧义。
                guard names.insert(name).inserted else {
                    throw SFTPError.message(names.containsPath(name) ? "服务器返回了重复文件名。" : "服务器返回了无法区分的同形文件名。")
                }
                files.append(RemoteFile(name: name, size: attrs.size, mode: attrs.mode, modifiedTime: attrs.modifiedTime, hasSize: attrs.hasSize))
            }
        }
        return files.sorted {
            if ($0.kind == .directory) != ($1.kind == .directory) { return $0.kind == .directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func remoteItem(_ path: String) throws -> RemoteFile? {
        do { return try stat(path) } catch SFTPError.status(2, _) { return nil }
    }

    func requireTransferable(_ item: RemoteFile, at path: String) throws {
        guard item.kind == .file || item.kind == .directory else {
            throw SFTPError.message("暂不传输或覆盖符号链接及特殊文件：\(path)")
        }
    }

    func requireRemoteSnapshot(_ snapshot: RemoteFile?, at path: String) throws {
        guard try remoteItem(path) == snapshot else {
            throw SFTPError.message("目标项目在等待或传输期间已变化，请刷新后重试：\(path)")
        }
    }

    func renamePath(_ source: String, to target: String) throws {
        var body = SFTPWriter(); body.text(source); body.text(target)
        _ = try transport.request(18, body, expecting: 101)
    }

    func makeDirectory(_ path: String) throws {
        var body = SFTPWriter(); body.text(path); body.uint32(0)
        _ = try transport.request(14, body, expecting: 101)
    }

    func remove(_ path: String, directory: Bool) throws {
        var body = SFTPWriter(); body.text(path)
        _ = try transport.request(directory ? 15 : 13, body, expecting: 101)
    }

    func open(_ path: String, writing: Bool, create: Bool = false) throws -> Data {
        var body = SFTPWriter(); body.text(path); body.uint32(writing ? (create ? 2 | 8 | 32 : 2) : 1); body.uint32(0)
        var response = try transport.request(3, body, expecting: 102)
        return try response.string()
    }

    func setAttributes(at path: String, directory: Bool, permissions: UInt32?, modifiedTime: UInt32?) throws {
        var query = SFTPWriter(); query.text(path)
        var response = try transport.request(7, query, expecting: 105)
        let current = try response.attributes()
        guard current.mode & 0o170000 == (directory ? 0o040000 : 0o100000) else {
            throw SFTPError.message("属性目标类型已变化：\(path)")
        }
        var body = SFTPWriter(); body.text(path)
        body.uint32((permissions == nil ? 0 : 4) | (modifiedTime == nil ? 0 : 8))
        if let mode = permissions { body.uint32(mode) }
        if let time = modifiedTime {
            guard let accessed = current.accessedTime else { throw SFTPError.message("服务器未提供访问时间，无法在保留访问时间的同时修改 mtime：\(path)") }
            body.uint32(accessed); body.uint32(time)
        }
        _ = try transport.request(9, body, expecting: 101)
    }
}
