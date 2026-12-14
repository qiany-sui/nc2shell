import Foundation

public struct ConnectionStore {
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    public static var standard: ConnectionStore {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ConnectionStore(fileURL: root.appendingPathComponent("Nc2Shell/connections.json"))
    }

    package var configuration: ConfigurationFile<[ConnectionProfile]> {
        ConfigurationFile(url: fileURL, initial: []) { profiles in
            guard Set(profiles.map(\.id)).count == profiles.count else {
                throw ProfileError("连接配置中存在重复标识，请先检查配置文件。")
            }
            return try profiles.map { try $0.validated() }
        }
    }

    public func load() throws -> [ConnectionProfile] { try configuration.read().value }
    public func save(_ profiles: [ConnectionProfile]) throws { try configuration.save(profiles) }
}
