import Foundation
import Combine
import Nc2ShellCore

@MainActor
final class TransferScheduler: ObservableObject {
    @Published private(set) var transferItems: [TransferQueueItem] = []
    private let directory: RemoteBrowserModel
    private let recovery: TransferRecoveryManager
    let settings: TransferSettingsController
    private let reservations = TransferPathReservations.shared
    private var observers = Set<AnyCancellable>()
    private var waiting: [TransferJob] = []
    private var active: [UUID: TransferJob] = [:]
    private var lastBytes: UInt64 = 0

    // 新的路径准备完成或新增预约都不会使旧冲突消失。只有释放预约或改变等待顺序才需要重新扫描。
    private struct BlockedPrefix {
        let releaseRevision: UInt64
        var count = 0
        var scopes = TransferPathReservations.ScopeSet([])
    }
    private var blocked = BlockedPrefix(releaseRevision: 0)

    private var starting: TransferJob? {
        guard let first = waiting.first, first.item.isEstimating else { return nil }
        return first
    }
    var isRunning: Bool { !active.isEmpty || starting != nil }
    var isIdle: Bool { active.isEmpty && waiting.isEmpty }
    var soleActiveID: UUID? { active.isEmpty ? starting?.item.id : (active.count == 1 ? active.keys.first : nil) }
    var transferredBytes: UInt64 {
        isRunning ? active.values.reduce(0) { $0.addingProgress($1.item.bytes) } : lastBytes
    }

    init(directory: RemoteBrowserModel, environment: SessionEnvironment) {
        self.directory = directory
        recovery = environment.recovery
        settings = environment.transferSettings
        settings.$preferences.map(\.maxConcurrentTransfers).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.startNext() }.store(in: &observers)
        reservations.changes.sink { [weak self] in
            self?.objectWillChange.send()
            self?.startNext()
        }.store(in: &observers)
    }

    func canRecover(_ item: TransferQueueItem) -> Bool { recovery.canRecover(item.recoveryID) }

    func register(name: String, direction: RecoverableTransfer.Direction, roots: [RecoverableTransfer.Root],
                  finder: Bool = false) throws -> TransferRecoveryTicket {
        guard let profile = directory.profile else { throw ProfileError("连接已变化，请重新添加任务。") }
        let record = RecoverableTransfer(account: .init(profile: profile), name: name, direction: direction, roots: roots,
                                         requiresDestinationConfirmation: finder, attributes: settings.preferences.attributes)
        return try recovery.register(record)
    }

    func submit(name: String, direction: RecoverableTransfer.Direction, roots: [RecoverableTransfer.Root],
                completion: @escaping (Error?) -> Void = { _ in }) {
        do {
            let ticket = try register(name: name, direction: direction, roots: roots)
            enqueue(TransferRequest(ticket: ticket, completion: completion))
        } catch { directory.error = error.localizedDescription; completion(error) }
    }

    func recover(_ id: UUID, confirmedDestination: URL?) {
        guard let profile = directory.profile, !directory.isManagingFiles else {
            directory.error = "请先连接原服务器，并等待文件操作结束后续传。"; return
        }
        do {
            if let record = recovery.records.first(where: { $0.id == id }), record.requiresDestinationConfirmation {
                guard record.roots.count == 1, confirmedDestination != nil else {
                    throw ProfileError("Finder 断点与原下载位置绑定，请重新确认原目标后续传；更换目标请重新下载。")
                }
            }
            // 先同步核对面板选择。登记时捕获同一条记录，开始统计和写入之前再逐次比对磁盘。
            let ticket = try recovery.acquire(id, profile: profile)
            enqueue(TransferRequest(ticket: ticket, completion: { _ in }),
                    confirmedDestination: ticket.record.requiresDestinationConfirmation ? confirmedDestination : nil)
        } catch { directory.error = error.localizedDescription }
    }

    func enqueue(_ request: TransferRequest, batch: RemoteDownloadBatch? = nil, confirmedDestination: URL? = nil) {
        do {
            guard directory.isConnected, batch == nil || directory.connectionID == batch?.connectionID,
                  recovery.owns(request.ticket) else { throw ProfileError("连接已变化或恢复任务的执行占用已失效。") }
            let job = TransferJob(request: request, directory: directory, batch: batch)
            let record = request.ticket.record
            directory.error = nil
            if isIdle, reservations.isIdle, !directory.isManagingFiles {
                job.item.state = .running
                job.item.isEstimating = true
                directory.message = "正在准备传输路径…"
            }
            reservations.beginPreparing(job.item.id)
            waiting.append(job)
            transferItems.append(job.item)
            TransferPaths.queue.async {
                let result = Result { try TransferPaths(record: record, confirmedDestination: confirmedDestination) }
                DispatchQueue.main.async { self.prepared(job, result: result) }
            }
        } catch {
            if batch == nil || directory.connectionID == batch?.connectionID { directory.error = error.localizedDescription }
            Task { await request.finish(error) }
        }
    }

    private func prepared(_ job: TransferJob, result: Result<TransferPaths, Error>) {
        func stop(_ error: Error) {
            Task {
                await job.request.finish(error) {
                    reservations.endPreparing(job.item.id)
                }
            }
        }
        if let error = job.stoppedWhilePreparing { stop(error); return }
        guard let index = waiting.firstIndex(where: { $0 === job }) else {
            stop(ProfileError("任务已不在当前队列中。"))
            return
        }
        do {
            guard directory.connectionID == job.item.connectionID else { throw ProfileError("连接已变化，请重新添加任务。") }
            job.paths = try result.get()
            reservations.endPreparing(job.item.id)
        } catch {
            waiting.remove(at: index)
            if directory.connectionID == job.item.connectionID {
                directory.error = error.localizedDescription
                if job.item.isEstimating { directory.message = nil }
            }
            transferItems.removeAll { $0.id == job.item.id }
            finishItem(job, error: error)
            stop(error)
        }
        startNext()
    }

    func disconnect() {
        let failure = SFTPError.message("连接已断开，队列已停止；重新连接后请重新添加任务。")
        let queued = waiting, running = active
        waiting.removeAll(); active.removeAll()
        resetBlockedPrefix()
        if !running.isEmpty { directory.error = "传输已中断，正在确认未完成文件的位置…" }
        for job in queued { finishWaiting(job, error: failure) }
        for job in running.values { job.cancel(failure, byUser: false) }
    }

    private func resetBlockedPrefix() {
        blocked = BlockedPrefix(releaseRevision: reservations.releaseRevision)
    }

    private func startNext() {
        let limit = settings.preferences.maxConcurrentTransfers
        if blocked.releaseRevision != reservations.releaseRevision || limit == 1 { resetBlockedPrefix() }
        guard !reservations.isExclusive else { return }
        while let makeClient = directory.makeClient, !directory.isManagingFiles,
              active.count < limit, blocked.count < waiting.count {
            let index = blocked.count
            let job = waiting[index]
            guard let paths = job.paths else { return }
            let item = job.item, id = item.id
            guard item.connectionID == directory.connectionID else {
                waiting.remove(at: index)
                finishWaiting(job, error: SFTPError.message("连接已变化，请重新添加任务。"))
                continue
            }
            guard !job.pausedInQueue else { return }
            // 前面的任务可能还要写另一个目标。即使那个目标现在空闲，也要保留原来的读写顺序。
            if blocked.scopes.conflicts(with: paths.scopes) || !reservations.acquire(id: id, scopes: paths.scopes) {
                guard limit > 1, item.state != .paused, !paths.scopes.isEmpty else { return }
                blocked.scopes.formUnion(paths.scopes)
                blocked.count += 1
                continue
            }
            waiting.remove(at: index)
            active[id] = job
            if item.state != .paused { item.state = .running }
            item.isEstimating = true; item.resetSpeed()
            directory.error = nil
            updateSummary()
            Task { await run(job, paths: paths, makeClient: makeClient) }
        }
    }

    private func run(_ job: TransferJob, paths: TransferPaths, makeClient: () throws -> SFTPClient) async {
        let item = job.item, id = item.id
        func requireCurrent() throws {
            guard active[id] === job, directory.connectionID == item.connectionID, recovery.owns(job.request.ticket) else {
                throw SFTPError.message("连接已变化，请确认传输结果后重试。")
            }
            guard !job.cancelRequested else { throw SFTPError.message("传输已取消。") }
        }
        var failure: Error?
        var detail: String?
        var registered = false
        do {
            // 入队时先占用槽位，后台持久化完成前不能发起任何 SFTP 操作。
            try await job.request.ticket.ready()
            registered = true
            try requireCurrent()
            try await paths.revalidate()
            try requireCurrent()
            let client = try makeClient()
            job.client = client
            if item.state == .paused { client.setPaused(true) }
            let total = try await job.estimate(client, paths: paths)
            try requireCurrent()
            try await paths.revalidate()
            try requireCurrent()
            item.finishEstimation(total)
            let result = try await job.transfer(client, paths: paths, requireCurrent: requireCurrent, onPosition: updateSummary)
            try requireCurrent()
            item.record(result.bytes)
            detail = job.successMessage(result)
        } catch { failure = error }
        job.client?.cancel(); job.client = nil
        await job.request.finish(failure) {
            if active[id] === job, directory.connectionID == item.connectionID {
                lastBytes = item.bytes
                active[id] = nil
                if let failure { directory.error = failure.localizedDescription }
                directory.message = detail
                updateSummary()
            } else if !directory.isConnected, directory.lastDisconnectedID == item.connectionID, let failure {
                directory.error = "传输已中断：\(failure.localizedDescription)"
            }
            if !registered { transferItems.removeAll { $0.id == id } }
            finishItem(job, error: failure, detail: detail)
            // 文件和任务记录均已收尾，Finder 回调才可安全排入下一项。
            reservations.release(id: id)
        }
        guard directory.connectionID == item.connectionID else { return }
        startNext()
        if isIdle, directory.isConnected, !directory.isLoading {
            let failure = directory.error
            directory.refresh()
            directory.error = failure
        }
    }

    private func updateSummary() {
        if active.count > 1 { directory.message = "正在处理 \(active.count) 个传输任务" }
        else if let job = active.values.first { directory.message = job.label }
    }

    private func finishWaiting(_ job: TransferJob, error: Error) {
        // 立即更新队列反馈。路径检查和登记都完成后，才归还领取权并回复 Finder。
        if job.item.isEstimating, directory.connectionID == job.item.connectionID { directory.message = nil }
        finishItem(job, error: error)
        if job.paths == nil { job.stoppedWhilePreparing = error }
        else { Task { await job.request.finish(error) } }
    }

    private func finishItem(_ job: TransferJob, error: Error?, detail: String? = nil) {
        let item = job.item
        guard !item.state.isFinished else { return }
        objectWillChange.send()
        let cancelled = job.cancelRequested || job.conflicts.wasCancelledByUser
        item.state = error == nil ? .completed : cancelled ? .cancelled : .failed
        item.detail = error?.localizedDescription ?? detail
        if let log = job.retainedLog {
            item.detail = [item.detail, "已保留未清理的旧检查点日志：\(log.path)"].compactMap { $0 }.joined(separator: "\n")
        }
        item.isEstimating = false; item.isWaitingForConflict = false; item.resetSpeed()
    }

    func pause(_ id: UUID) {
        guard let job = active[id] ?? waiting.first(where: { $0.item.id == id }),
              job.item.state == .running || job.item.state == .queued else { return }
        // 已轮到准备的任务暂停时仍占一个并发位置，真正排队中的暂停项不能提前创建通道。
        if let index = waiting.firstIndex(where: { $0 === job }) {
            if index < blocked.count { resetBlockedPrefix() }
            job.pausedInQueue = job.paths != nil || active.count + index >= settings.preferences.maxConcurrentTransfers
        }
        job.item.state = .paused; job.item.resetSpeed()
        job.client?.setPaused(true)
    }

    func resume(_ id: UUID) {
        guard let job = active[id] ?? waiting.first(where: { $0.item.id == id }), job.item.state == .paused else { return }
        job.pausedInQueue = false
        job.item.state = active[id] != nil || job === starting ? .running : .queued
        job.item.resetSpeed()
        if active[id] != nil { job.client?.setPaused(false) }
        else { startNext() }
    }

    func cancel(_ id: UUID) {
        if let job = active[id] {
            job.cancel(SFTPError.message("已取消本批下载，已完成的文件保留。"), byUser: true)
        } else if let index = waiting.firstIndex(where: { $0.item.id == id }) {
            if index < blocked.count { resetBlockedPrefix() }
            let job = waiting.remove(at: index)
            let failure = SFTPError.message("已取消等待中的任务。")
            job.cancel(failure, byUser: true)
            finishWaiting(job, error: failure)
            startNext()
        }
    }

    func cancelRunning() {
        if let starting { cancel(starting.item.id) }
        for id in Array(active.keys) { cancel(id) }
    }
    func clearCompleted() { transferItems.removeAll { $0.state == .completed } }
    func clearFinished() { transferItems.removeAll { $0.state.isFinished } }
}
