import Foundation

public struct RemoteDirectoryBookmark: Codable, Equatable, Hashable {
    public let profileID: UUID
    public let host: String
    public let port: Int
    public let username: String
    public let path: String

    public init(path: String, profile: ConnectionProfile) {
        profileID = profile.id
        host = profile.host
        port = profile.port
        username = profile.username
        self.path = path
    }

    // 保留原有只读字段与扁平 JSON，身份比较仍由账户值统一处理。
    private var account: ConnectionAccount {
        ConnectionAccount(profileID: profileID, host: host, port: port, username: username)
    }

    public func belongs(to profile: ConnectionProfile) -> Bool { account.matches(profile) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.account == rhs.account && lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }

    fileprivate func validate() throws {
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw ProfileError("收藏目录必须是绝对路径，且不能包含 NUL 字符。")
        }
        let profile = try ConnectionProfile(id: profileID, name: "目录收藏", host: host, port: port, username: username).validated()
        guard belongs(to: profile) else {
            throw ProfileError("目录收藏的连接信息无效，请先检查收藏文件。")
        }
    }
}

public struct RemoteBookmarkStore {
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    public static var standard: RemoteBookmarkStore {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return RemoteBookmarkStore(fileURL: root.appendingPathComponent("Nc2Shell/remote-directory-bookmarks.json"))
    }

    package var configuration: ConfigurationFile<[RemoteDirectoryBookmark]> {
        ConfigurationFile(url: fileURL, initial: []) { bookmarks in
            guard Set(bookmarks).count == bookmarks.count else {
                throw ProfileError("目录收藏中存在重复项目，请先检查收藏文件。")
            }
            try bookmarks.forEach { try $0.validate() }
            return bookmarks
        }
    }

    public func load() throws -> [RemoteDirectoryBookmark] { try configuration.read().value }
    public func save(_ bookmarks: [RemoteDirectoryBookmark]) throws { try configuration.saveLocked(bookmarks) }
}
