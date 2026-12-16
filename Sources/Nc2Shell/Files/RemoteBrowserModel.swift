import Foundation
import AppKit
import Combine
import UniformTypeIdentifiers
import Nc2ShellCore

@MainActor
final class RemoteBrowserModel: ObservableObject {
    let browser = RemoteBrowserState()
    let navigation = RemoteNavigationState()
    let search = RemoteSearchModel()
    @Published private(set) var selectedNames: Set<String> = []
    private var listingClient: SFTPClient?
    private var listingOperation = UUID()
    @Published private(set) var path = ""
    @Published private(set) var files: [RemoteFile] = []
    private var fileIndexes: [String: Int] = [:]
    @Published private(set) var profile: ConnectionProfile?
    var isConnected: Bool { profile != nil }
    @Published private(set) var isLoading = false
    @Published private(set) var fileOperationID: UUID?
    var isManagingFiles: Bool { fileOperationID != nil }
    @Published private(set) var isPreparingUpload = false
    @Published private(set) var locationValidated = false
    @Published var message: String?
    @Published var error: String?
    @Published private(set) var following = false {
        didSet { if following != oldValue { onFollowingChanged?() } }
    }
    @Published private(set) var followSuspension: String?
    var onFollowingChanged: (() -> Void)?
    @Published private(set) var reportedPath: String?
    private(set) var connectionID = UUID()
    private(set) var lastDisconnectedID: UUID?
    private(set) var locationRevision = UUID()
    private(set) var makeClient: (() throws -> SFTPClient)?
    private var pendingPath: String?
    private var pendingFollowsTerminal = false
    private var loadingPath: String?
    private var validatedRequestedPath: String?
    private var loadingFollowsTerminal = false
    private var dropOperation = UUID()
    private let conflictPresenter: TransferConflictPrompt.Presenter?
    var server: String { profile?.destination ?? "" }

    init(conflictPresenter: TransferConflictPrompt.Presenter?) {
        self.conflictPresenter = conflictPresenter
    }

    func select(_ names: Set<String>) {
        guard locationValidated, selectedNames.count != names.count || !names.allSatisfy(selectedNames.containsPath) else { return }
        selectedNames = names
    }

    func retainSelection(in visible: [RemoteFile]) {
        guard !selectedNames.isEmpty, locationValidated else { return }
        select(Set(visible.map(\.name).filter(selectedNames.containsPath)))
    }

    func connect(profile: ConnectionProfile, initialDirectory: String?, makeClient: @escaping () throws -> SFTPClient) {
        error = nil; message = nil
        self.profile = profile
        self.makeClient = makeClient
        search.connect(connectionID: connectionID, makeClient: makeClient)
        following = true
        reportedPath = initialDirectory
        navigate(initialDirectory ?? ".")
    }

    func disconnect() {
        search.disconnect()
        if isConnected { lastDisconnectedID = connectionID }
        profile = nil; makeClient = nil; fileOperationID = nil
        listingOperation = UUID(); listingClient?.cancel(); listingClient = nil
        connectionID = UUID(); locationRevision = UUID(); dropOperation = UUID()
        isPreparingUpload = false; isLoading = false
        locationValidated = false; following = false; reportedPath = nil; followSuspension = nil
        files = []; fileIndexes = [:]; selectedNames = []; path = ""; message = nil
        pendingPath = nil; pendingFollowsTerminal = false; loadingPath = nil; validatedRequestedPath = nil
        navigation.reset()
    }

    // 独占操作期间只保留最后一次导航意图，普通传输不锁住目录浏览。
    func beginFileOperation(_ id: UUID) { fileOperationID = id }

    func endFileOperation(_ id: UUID) {
        guard fileOperationID == id else { return }
        fileOperationID = nil
        let next = pendingPath ?? path, followed = pendingPath != nil && pendingFollowsTerminal
        pendingPath = nil; pendingFollowsTerminal = false
        let failure = error
        navigate(next, followed: followed)
        error = failure
    }

    func makeConflictPrompt() -> TransferConflictPrompt {
        TransferConflictPrompt(server: server, captureDecisionCheck: { [weak self] in
            guard let self else { return { false } }
            let connection = connectionID, revision = locationRevision, directory = path
            return { [weak self] in
                guard let self else { return false }
                // 传输已有自己的来源和目标，弹窗只校验展示之后是否又切换或刷新了面板。
                return isConnected && connectionID == connection && locationRevision == revision
                    && path.utf8.elementsEqual(directory.utf8)
            }
        }, present: conflictPresenter)
    }

    var canEnqueue: Bool { isConnected && locationValidated && !isLoading && !isManagingFiles && !isPreparingUpload }

    func follow(_ path: String) {
        guard followSuspension == nil else { return }
        reportedPath = path
        if following, isManagingFiles { pendingPath = path; pendingFollowsTerminal = true; return }
        // Shell 可能报告符号链接路径；本次成功列表已确认它与当前规范路径对应。
        if following, loadingPath?.utf8.elementsEqual(path.utf8) != true,
           (!self.path.utf8.elementsEqual(path.utf8) && validatedRequestedPath?.utf8.elementsEqual(path.utf8) != true) || !locationValidated {
            navigate(path, followed: true)
        }
    }

    func suspendFollowing(reason: String) {
        followSuspension = reason
        if pendingFollowsTerminal { pendingPath = nil; pendingFollowsTerminal = false }
        if isLoading, loadingFollowsTerminal { navigate(path.isEmpty ? "." : path) }
    }

    func resumeFollowing(path: String?) {
        followSuspension = nil
        if let path { follow(path) }
    }

    func setFollowing(_ enabled: Bool) {
        guard following != enabled else { return }
        following = enabled
        if !enabled {
            pendingPath = nil; pendingFollowsTerminal = false
            if isLoading, loadingFollowsTerminal { navigate(path.isEmpty ? "." : path) }
        }
        if enabled, followSuspension == nil, let reportedPath { navigate(reportedPath, followed: true) }
    }

    @discardableResult
    func browse(_ path: String) -> Bool {
        guard isConnected else { return false }
        let isAbsolute = path.hasPrefix("/")
        guard isAbsolute || locationValidated else {
            if !isLoading { error = "当前目录尚未确认，无法解析相对路径。请先打开一个绝对路径。" }
            return false
        }
        following = false
        // 保留空格和路径组件，让远端 REALPATH 按实际符号链接解析。
        navigate(isAbsolute ? path : RemoteFile.join(self.path, path))
        return true
    }

    var canSearch: Bool { isConnected && locationValidated && !isLoading && !isManagingFiles }

    func prepareSearch(initialQuery: String = "") -> Bool {
        guard canSearch else { return false }
        search.prepare(directory: path, includeHidden: browser.showHidden, initialQuery: initialQuery)
        return true
    }

    func openSearchResult(_ result: RemoteSearchMatch) -> Bool {
        guard isConnected, !isManagingFiles, search.isConnected, search.connectionID == connectionID,
              search.snapshot.matches.contains(result) else { return false }
        browser.query = ""
        if result.file.name.hasPrefix(".") { browser.showHidden = true }
        browse((result.path as NSString).deletingLastPathComponent)
        return true
    }

    func refresh() { navigate(path.isEmpty ? "." : path) }

    var canGoBack: Bool { isConnected && !isLoading && !isManagingFiles && navigation.canGoBack }
    var canGoForward: Bool { isConnected && !isLoading && !isManagingFiles && navigation.canGoForward }

    func goBack() {
        guard canGoBack, let target = navigation.backTarget else { return }
        following = false
        navigate(target.path, historyTarget: target)
    }

    func goForward() {
        guard canGoForward, let target = navigation.forwardTarget else { return }
        following = false
        navigate(target.path, historyTarget: target)
    }

    private func navigate(_ requested: String, followed: Bool = false, historyTarget: RemoteNavigationState.Target? = nil) {
        guard isConnected, let makeClient else { return }
        if isManagingFiles { pendingPath = requested; pendingFollowsTerminal = followed; return }
        locationRevision = UUID()
        listingClient?.cancel()
        let id = UUID(); listingOperation = id
        loadingPath = requested; loadingFollowsTerminal = followed
        validatedRequestedPath = nil
        isLoading = true; locationValidated = false; error = nil; files = []; fileIndexes = [:]
        Task {
            guard listingOperation == id, isConnected else { return }
            do {
                let client = try makeClient(); listingClient = client
                let result = try await client.list(path: requested)
                guard listingOperation == id else { return }
                let indexes = await Self.indexFiles(result.files)
                guard listingOperation == id else { return }
                validatedRequestedPath = requested
                if !path.utf8.elementsEqual(result.path.utf8) { selectedNames = [] }
                path = result.path; files = result.files; fileIndexes = indexes; locationValidated = true
                if !selectedNames.isEmpty { retainSelection(in: browser.visibleFiles(files)) }
                navigation.commit(result.path, target: historyTarget)
            } catch {
                guard listingOperation == id else { return }
                self.error = "无法打开 \(requested)：\(error.localizedDescription)"
            }
            guard listingOperation == id else { return }
            listingClient?.cancel(); listingClient = nil; isLoading = false; loadingPath = nil
        }
    }

    func uploadDroppedItems(_ providers: [NSItemProvider], upload: @escaping ([URL], String, UUID, UUID) -> Void) -> Bool {
        guard canEnqueue, !providers.isEmpty,
              providers.allSatisfy({ $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
        let directory = path, connection = connectionID, revision = locationRevision, id = UUID()
        dropOperation = id
        isPreparingUpload = true; error = nil; message = "正在读取拖入项目…"
        LocalFileDrop.load(providers) { [weak self] result in
            guard let self, self.dropOperation == id else { return }
            self.isPreparingUpload = false; self.message = nil
            switch result {
            case .success(let urls):
                guard self.locationRevision == revision else {
                    self.error = "目录列表已变化，请重新拖入项目。"; return
                }
                guard self.validateSelection(directory, connection), self.canEnqueue else { return }
                upload(urls, directory, connection, revision)
            case .failure(let error):
                self.error = "无法读取拖入项目：\(error.localizedDescription)"
            }
        }
        return true
    }

    private nonisolated static func indexFiles(_ files: [RemoteFile]) async -> [String: Int] {
        var indexes: [String: Int] = [:]
        indexes.reserveCapacity(files.count)
        for (index, file) in files.enumerated() { indexes[file.name] = index }
        return indexes
    }

    func containsTransferableFiles(_ selected: [RemoteFile]) -> Bool {
        let files = files
        return !selected.isEmpty && selected.allSatisfy { file in
            // 名称索引只用于定位，仍以原始字节和本次列出的全部属性确认选择。
            guard let index = fileIndexes[file.name], file.kind == .file || file.kind == .directory else { return false }
            return files[index] == file
        }
    }

    func canDownload(_ selected: [RemoteFile]) -> Bool {
        canEnqueue && containsTransferableFiles(selected)
    }

    func validateSelection(_ expectedPath: String, _ connectionID: UUID, revision: UUID? = nil) -> Bool {
        guard isConnected, self.connectionID == connectionID, path.utf8.elementsEqual(expectedPath.utf8), locationValidated else {
            error = "目录或连接已变化，请重新选择要操作的项目。"
            return false
        }
        if let revision, locationRevision != revision {
            error = "目录列表已变化，请重新选择并确认操作。"
            return false
        }
        return true
    }
}
