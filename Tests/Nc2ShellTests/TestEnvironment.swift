import XCTest
import Nc2ShellCore
@testable import Nc2Shell

struct NoKeychainCredentials: ConnectionCredentials {
    func password(for profile: ConnectionProfile) throws -> String? { throw ProfileError("临时密码不应读取钥匙串") }
    func setPassword(_ password: String?, for profile: ConnectionProfile) throws { throw ProfileError("临时密码不应写入钥匙串") }
}

// 夹具直接构造已读取的临时快照，与应用后台加载后交给控制器的输入一致。
extension TransferSettingsController {
    convenience init(store: TransferPreferencesStore) { self.init(LoadedConfiguration(store.configuration)) }
}

extension RemoteDirectoryBookmarks {
    convenience init(store: RemoteBookmarkStore) { self.init(LoadedConfiguration(store.configuration)) }
}

extension XCTestCase {
    @MainActor
    func assertConfigurationRejected(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line,
                                     check: (Error) -> Void = { _ in }) async {
        do {
            try await operation()
            XCTFail("不应接受此配置变更", file: file, line: line)
        } catch { check(error) }
    }

    @MainActor
    func makeTestEnvironment(credentials: ConnectionCredentials = NoKeychainCredentials(),
                             recovery: TransferRecoveryManager? = nil,
                             transferSettings: TransferSettingsController? = nil,
                             serial: Bool = false) -> SessionEnvironment {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nc2shell-tests-\(UUID())")
        let isolatedRecovery = recovery ?? TransferRecoveryManager(store: .init(directoryURL: root.appendingPathComponent("recovery")))
        addTeardownBlock {
            await isolatedRecovery.waitForUpdates()
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        let settings = transferSettings ?? TransferSettingsController(store: .init(fileURL: root.appendingPathComponent("transfer-settings.json")))
        if serial { settings.applyPreferences(.init(maxConcurrentTransfers: 1)) }
        return SessionEnvironment(
            credentials: CredentialManager(keychain: credentials),
            directoryBookmarks: RemoteDirectoryBookmarks(store: .init(fileURL: root.appendingPathComponent("bookmarks.json"))),
            recovery: isolatedRecovery,
            transferSettings: settings
        )
    }

    @MainActor
    func makeTestApp(store: ConnectionStore, settingsStore: TerminalSettingsStore,
                     credentials: ConnectionCredentials = NoKeychainCredentials(), recovery: TransferRecoveryManager? = nil,
                     transferSettings: TransferSettingsController? = nil, workspaceDefaults: UserDefaults? = nil,
                     sessionFactory: @escaping AppModel.SessionFactory = { profile, environment in
                         TerminalSession(profile: profile, environment: environment) { _, _ in
                             throw ProfileError("隔离测试不启动网络")
                         }
                     }) -> AppModel {
        let environment = makeTestEnvironment(credentials: credentials, recovery: recovery, transferSettings: transferSettings)
        return AppModel(connectionSnapshot: .read(store), settings: LoadedConfiguration(settingsStore.configuration),
                        environment: environment,
                        workspaceDefaults: workspaceDefaults, sessionFactory: sessionFactory)
    }
}

extension TerminalSession {
    var temporaryPassword: String? {
        if case .temporary(let value, _) = runtime.authentication.source { return value }
        return nil
    }
}
