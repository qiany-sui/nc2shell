import Foundation

struct TransferConflictPolicy {
    let transport: SFTPTransport

    func resolve(_ conflict: TransferConflict, with resolver: @escaping TransferConflictResolver) throws -> TransferConflictChoice {
        let choice = try transport.waitForDecision(conflict, with: resolver)
        if choice == .cancel { throw SFTPError.message("传输已取消。") }
        if choice == .merge && !(conflict.sourceIsDirectory && conflict.destinationIsDirectory) {
            throw SFTPError.message("只有两个文件夹才可以合并。")
        }
        if choice == .keepBoth && !conflict.canKeepBoth {
            throw SFTPError.message("Finder 已指定最终名称，不能更改拖出项目的目标。")
        }
        return choice
    }
}

/// 生成和恢复都只接受同一种编号，校验已有目标无需逐次试到第十万个名称。
struct CopyName {
    private static let indices = 2...100_001
    private let prefix: String
    private let suffix: String

    init(_ name: String, directory: Bool) {
        let ext = directory ? "" : (name as NSString).pathExtension
        prefix = (ext.isEmpty ? name : (name as NSString).deletingPathExtension) + " ("
        suffix = ext.isEmpty ? ")" : ")." + ext
    }

    func matches(_ candidate: String) -> Bool {
        let digits = candidate.utf8.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)
        guard digits.count <= 6, let index = Int(String(decoding: digits, as: UTF8.self)), Self.indices.contains(index) else { return false }
        return candidate.utf8.elementsEqual(name(index).utf8)
    }

    func available(in parent: String, occupied: (String) throws -> Bool) throws -> String {
        for index in Self.indices {
            let path = RemoteFile.join(parent, name(index))
            if try !occupied(path) { return path }
        }
        throw SFTPError.message("无法为此项目找到可用的副本名称。")
    }

    private func name(_ index: Int) -> String { prefix + String(index) + suffix }
}
