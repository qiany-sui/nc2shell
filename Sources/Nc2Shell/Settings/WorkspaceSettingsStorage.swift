import CryptoKit
import Foundation
import Nc2ShellCore

struct WorkspaceSettingsStorage {
    typealias Revisions = (ConfigurationRevision, ConfigurationRevision)
    struct Unresolved: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let terminal: ConfigurationFile<TerminalPreferences>
    let transfer: ConfigurationFile<TransferPreferences>

    // 标记只描述新旧内容。恢复位置始终来自应用配置，绝不从标记读取路径。
    struct Pending: Codable {
        let oldTerminal: Data?
        let oldTransfer: Data?
        let newTerminal: Data
        let newTransfer: Data
        let checksum: Data

        init(before: Revisions, after: Revisions) throws {
            guard let first = after.0.data, let second = after.1.data else { throw ProfileError("缺少待保存的设置。") }
            oldTerminal = before.0.data
            oldTransfer = before.1.data
            newTerminal = first
            newTransfer = second
            checksum = try Self.digest([oldTerminal, oldTransfer, first, second])
        }

        private static func digest(_ contents: [Data?]) throws -> Data {
            try Data(SHA256.hash(data: JSONEncoder().encode(contents)))
        }

        func verify() throws {
            guard try checksum == Self.digest([oldTerminal, oldTransfer, newTerminal, newTransfer]) else {
                throw ProfileError("设置恢复记录校验失败。")
            }
        }
    }

    var marker: ConfigurationFile<Pending?> {
        ConfigurationFile(url: terminal.url.appendingPathExtension("pending"), initial: nil) { pending in
            guard let pending else { throw ProfileError("设置恢复记录为空。") }
            try pending.verify()
            return pending
        }
    }

    func load() -> (LoadedConfiguration<TerminalPreferences>, LoadedConfiguration<TransferPreferences>) {
        do {
            return try withSettingsLocks {
                (LoadedConfiguration(terminal), LoadedConfiguration(transfer))
            }
        } catch {
            return (LoadedConfiguration(terminal, failure: error), LoadedConfiguration(transfer, failure: error))
        }
    }

    func save(_ first: TerminalPreferences, _ second: TransferPreferences, replacing before: Revisions) throws -> Revisions {
        let after = try (terminal.prepared(first), transfer.prepared(second))
        let pending = try Pending(before: before, after: after)
        return try withSettingsLocks {
            try before.0.requireUnchanged()
            try before.1.requireUnchanged()
            let written = try marker.save(pending, replacing: marker.validatedRevision(nil))
            var firstWritten = false
            do {
                try after.0.restore(replacing: before.0)
                firstWritten = true
                try after.1.restore(replacing: before.1)
            } catch {
                let cause = error
                do {
                    if firstWritten { try before.0.restore(replacing: after.0) }
                    try clear(written)
                } catch { throw unresolved(error, cause: cause) }
                throw cause
            }
            do { try clear(written) }
            catch { throw unresolved(error) }
            return after
        }
    }

    private func withSettingsLocks<T>(_ work: () throws -> T) throws -> T {
        try terminal.withLock {
            try transfer.withLock {
                do { try recoverIfNeeded() }
                catch { throw unresolved(error) }
                return try work()
            }
        }
    }

    private func recoverIfNeeded() throws {
        try marker.requireRegularOrAbsent()
        let record = try marker.read()
        guard let pending = record.value else { return }
        let first = try terminal.read().revision, second = try transfer.read().revision
        let original = try terminal.validatedRevision(pending.oldTerminal)
        // 第二份写完即提交。若只落盘了第一份，精确还原原始字节（包括原本不存在）。
        if first.data == pending.newTerminal && second.data == pending.newTransfer {
            try clear(record.revision)
            return
        }
        guard second.data == pending.oldTransfer, first == original || first.data == pending.newTerminal else {
            throw ProfileError("设置文件已在其他位置修改，保留原件。")
        }
        if first != original {
            try record.revision.requireUnchanged()
            try second.requireUnchanged()
            try original.restore(replacing: first)
        }
        try clear(record.revision)
    }

    private func clear(_ written: ConfigurationRevision) throws {
        try marker.requireRegularOrAbsent()
        try marker.validatedRevision(nil).restore(replacing: written)
    }

    private func unresolved(_ error: Error, cause: Error? = nil) -> Unresolved {
        let reason = [cause, error].compactMap { $0?.localizedDescription }.joined(separator: "\n")
        return Unresolved(message: "\(reason)\n请检查设置文件和恢复记录后重启应用：\(marker.url.path)")
    }
}
