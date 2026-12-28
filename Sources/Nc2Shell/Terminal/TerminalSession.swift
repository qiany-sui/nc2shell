import AppKit
import Combine
import SwiftTerm
import Nc2ShellCore

@MainActor
final class TerminalSession: ObservableObject, Identifiable {
    typealias State = SSHRuntime.State

    let id = UUID()
    let runtime: SSHRuntime
    let follower: DirectoryFollower
    let adapter: TerminalAdapter
    let files: RemoteFilesModel
    let directoryBookmarks: RemoteDirectoryBookmarks
    private var observation: AnyCancellable?

    var profile: ConnectionProfile { runtime.profile }
    var state: State { runtime.state }
    var statusText: String { runtime.statusText }
    var isRunning: Bool { runtime.isRunning }
    var terminal: SessionTerminalView { adapter.terminal }
    var remoteDirectory: RemoteDirectory? { follower.remoteDirectory }
    var controlPath: String? { runtime.controlPath }
    var onEnded: (() -> Void)? {
        get { runtime.onEnded }
        set { runtime.onEnded = newValue }
    }

    init(profile: ConnectionProfile, outputHasEnded: @escaping (LocalProcess) -> Bool = { $0.childfd < 0 },
         localNetworkDenied: @escaping (String, Int) async -> Bool = SSHLocalNetwork.isDenied,
         askpassExecutable: URL? = nil, environment: SessionEnvironment,
         argumentBuilder: @escaping (ConnectionProfile, String) throws -> [String] = SSHCommand.arguments) {
        directoryBookmarks = environment.directoryBookmarks
        files = RemoteFilesModel(environment: environment)
        follower = DirectoryFollower(profile: profile, files: files)
        adapter = TerminalAdapter(follower: follower)
        runtime = SSHRuntime(profile: profile, authentication: environment.credentials.authentication(for: profile),
                             adapter: adapter, follower: follower, outputHasEnded: outputHasEnded,
                             askpassExecutable: askpassExecutable, localNetworkDenied: localNetworkDenied, argumentBuilder: argumentBuilder)
        adapter.runtime = runtime
        observation = runtime.objectWillChange.merge(with: adapter.objectWillChange, follower.objectWillChange)
            .sink { [weak self] in self?.objectWillChange.send() }
    }

    func start(useRememberedPassword: Bool = true) { runtime.start(useRememberedPassword: useRememberedPassword) }
    func disconnect() { runtime.disconnect() }
}
