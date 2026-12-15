import Foundation
import Combine
import Darwin
import Nc2ShellCore

/// 所有会话共用路径占用；旧任务完成清理前，调用方必须保留预约。
@MainActor
final class TransferPathReservations {
    static let shared = TransferPathReservations()
    let changes = PassthroughSubject<Void, Never>()

    struct Scope: Sendable {
        fileprivate enum Location: Sendable { case local, remote }
        fileprivate let location: Location
        fileprivate let writes: Bool
        fileprivate let components: [String]
        private let originalLocalPath: String?
        private let canonicalLocalPath: String?

        static func capture(roots: [RecoverableTransfer.Root], upload: Bool) throws -> [Scope] {
            try roots.flatMap { root in
                try validate(root.localPath); try validate(root.remotePath)
                let local = try canonicalLocal(root.localPath)
                return [Scope(location: .local, writes: !upload, components: familyComponents(local),
                              originalLocalPath: root.localPath, canonicalLocalPath: local),
                        // SSH 别名和不同账户仍可能访问同一目录，远端不按连接配置分区。
                        Scope(location: .remote, writes: upload, components: familyComponents(root.remotePath),
                              originalLocalPath: nil, canonicalLocalPath: nil)]
            }
        }

        func revalidate() throws {
            if let originalLocalPath, let canonicalLocalPath,
               try !Self.canonicalLocal(originalLocalPath).utf8.elementsEqual(canonicalLocalPath.utf8) {
                throw ProfileError("本地路径在排队期间已变化，请重新添加传输：\(originalLocalPath)")
            }
        }

        private static func canonicalLocal(_ path: String) throws -> String {
            var ancestor = URL(fileURLWithPath: path), missing: [String] = []
            while true {
                var metadata = stat()
                if lstat(ancestor.path, &metadata) == 0 {
                    guard let resolved = realpath(ancestor.path, nil) else {
                        throw ProfileError("无法确认本地路径，请检查目录与访问权限：\(path)")
                    }
                    defer { free(resolved) }
                    var canonical = URL(fileURLWithPath: String(cString: resolved))
                    for component in missing.reversed() { canonical.appendPathComponent(component) }
                    return canonical.path
                }
                guard errno == ENOENT, ancestor.path != "/" else {
                    throw ProfileError("无法确认本地路径，请检查目录与访问权限：\(path)")
                }
                // 目标尚不存在时，Foundation 不一定解析父目录别名，改为解析最近现有祖先。
                missing.append(ancestor.lastPathComponent)
                ancestor.deleteLastPathComponent()
            }
        }

        private static func validate(_ path: String) throws {
            let components = path.split(separator: "/")
            guard path.hasPrefix("/"), !path.contains("\0"), !components.contains("."), !components.contains("..") else {
                throw ProfileError("传输路径必须是绝对路径，且不能包含 NUL、. 或 .. 路径段。")
            }
        }

        private static func familyComponents(_ path: String) -> [String] {
            let temporaryPrefixes = [".nc2shell-upload-", ".nc2shell-download-", ".nc2shell-backup-", ".nc2shell-copy-"]
            let guarded = path.split(separator: "/").prefix { component in
                let name = component.lowercased()
                return !temporaryPrefixes.contains { name.hasPrefix($0) }
            }
            // 显式选择暂存内容时扩大到父目录，避免读取另一任务尚未完成的隐藏文件。
            return guarded.map { component in
                var name = String(component).folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                    .precomposedStringWithCanonicalMapping
                // 目录在全名后加序号，文件在最后一个扩展名前加序号；祖先段也必须比较名称族。
                let suffix = #" \((?:[2-9]|[1-9][0-9]+)\)\z"#
                while true {
                    let previous = name
                    name = name.replacingOccurrences(of: suffix, with: "", options: .regularExpression)
                    let ext = (name as NSString).pathExtension
                    if !ext.isEmpty {
                        let stem = (name as NSString).deletingPathExtension
                        name = stem.replacingOccurrences(of: suffix, with: "", options: .regularExpression) + "." + ext
                    }
                    if name == previous { return name }
                }
            }
        }
    }

    // 在后台按完整路径和祖先路径建立集合。只比较一侧完整路径与另一侧祖先，避免把同父目录的兄弟项当成冲突。
    struct ScopeSet: Sendable {
        private struct Path: Hashable, Sendable {
            let location: Scope.Location
            let components: ArraySlice<String>
        }

        private struct Paths: Sendable {
            var exact = Set<Path>()
            var ancestors = Set<Path>()

            mutating func insert(_ scope: Scope) {
                exact.insert(Path(location: scope.location, components: scope.components[...]))
                for end in 0...scope.components.count {
                    ancestors.insert(Path(location: scope.location, components: scope.components[..<end]))
                }
            }

            mutating func formUnion(_ other: Paths) {
                exact.formUnion(other.exact)
                ancestors.formUnion(other.ancestors)
            }

            func overlaps(_ other: Paths) -> Bool {
                !exact.isDisjoint(with: other.ancestors) || !ancestors.isDisjoint(with: other.exact)
            }
        }

        private var reads = Paths()
        private var writes = Paths()
        var isEmpty: Bool { reads.exact.isEmpty && writes.exact.isEmpty }

        init(_ scopes: [Scope]) {
            for scope in scopes {
                if scope.writes { writes.insert(scope) }
                else { reads.insert(scope) }
            }
        }

        mutating func formUnion(_ other: ScopeSet) {
            if isEmpty { self = other; return }
            reads.formUnion(other.reads)
            writes.formUnion(other.writes)
        }

        func conflicts(with other: ScopeSet) -> Bool {
            writes.overlaps(other.writes) || writes.overlaps(other.reads) || reads.overlaps(other.writes)
        }
    }

    private enum Reservation { case paths(ScopeSet), exclusive }
    private var reservations: [UUID: Reservation] = [:]
    private var changeScheduled = false
    private(set) var releaseRevision: UInt64 = 0
    private var preparing: Set<UUID> = []
    var isIdle: Bool { reservations.isEmpty && preparing.isEmpty }
    var isExclusive: Bool {
        if case .exclusive? = reservations.values.first { return true }
        return false
    }

    // 路径尚未解析时也不能让文件管理或退出越过刚提交的任务。
    func beginPreparing(_ id: UUID) {
        preparing.insert(id)
        notifyChange()
    }

    func endPreparing(_ id: UUID) {
        preparing.remove(id)
        notifyChange()
    }

    func acquire(id: UUID, scopes: ScopeSet) -> Bool {
        guard reservations[id] == nil else { return false }
        guard !scopes.isEmpty else { return acquireExclusive(id: id) }
        for reservation in reservations.values {
            switch reservation {
            case .exclusive: return false
            case .paths(let occupied):
                if scopes.conflicts(with: occupied) { return false }
            }
        }
        reservations[id] = .paths(scopes)
        notifyChange()
        return true
    }

    func acquireExclusive(id: UUID) -> Bool {
        guard isIdle else { return false }
        reservations[id] = .exclusive
        notifyChange()
        return true
    }

    func release(id: UUID) {
        guard reservations.removeValue(forKey: id) != nil else { return }
        releaseRevision &+= 1
        notifyChange()
    }

    private func notifyChange() {
        guard !changeScheduled else { return }
        changeScheduled = true
        // 完成回调可能同步入队；合并到下一轮主队列，避免跨会话调度重入。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.changeScheduled = false
            self.changes.send()
        }
    }
}
