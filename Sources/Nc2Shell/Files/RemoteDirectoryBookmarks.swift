import Foundation
import Combine
import Nc2ShellCore

@MainActor
final class RemoteDirectoryBookmarks: ObservableObject {
    @Published private(set) var bookmarks: [RemoteDirectoryBookmark] = []
    @Published private(set) var readError: String?
    @Published private(set) var isSaving = false
    private let file: ConfigurationFile<[RemoteDirectoryBookmark]>
    private var revision: ConfigurationRevision?

    init(_ snapshot: LoadedConfiguration<[RemoteDirectoryBookmark]>) {
        file = snapshot.file
        bookmarks = snapshot.value
        revision = snapshot.revision
        if let error = snapshot.error { readError = "无法读取目录收藏：\(error)" }
    }

    func paths(for profile: ConnectionProfile) -> [String] {
        bookmarks.filter { $0.belongs(to: profile) }.map(\.path)
    }

    func contains(_ path: String, profile: ConnectionProfile) -> Bool {
        bookmarks.contains { $0.path.utf8.elementsEqual(path.utf8) && $0.belongs(to: profile) }
    }

    func toggle(_ path: String, profile: ConnectionProfile) async throws {
        guard !isSaving else { throw ProfileError("正在保存目录收藏，请稍候。") }
        guard let revision else { throw ProfileError(readError ?? "无法读取目录收藏。") }
        isSaving = true
        defer { isSaving = false }
        var updated = bookmarks
        if let index = updated.firstIndex(where: { $0.path.utf8.elementsEqual(path.utf8) && $0.belongs(to: profile) }) {
            updated.remove(at: index)
        } else {
            updated.append(RemoteDirectoryBookmark(path: path, profile: profile))
        }
        self.revision = try await ConfigurationIO.perform { [file, updated] in
            try file.saveLocked(updated, replacing: revision)
        }
        bookmarks = updated
    }
}
