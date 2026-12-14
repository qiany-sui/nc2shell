import Foundation
import Nc2ShellCore

@MainActor
struct ConnectionService {
    let store: ConnectionStore
    private let credentials: CredentialManager
    private var revision: ConfigurationRevision?
    private(set) var profiles: [ConnectionProfile] = []
    private(set) var storageError: String?

    init(store: ConnectionStore, credentials: CredentialManager) {
        self.store = store
        self.credentials = credentials
        do {
            (profiles, revision) = try store.configuration.read()
            for profile in profiles { _ = credentials.authentication(for: profile) }
        } catch { storageError = "读取连接配置失败：\(error.localizedDescription)" }
    }

    mutating func save(_ value: ConnectionProfile, password: String?, clearTemporary: Bool) throws -> ConnectionProfile {
        let profile = try value.validated()
        let previous = profiles.first { $0.id == profile.id }
        try commit(previous: previous, profile: profile, password: password, clearTemporary: clearTemporary)
        return profile
    }

    mutating func delete(_ profile: ConnectionProfile) throws {
        guard let saved = profiles.first(where: { $0.id == profile.id }), saved == profile, saved.account == profile.account else {
            throw ProfileError("连接已更改，请重新确认。")
        }
        try commit(previous: saved, profile: nil, password: nil, clearTemporary: true)
    }

    private mutating func commit(previous: ConnectionProfile?, profile: ConnectionProfile?, password: String?, clearTemporary: Bool) throws {
        guard let revision else { throw ProfileError(storageError ?? "无法读取连接配置。") }
        try revision.requireUnchanged()
        var updated = profiles
        if let previous, let index = updated.firstIndex(where: { $0.id == previous.id }) {
            if let profile { updated[index] = profile } else { updated.remove(at: index) }
        } else if let profile { updated.append(profile) }
        let file = store.configuration
        self.revision = try credentials.commit(previous: previous, profile: profile, password: password,
                                               clearTemporary: clearTemporary) {
            try file.save(updated, replacing: revision)
        }
        profiles = updated
    }
}
