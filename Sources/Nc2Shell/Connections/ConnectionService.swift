import Foundation
import Combine
import Nc2ShellCore

@MainActor
final class ConnectionService: ObservableObject {
    var store: ConnectionStore { snapshot.store }
    private let credentials: CredentialManager
    @Published private var snapshot: ConnectionSnapshot
    var profiles: [ConnectionProfile] { snapshot.profiles }
    var storageError: String? { snapshot.error }
    var pending: [ConnectionAccount] { snapshot.pending }

    init(snapshot: ConnectionSnapshot, credentials: CredentialManager) {
        self.credentials = credentials
        self.snapshot = snapshot
        credentials.load(snapshot, store: store)
    }

    func reload() async {
        let store = snapshot.store
        snapshot = await ConfigurationIO.read { ConnectionSnapshot.read(store) }
        credentials.load(snapshot, store: store)
    }

    func save(_ value: ConnectionProfile, password: String?, clearTemporary: Bool) async throws -> ConnectionProfile {
        let profile = try value.validated()
        let previous = profiles.first { $0.id == profile.id }
        try await commit(previous: previous, profile: profile, password: password, clearTemporary: clearTemporary)
        return profile
    }

    func delete(_ profile: ConnectionProfile) async throws {
        guard let saved = profiles.first(where: { $0.id == profile.id }), saved == profile, saved.account == profile.account else {
            throw ProfileError("连接已更改，请重新确认。")
        }
        try await commit(previous: saved, profile: nil, password: nil, clearTemporary: true)
    }

    func clearInterrupted(_ account: ConnectionAccount) async throws {
        try await commit(previous: nil, profile: nil, password: nil, clearTemporary: true, clearing: account)
    }

    private func commit(previous: ConnectionProfile?, profile: ConnectionProfile?, password: String?,
                        clearTemporary: Bool, clearing account: ConnectionAccount? = nil) async throws {
        let replacement = password.flatMap { $0.isEmpty ? nil : $0 }
        let storage = ConnectionStorage(store: store, keychain: credentials.keychain)
        do {
            let original = snapshot
            snapshot = try await ConfigurationIO.perform {
                try storage.commit(original, previous: previous, profile: profile, password: replacement, clearing: account)
            }
        } catch let error as ConnectionStorage.ReviewRequired {
            snapshot.error = error.localizedDescription
            credentials.suspend(error.accounts)
            throw error
        }
        if account != nil { credentials.load(snapshot, store: store) }
        else {
            credentials.publish(previous: previous, profile: profile, password: replacement, clearTemporary: clearTemporary,
                                pending: snapshot.pending)
        }
    }
}
