import Foundation
import AppKit
import Combine
import Nc2ShellCore

@MainActor
final class RemoteFilesModel: ObservableObject {
    let directory: RemoteBrowserModel
    let scheduler: TransferScheduler
    let operations: RemoteFileOperations
    let cleanup = TransferCleanupController()
    private var observation: AnyCancellable?

    init(environment: SessionEnvironment, conflictPresenter: TransferConflictPrompt.Presenter? = nil) {
        directory = RemoteBrowserModel(conflictPresenter: conflictPresenter)
        scheduler = TransferScheduler(directory: directory, environment: environment)
        operations = RemoteFileOperations(directory: directory, scheduler: scheduler)
        observation = directory.objectWillChange.merge(with: scheduler.objectWillChange)
            .sink { [weak self] in self?.objectWillChange.send() }
    }

    func connect(profile: ConnectionProfile, controlPath: String, initialDirectory: String? = nil) {
        disconnect()
        let limiter = scheduler.settings.limiter
        let makeClient = { try SFTPClient(profile: profile, controlPath: controlPath, bandwidthLimiter: limiter) }
        directory.connect(profile: profile, initialDirectory: initialDirectory, makeClient: makeClient)
        cleanup.connect(profile: profile, makeClient: makeClient)
    }

    func disconnect() {
        cleanup.disconnect()
        operations.disconnect()
        directory.disconnect()
        scheduler.disconnect()
    }

    var browser: RemoteBrowserState { directory.browser }
    var navigation: RemoteNavigationState { directory.navigation }
    var search: RemoteSearchModel { directory.search }
    var connectionID: UUID { directory.connectionID }
    var locationRevision: UUID { directory.locationRevision }
    var path: String { directory.path }
    var files: [RemoteFile] { directory.files }
    var isConnected: Bool { directory.isConnected }
    var isLoading: Bool { directory.isLoading }
    var isManagingFiles: Bool { directory.isManagingFiles }
    var isPreparingUpload: Bool { directory.isPreparingUpload }
    var locationValidated: Bool { directory.locationValidated }
    var message: String? { directory.message }
    var error: String? { directory.error }
    var server: String { directory.server }
    var following: Bool { directory.following }
    var followSuspension: String? { directory.followSuspension }
    var reportedPath: String? { directory.reportedPath }
    var onFollowingChanged: (() -> Void)? {
        get { directory.onFollowingChanged }
        set { directory.onFollowingChanged = newValue }
    }
    var canSearch: Bool { directory.canSearch }
    var canGoBack: Bool { directory.canGoBack }
    var canGoForward: Bool { directory.canGoForward }
    var canEnqueue: Bool { directory.canEnqueue }
    var canTransfer: Bool { canEnqueue && scheduler.isIdle }
    var canManageFiles: Bool { operations.canManageFiles }
    var isTransferring: Bool { isManagingFiles || scheduler.isRunning }
    var transferItems: [TransferQueueItem] { scheduler.transferItems }
    var soleActiveTransferID: UUID? { scheduler.soleActiveID }
    var transferredBytes: UInt64 { isManagingFiles ? operations.transferredBytes : scheduler.transferredBytes }

    func follow(_ path: String) { directory.follow(path) }
    func suspendFollowing(reason: String) { directory.suspendFollowing(reason: reason) }
    func resumeFollowing(path: String?) { directory.resumeFollowing(path: path) }
    func setFollowing(_ enabled: Bool) { directory.setFollowing(enabled) }
    @discardableResult func browse(_ path: String) -> Bool { directory.browse(path) }
    func refresh() { directory.refresh() }
    func goBack() { directory.goBack() }
    func goForward() { directory.goForward() }
    func prepareSearch(initialQuery: String = "") -> Bool { directory.prepareSearch(initialQuery: initialQuery) }
    func openSearchResult(_ result: RemoteSearchMatch) -> Bool { directory.openSearchResult(result) }
    func canDownload(_ files: [RemoteFile]) -> Bool { directory.canDownload(files) }
    func canManage(_ files: [RemoteFile]) -> Bool { operations.canManage(files) }

    func upload(_ urls: [URL], expectedPath: String, connectionID: UUID, revision: UUID) {
        guard directory.validateSelection(expectedPath, connectionID, revision: revision), canEnqueue, !urls.isEmpty else { return }
        scheduler.submit(name: urls.count == 1 ? urls[0].lastPathComponent : "上传 \(urls.count) 项", direction: .upload,
                         roots: urls.map { .init(localPath: $0.path, remotePath: RemoteFile.join(expectedPath, $0.lastPathComponent)) })
    }

    func uploadDroppedItems(_ providers: [NSItemProvider]) -> Bool {
        directory.uploadDroppedItems(providers) { [weak self] urls, path, connectionID, revision in
            self?.upload(urls, expectedPath: path, connectionID: connectionID, revision: revision)
        }
    }

    func promiseProvider(for file: RemoteFile) -> NSFilePromiseProvider? {
        guard canDownload([file]) else { return nil }
        return RemoteDownloadPromise(file: file, directory: path, connectionID: connectionID, model: self)
    }

    func download(_ selected: [RemoteFile], into target: URL, expectedPath: String, connectionID: UUID, revision: UUID) {
        guard directory.validateSelection(expectedPath, connectionID, revision: revision) else { return }
        guard canEnqueue else { directory.error = "当前正在读取目录或准备其他操作，请完成后重试。"; return }
        guard canDownload(selected) else { directory.error = "请选择当前目录中的普通文件或文件夹，不支持符号链接或特殊文件。"; return }
        scheduler.submit(name: "下载 \(selected.count) 项", direction: .download,
                         roots: selected.map { .init(localPath: target.appendingPathComponent($0.name, isDirectory: false).path, remotePath: RemoteFile.join(expectedPath, $0.name)) })
    }

    func download(_ file: RemoteFile, to url: URL, expectedPath: String, connectionID: UUID, revision: UUID,
                  completion: @escaping (Error?) -> Void = { _ in }) {
        guard directory.validateSelection(expectedPath, connectionID, revision: revision) else {
            completion(SFTPError.message(error ?? "目录或连接已变化。")); return
        }
        guard canDownload([file]) else {
            let reason = "当前正在读取目录或准备其他操作，或所选文件已变化。"
            directory.error = reason; completion(SFTPError.message(reason)); return
        }
        scheduler.submit(name: file.name, direction: .download, roots: [.init(localPath: url.path, remotePath: RemoteFile.join(expectedPath, file.name))],
                         completion: completion)
    }

    func canRecover(_ item: TransferQueueItem) -> Bool { scheduler.canRecover(item) }
    func recoverTransfer(_ id: UUID, confirmedDestination: URL? = nil) { scheduler.recover(id, confirmedDestination: confirmedDestination) }
    func pauseTransfer(_ id: UUID) { scheduler.pause(id) }
    func resumeTransfer(_ id: UUID) { scheduler.resume(id) }
    func cancelQueuedTransfer(_ id: UUID) { scheduler.cancel(id) }
    func clearCompletedTransfers() { scheduler.clearCompleted() }
    func clearFinishedTransfers() { scheduler.clearFinished() }
    func cancelTransfer() { scheduler.cancelRunning(); operations.cancel() }

    func prepareCleanup(_ id: UUID, manager: TransferRecoveryManager) {
        guard canTransfer else { directory.error = "请等待当前传输或文件操作结束后再检查清理。"; return }
        directory.error = nil
        cleanup.prepare(id, manager: manager)
    }

    func createDirectory(_ name: String, expectedPath: String, connectionID: UUID, revision: UUID) {
        operations.createDirectory(name, expectedPath: expectedPath, connectionID: connectionID, revision: revision)
    }

    func rename(_ file: RemoteFile, to name: String, expectedPath: String, connectionID: UUID, revision: UUID) {
        operations.rename(file, to: name, expectedPath: expectedPath, connectionID: connectionID, revision: revision)
    }

    func setPermissions(_ file: RemoteFile, to text: String, expectedPath: String, connectionID: UUID, revision: UUID) {
        operations.setPermissions(file, to: text, expectedPath: expectedPath, connectionID: connectionID, revision: revision)
    }

    func delete(_ selected: [RemoteFile], expectedPath: String, connectionID: UUID, revision: UUID) {
        operations.delete(selected, expectedPath: expectedPath, connectionID: connectionID, revision: revision)
    }

    func relocate(_ selected: [RemoteFile], toDirectory: String, copy: Bool, expectedPath: String, connectionID: UUID, revision: UUID) {
        operations.relocate(selected, toDirectory: toDirectory, copy: copy, expectedPath: expectedPath, connectionID: connectionID, revision: revision)
    }
}
