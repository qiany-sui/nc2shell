import Combine
import Foundation

@MainActor
final class AppLifecycle {
    private let workspace: WorkspaceModel
    private let recovery: TransferRecoveryManager
    private let reservations: TransferPathReservations
    private var observers: Set<AnyCancellable> = []
    var onAllWorkEnded: (() -> Void)?
    private(set) var isTerminating = false
    var configurationActive = false {
        didSet { if !configurationActive { notifyIfIdle() } }
    }

    init(workspace: WorkspaceModel, recovery: TransferRecoveryManager, reservations: TransferPathReservations) {
        self.workspace = workspace
        self.recovery = recovery
        self.reservations = reservations
        workspace.onSessionEnded = { [weak self] in self?.notifyIfIdle() }
        reservations.changes.sink { [weak self] in self?.notifyIfIdle() }.store(in: &observers)
        // Published 在赋值前通知，必须等占用状态提交后再决定是否允许退出。
        recovery.activity.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.notifyIfIdle() }.store(in: &observers)
    }

    var hasActiveWork: Bool { configurationActive || workspace.hasRunningSessions || !recovery.activeIDs.isEmpty || !reservations.isIdle }

    func disconnectAll() {
        if onAllWorkEnded != nil { isTerminating = true }
        workspace.sessions.filter { $0.isRunning }.forEach { $0.disconnect() }
        // 确认框运行期间工作可能已经结束，此时不会再收到新的结束通知。
        notifyIfIdle()
    }

    private func notifyIfIdle() {
        guard !hasActiveWork, let completion = onAllWorkEnded else { return }
        onAllWorkEnded = nil
        completion()
    }
}
