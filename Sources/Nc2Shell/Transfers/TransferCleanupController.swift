import Foundation
import Combine
import Nc2ShellCore

@MainActor
final class TransferCleanupController: ObservableObject {
    enum Phase { case idle, inspecting, ready, deleting, cancelling, done, checkpointRetained, failed }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var plan: TransferCleanupPlan?
    @Published private(set) var record: RecoverableTransfer?
    @Published private(set) var error: String?
    @Published private(set) var isConnected = false
    var isWorking: Bool { phase == .inspecting || phase == .deleting || phase == .cancelling }
    private let reservations: TransferPathReservations
    private var profile: ConnectionProfile?
    private var makeClient: (() throws -> SFTPClient)?
    private var active: Operation?

    private final class Operation {
        let id = UUID()
        let ticket: TransferRecoveryTicket
        let client: SFTPClient
        var checkpoint: TransferCheckpoint?
        var cancelled = false
        init(ticket: TransferRecoveryTicket, client: SFTPClient) {
            self.ticket = ticket; self.client = client
        }
    }

    init(reservations: TransferPathReservations? = nil) { self.reservations = reservations ?? .shared }

    func connect(profile: ConnectionProfile, makeClient: @escaping () throws -> SFTPClient) {
        disconnect()
        self.profile = profile; self.makeClient = makeClient; isConnected = true
    }

    func disconnect() {
        isConnected = false; profile = nil; makeClient = nil
        cancel()
    }

    func prepare(_ id: UUID, manager: TransferRecoveryManager) {
        guard active == nil else { return }
        plan = nil; record = nil; error = nil
        do {
            guard isConnected, let profile, let makeClient else { throw ProfileError("请先连接原服务器。") }
            let ticket = try manager.acquire(id, profile: profile, allowingCleanup: true)
            let operation: Operation
            do {
                operation = Operation(ticket: ticket, client: try makeClient())
                guard reservations.acquireExclusive(id: operation.id) else { operation.client.cancel(); throw ProfileError("当前有传输或文件操作，请完成后重试。") }
            } catch { Task { await manager.finish(ticket, completed: false) }; throw error }
            active = operation; record = ticket.record; phase = .inspecting
            Task {
                do {
                    let checkpoint = try await manager.checkpoint(ticket)
                    guard !operation.cancelled else { throw CancellationError() }
                    operation.checkpoint = checkpoint
                    let result = try await operation.client.inspectCleanup(task: ticket.record, checkpoint: checkpoint)
                    guard !operation.cancelled else { throw CancellationError() }
                    plan = result; phase = .ready
                } catch { fail(operation, error: error) }
            }
        } catch { self.error = error.localizedDescription; phase = .failed }
    }

    func confirm() {
        guard phase == .ready, isConnected, let operation = active, let plan,
              let checkpoint = operation.checkpoint, !operation.cancelled else { return }
        phase = .deleting
        Task {
            do {
                let ticket = operation.ticket
                let marked = try await ticket.manager.markCleanupStarted(ticket)
                guard !operation.cancelled else { throw CancellationError() }
                try await operation.client.executeCleanup(task: ticket.record, checkpoint: checkpoint, expectedPlan: plan)
                guard !operation.cancelled else { throw CancellationError() }
                try await ticket.manager.completeCleanup(ticket, marked: marked, checkpoint: checkpoint)
                if let log = checkpoint.retainedLog {
                    error = "半成品已清理，已保留未清理的旧检查点日志：\(log.path)"
                    phase = .checkpointRetained
                } else { phase = .done }
                release(operation)
            } catch let warning as TransferRecoveryStore.CheckpointRetained {
                error = "\(warning.localizedDescription)\n请在“传输管理”中选择“清理本地恢复资料…”，核对后移除检查点。"
                phase = .checkpointRetained; release(operation)
            } catch { fail(operation, error: error) }
        }
    }

    func cancel() {
        guard let operation = active else { return }
        operation.cancelled = true; operation.client.cancel()
        if isWorking { phase = .cancelling }
        else { phase = .idle; plan = nil; release(operation) }
    }

    private func fail(_ operation: Operation, error: Error) {
        self.error = operation.cancelled ? "清理已停止。已删除的部分不会恢复；剩余内容和恢复记录保留，可重新检查。" : error.localizedDescription
        phase = .failed
        release(operation)
    }

    private func release(_ operation: Operation) {
        operation.client.cancel()
        operation.ticket.manager.releasePrepared(operation.ticket)
        reservations.release(id: operation.id)
        if active === operation { active = nil }
    }
}
