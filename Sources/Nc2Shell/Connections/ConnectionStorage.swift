import Foundation
import Nc2ShellCore

// 连接文件可能在仅换密码时逐字节不变。状态文件只记修订和待核对的账户，绝不持久化密码或摘要。
struct ConnectionState: Codable {
    let revision: UUID
    let pending: [ConnectionAccount]

    init(pending: [ConnectionAccount]) {
        revision = UUID()
        self.pending = pending
    }
}

extension ConnectionAccount {
    var credentialProfile: ConnectionProfile {
        ConnectionProfile(id: profileID, name: "待核对账户", host: host, port: port, username: username, rememberPassword: true)
    }
}

extension ConnectionStore {
    var stateFile: ConfigurationFile<ConnectionState> {
        let url = fileURL.deletingPathExtension().appendingPathExtension("state.json")
        return ConfigurationFile(url: url, initial: ConnectionState(pending: [])) { state in
            guard Set(state.pending).count == state.pending.count else { throw ProfileError("待核对账户重复。") }
            for account in state.pending {
                guard try account.credentialProfile.validated().account == account else { throw ProfileError("待核对账户无效。") }
            }
            return state
        }
    }

    func withLock<T>(shared: Bool = false, _ work: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = try StorageFileLock(fileURL.deletingPathExtension().appendingPathExtension("lock"),
                                       protecting: "连接配置", shared: shared)
        return try withExtendedLifetime(lock) {
            let state = fileURL.deletingPathExtension().appendingPathExtension("state.json")
            var info = stat()
            if lstat(state.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                    throw ProfileError("连接状态不是独立的普通文件：\(state.path)")
                }
            } else if errno != ENOENT { throw ProfileError("无法读取连接状态：\(state.path)") }
            return try work()
        }
    }

    func withVerifiedAccount<T>(_ account: ConnectionAccount, _ read: () throws -> T) throws -> T {
        try withLock(shared: true) {
            guard try !stateFile.read().value.pending.contains(account) else {
                throw ProfileError("上次保存密码未完成，请手动认证，重新输入并保存密码或确认清除。")
            }
            return try read()
        }
    }
}

struct ConnectionSnapshot {
    let store: ConnectionStore
    var profiles: [ConnectionProfile] = []
    var pending: [ConnectionAccount] = []
    var error: String?
    fileprivate var revision: ConfigurationRevision?
    fileprivate var stateRevision: ConfigurationRevision?

    static func read(_ store: ConnectionStore) -> Self {
        var snapshot = Self(store: store)
        do {
            try store.withLock(shared: true) {
                (snapshot.profiles, snapshot.revision) = try store.configuration.read()
                let state = try store.stateFile.read()
                snapshot.pending = state.value.pending
                snapshot.stateRevision = state.revision
            }
        } catch {
            // 辅助文件异常时仍允许使用可读的连接手动登录，但不能推断哪些账户可自动认证。
            snapshot.profiles = (try? store.load()) ?? []
            snapshot.error = "读取连接配置或状态失败，已停用自动填入和保存：\(error.localizedDescription)"
        }
        return snapshot
    }
}

struct ConnectionStorage {
    let store: ConnectionStore
    let keychain: ConnectionCredentials

    struct ReviewRequired: LocalizedError {
        let accounts: [ConnectionAccount]
        var reason = "保存失败，且配置或钥匙串恢复失败。请取消编辑并重新载入，检查待核对账户。"
        var errorDescription: String? { reason }
    }

    private struct Write {
        let profile: ConnectionProfile
        let password: String?
    }

    func commit(_ snapshot: ConnectionSnapshot, previous: ConnectionProfile?, profile: ConnectionProfile?,
                password: String?, clearing account: ConnectionAccount? = nil) throws -> ConnectionSnapshot {
        guard let revision = snapshot.revision, let stateRevision = snapshot.stateRevision, snapshot.error == nil else {
            throw ProfileError(snapshot.error ?? "无法读取连接配置。")
        }
        return try store.withLock {
            let current = try store.stateFile.read()
            guard current.revision == stateRevision else {
                throw ReviewRequired(accounts: current.value.pending, reason: "连接状态已在其他位置修改，请取消编辑并重新载入后再保存。")
            }
            try revision.requireUnchanged()
            var updated = snapshot
            var writes: [Write] = []
            if let account {
                guard snapshot.pending.contains(account) else { throw ProfileError("待核对账户已变化，请重新载入。") }
                writes.append(Write(profile: account.credentialProfile, password: nil))
                if let i = updated.profiles.firstIndex(where: { $0.account == account }) {
                    updated.profiles[i].rememberPassword = false
                }
            } else {
                let sameAccount = previous?.account == profile?.account
                if let profile, snapshot.pending.contains(profile.account), !profile.rememberPassword,
                   !sameAccount || previous?.rememberPassword != true {
                    throw ProfileError("此账户的密码尚未核对。请重新输入并记住密码，或在侧栏确认清除。")
                }
                if let profile, let password {
                    try KeychainCredentials.validate(password)
                    guard !profile.username.isEmpty else { throw ProfileError("填写密码时请明确填写用户名，避免使用错误账户。") }
                    if profile.rememberPassword { writes.append(Write(profile: profile, password: password)) }
                } else if let profile, profile.rememberPassword {
                    guard sameAccount, previous?.rememberPassword == true, !snapshot.pending.contains(profile.account),
                          try keychain.password(for: profile) != nil else {
                        throw ProfileError("请为此主机和用户名输入要记住的密码。")
                    }
                }
                if let previous, previous.rememberPassword, !sameAccount || profile?.rememberPassword != true {
                    writes.append(Write(profile: previous, password: nil))
                }
                if let previous, let index = updated.profiles.firstIndex(where: { $0.id == previous.id }) {
                    if let profile { updated.profiles[index] = profile } else { updated.profiles.remove(at: index) }
                } else if let profile { updated.profiles.append(profile) }
            }

            var intent = snapshot.pending
            for write in writes where !intent.contains(write.profile.account) { intent.append(write.profile.account) }
            var undo: [(write: Write, original: String?)] = []
            let state = store.stateFile
            let marker = try writes.isEmpty ? stateRevision : state.save(.init(pending: intent), replacing: stateRevision)
            var saved: ConfigurationRevision?
            do {
                for write in writes {
                    let old = try keychain.password(for: write.profile)
                    try keychain.setPassword(write.password, for: write.profile)
                    undo.append((write, old))
                    updated.pending.removeAll { $0 == write.profile.account }
                }
                try marker.requireUnchanged()
                if account == nil || updated.profiles != snapshot.profiles {
                    saved = try store.configuration.save(updated.profiles, replacing: revision)
                    updated.revision = saved
                } else { try revision.requireUnchanged() }
                updated.stateRevision = try state.save(.init(pending: updated.pending), replacing: marker)
                return updated
            } catch {
                // 配置已落盘而最终修订未写成时，先验证并还原本次配置。无法确认归属时保留意图供人工核对。
                if let saved {
                    do { try revision.restore(replacing: saved) }
                    catch { throw ReviewRequired(accounts: intent) }
                }
                var failed = false
                for (write, original) in undo.reversed() {
                    do {
                        let live = try keychain.password(for: write.profile)
                        guard live.map({ Data($0.utf8) }) == write.password.map({ Data($0.utf8) }) else {
                            failed = true
                            continue
                        }
                        try keychain.setPassword(original, for: write.profile)
                    } catch { failed = true }
                }
                guard !failed else { throw ReviewRequired(accounts: intent) }
                if !writes.isEmpty {
                    do { try stateRevision.restore(replacing: marker) }
                    catch { throw ReviewRequired(accounts: intent) }
                }
                throw error
            }
        }
    }
}
