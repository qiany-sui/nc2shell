import Combine
import Foundation
import Nc2ShellCore

@MainActor
final class DirectoryFollower: ObservableObject {
    private let profile: ConnectionProfile
    private let files: RemoteFilesModel
    private var controlPath: String?
    private(set) var directoryToken = "nc2-\(UUID().uuidString.lowercased()).invalid"
    @Published private(set) var remoteDirectory: RemoteDirectory?
    private(set) var shellContext: ShellContext?
    private var directoryMonitor: DirectoryFollowMonitor?
    private var directoryMonitorGeneration = UUID()
    private var observingOriginalShell = false
    private var originalDirectory: RemoteDirectory?

    init(profile: ConnectionProfile, files: RemoteFilesModel) {
        self.profile = profile
        self.files = files
        files.onFollowingChanged = { [weak self] in self?.updateDirectoryMonitor() }
    }

    func prepare() {
        stopDirectoryMonitor()
        controlPath = nil
        directoryToken = "nc2-\(UUID().uuidString.lowercased()).invalid"
        remoteDirectory = nil
        shellContext = nil
        originalDirectory = nil
    }

    func connect(controlPath: String) {
        self.controlPath = controlPath
        // 首个提示符可能早于认证轮询，保留 PTY 已收到的有效目录报告。
        files.connect(profile: profile, controlPath: controlPath, initialDirectory: files.reportedPath)
    }

    func disconnect() {
        controlPath = nil
        stopDirectoryMonitor()
        remoteDirectory = nil
        files.disconnect()
    }

    func receive(_ directory: String?) {
        if let directory, let context = ShellContext.parse(report: directory, token: directoryToken) {
            if shellContext == nil {
                shellContext = context
                updateDirectoryMonitor()
            }
            return
        }
        remoteDirectory = directory.flatMap(RemoteDirectory.parse)
        if let report = remoteDirectory, report.host == directoryToken {
            originalDirectory = report
            if observingOriginalShell || controlPath == nil || !files.following || shellContext == nil { files.follow(report.path) }
        }
    }

    private func stopDirectoryMonitor() {
        directoryMonitorGeneration = UUID()
        directoryMonitor?.cancel(); directoryMonitor = nil
        observingOriginalShell = false
    }

    private func updateDirectoryMonitor() {
        guard files.isConnected, files.following, let shellContext, let controlPath else {
            stopDirectoryMonitor(); return
        }
        guard directoryMonitor == nil else { return }
        let generation = UUID(); directoryMonitorGeneration = generation
        files.suspendFollowing(reason: "正在确认终端当前环境…")
        do {
            let monitor = try DirectoryFollowMonitor(profile: profile, controlPath: controlPath, context: shellContext, token: directoryToken)
            directoryMonitor = monitor
            monitor.start { [weak self] result in
                Task { @MainActor in
                    guard let self, self.directoryMonitorGeneration == generation, self.controlPath != nil, self.files.following else { return }
                    switch result {
                    case .success(.original):
                        if !self.observingOriginalShell { self.files.resumeFollowing(path: self.originalDirectory?.path) }
                        self.observingOriginalShell = true
                    case .success(.tmux(let path)):
                        self.observingOriginalShell = false
                        self.remoteDirectory = RemoteDirectory(host: self.profile.host, path: path)
                        self.files.resumeFollowing(path: path)
                    case .success(.paused(let reason)):
                        self.observingOriginalShell = false
                        self.files.suspendFollowing(reason: reason.message)
                    case .failure(let error):
                        self.stopDirectoryMonitor()
                        self.files.suspendFollowing(reason: error.localizedDescription)
                    }
                }
            }
        } catch { files.suspendFollowing(reason: error.localizedDescription) }
    }

    deinit { directoryMonitor?.cancel() }
}
