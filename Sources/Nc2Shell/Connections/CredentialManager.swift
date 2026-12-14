import Foundation
import Nc2ShellCore

// 每次启动只捕获一个来源，钥匙串内容留到 OpenSSH 发出实际提示时读取。
enum PasswordSource {
    case manual
    case temporary(String)
    case keychain(ConnectionCredentials)

    var isAutomatic: Bool {
        if case .manual = self { return false }
        return true
    }

    func password(for profile: ConnectionProfile) throws -> String? {
        switch self {
        case .manual: return nil
        case .temporary(let value): return value
        case .keychain(let keychain): return try keychain.password(for: profile)
        }
    }
}

@MainActor
final class AccountAuthentication {
    let account: ConnectionAccount
    fileprivate(set) var source: PasswordSource

    fileprivate init(profile: ConnectionProfile, keychain: ConnectionCredentials) {
        account = profile.account
        source = profile.rememberPassword ? .keychain(keychain) : .manual
    }
}

@MainActor
final class CredentialManager {
    private let keychain: ConnectionCredentials
    private var accounts: [ConnectionAccount: AccountAuthentication] = [:]

    init(keychain: ConnectionCredentials) { self.keychain = keychain }

    func authentication(for profile: ConnectionProfile) -> AccountAuthentication {
        if let existing = accounts[profile.account] { return existing }
        let value = AccountAuthentication(profile: profile, keychain: keychain)
        accounts[profile.account] = value
        return value
    }

    func hasTemporaryPassword(for profile: ConnectionProfile) -> Bool {
        if case .temporary = accounts[profile.account]?.source { return true }
        return false
    }

    func commit(previous: ConnectionProfile?, profile: ConnectionProfile?, password: String?, clearTemporary: Bool,
                save: () throws -> ConfigurationRevision) throws -> ConfigurationRevision {
        let replacement = password.flatMap { $0.isEmpty ? nil : $0 }
        let sameAccount = previous?.account == profile?.account
        if let profile, let replacement {
            try KeychainCredentials.validate(replacement)
            guard !profile.username.isEmpty else { throw ProfileError("填写密码时请明确填写用户名，避免使用错误账户。") }
        } else if let profile, profile.rememberPassword {
            guard sameAccount, previous?.rememberPassword == true, try keychain.password(for: profile) != nil else {
                throw ProfileError("请为此主机和用户名输入要记住的密码。")
            }
        }

        var undo: [(ConnectionProfile, String?)] = []
        func update(_ value: String?, for account: ConnectionProfile) throws {
            let old = try keychain.password(for: account)
            try keychain.setPassword(value, for: account)
            undo.append((account, old))
        }
        let revision: ConfigurationRevision
        do {
            if let profile, profile.rememberPassword, let replacement { try update(replacement, for: profile) }
            if let previous, previous.rememberPassword, !sameAccount || profile?.rememberPassword != true {
                try update(nil, for: previous)
            }
            revision = try save()
        } catch {
            // 失败的写入不能加入补偿清单；回滚其中一步失败也要继续恢复其他账户。
            var failed = false
            for (account, value) in undo.reversed() {
                do { try keychain.setPassword(value, for: account) } catch { failed = true }
            }
            if failed { throw ProfileError("保存失败，且钥匙串恢复失败，请重新检查连接密码。") }
            throw error
        }

        if let previous, !sameAccount {
            let old = accounts.removeValue(forKey: previous.account)
            // 改到其他账户时，原窗格仍保留自己的临时认证。删除连接或移除钥匙串后不再自动取密。
            if profile == nil || previous.rememberPassword { old?.source = .manual }
        }
        if let profile {
            let current = authentication(for: profile)
            if profile.rememberPassword { current.source = .keychain(keychain) }
            else if !clearTemporary, let replacement { current.source = .temporary(replacement) }
            else if clearTemporary || !sameAccount || previous?.rememberPassword == true { current.source = .manual }
        }
        return revision
    }
}
