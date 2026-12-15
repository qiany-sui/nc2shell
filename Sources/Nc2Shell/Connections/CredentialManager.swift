import Foundation
import Nc2ShellCore

// 每次启动只捕获一个来源，钥匙串内容留到 OpenSSH 发出实际提示时读取。
enum PasswordSource {
    case manual
    case temporary(String, store: ConnectionStore? = nil)
    case keychain(ConnectionCredentials, store: ConnectionStore? = nil)

    var isAutomatic: Bool {
        if case .manual = self { return false }
        return true
    }

    func password(for profile: ConnectionProfile) throws -> String? {
        switch self {
        case .manual: return nil
        case .temporary(let value, let store):
            guard let store else { return value }
            return try store.withVerifiedAccount(profile.account) { value }
        case .keychain(let keychain, let store):
            guard let store else { return try keychain.password(for: profile) }
            return try store.withVerifiedAccount(profile.account) { try keychain.password(for: profile) }
        }
    }
}

@MainActor
final class AccountAuthentication {
    let account: ConnectionAccount
    fileprivate(set) var source: PasswordSource = .manual

    fileprivate init(account: ConnectionAccount) { self.account = account }
}

@MainActor
final class CredentialManager {
    let keychain: ConnectionCredentials
    private var store: ConnectionStore?
    private var accounts: [ConnectionAccount: AccountAuthentication] = [:]
    private var pending: Set<ConnectionAccount> = []
    private var disabled = false

    init(keychain: ConnectionCredentials) { self.keychain = keychain }

    func load(_ snapshot: ConnectionSnapshot, store: ConnectionStore) {
        self.store = store
        pending = Set(snapshot.pending)
        disabled = snapshot.error != nil
        let remembered = Set(snapshot.profiles.filter(\.rememberPassword).map(\.account))
        for (account, value) in accounts {
            if disabled || pending.contains(account) { value.source = .manual }
            else if remembered.contains(account) { value.source = .keychain(keychain, store: store) }
            else if case .keychain = value.source { value.source = .manual }
        }
        for profile in snapshot.profiles { _ = authentication(for: profile) }
    }

    func suspend(_ affected: [ConnectionAccount]) {
        pending.formUnion(affected)
        for account in affected { accounts[account]?.source = .manual }
    }

    func authentication(for profile: ConnectionProfile) -> AccountAuthentication {
        if let existing = accounts[profile.account] { return existing }
        let value = AccountAuthentication(account: profile.account)
        if !disabled, !pending.contains(profile.account), profile.rememberPassword {
            value.source = .keychain(keychain, store: store)
        }
        accounts[profile.account] = value
        return value
    }

    func hasTemporaryPassword(for profile: ConnectionProfile) -> Bool {
        if case .temporary = accounts[profile.account]?.source { return true }
        return false
    }

    func publish(previous: ConnectionProfile?, profile: ConnectionProfile?, password: String?, clearTemporary: Bool,
                 pending: [ConnectionAccount]) {
        self.pending = Set(pending)
        let sameAccount = previous?.account == profile?.account
        if let previous, !sameAccount {
            let old = accounts.removeValue(forKey: previous.account)
            // 改到其他账户时，原窗格仍保留自己的临时认证。删除连接或移除钥匙串后不再自动取密。
            if profile == nil || previous.rememberPassword { old?.source = .manual }
        }
        if let profile {
            let current = authentication(for: profile)
            if self.pending.contains(profile.account) { current.source = .manual }
            else if profile.rememberPassword { current.source = .keychain(keychain, store: store) }
            else if !clearTemporary, let password { current.source = .temporary(password, store: store) }
            else if clearTemporary || !sameAccount || previous?.rememberPassword == true { current.source = .manual }
        }
    }
}
