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

    var isRunning: Bool { !active.isEmpty }
    var isIdle: Bool { active.isEmpty && waiting.isEmpty }
    var soleActiveID: UUID? { active.count == 1 ? active.keys.first : nil }
    var transferredBytes: UInt64 {
        active.isEmpty ? lastBytes : active.values.reduce(0) { $0.addingProgress($1.item.bytes) }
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
                guard record.roots.count == 1, let confirmedDestination,
                      confirmedDestination.standardizedFileURL.resolvingSymlinksInPath() ==
                        URL(fileURLWithPath: record.roots[0].localPath).standardizedFileURL.resolvingSymlinksInPath() else {
                    throw ProfileError("Finder 断点与原下载位置绑定，请重新确认原目标后续传；更换目标请重新下载。")
                }
            }
            // 先同步核对面板选择。登记时捕获同一条记录，开始统计和写入之前再逐次比对磁盘。
            let ticket = try recovery.acquire(id, profile: profile)
            enqueue(TransferRequest(ticket: ticket, completion: { _ in }))
        } catch { directory.error = error.localizedDescription }
    }

    func enqueue(_ request: TransferRequest, batch: RemoteDownloadBatch? = nil) {
        do {
            guard directory.isConnected, batch == nil || directory.connectionID == batch?.connectionID,
                  recovery.owns(request.ticket) else { throw ProfileError("连接已变化或恢复任务的执行占用已失效。") }
            let job = try TransferJob(request: request, directory: directory, batch: batch)
            directory.error = nil
            waiting.append(job)
            transferItems.append(job.item)
            startNext()
        } catch {
            if batch == nil || directory.connectionID == batch?.connectionID { directory.error = error.localizedDescription }
            Task { await request.finish(error) }
        }
    }

    func disconnect() {
        let failure = SFTPError.message("连接已断开，队列已停止；重新连接后请重新添加任务。")
        let queued = waiting, running = active
        waiting.removeAll(); active.removeAll()
        if !running.isEmpty { directory.error = "传输已中断，正在确认未完成文件的位置…" }
        for job in queued { finishWaiting(job, error: failure) }
        for job in running.values { job.cancel(failure, byUser: false) }
    }

    private func startNext() {
        while let makeClient = directory.makeClient, !directory.isManagingFiles,
              active.count < settings.preferences.maxConcurrentTransfers, let job = waiting.first {
            let item = job.item, id = item.id
            guard item.state != .paused else { return }
            do {
                guard item.connectionID == directory.connectionID else { throw SFTPError.message("连接已变化，请重新添加任务。") }
                for scope in job.scopes { try scope.revalidate() }
            } catch {
                waiting.removeFirst()
                finishWaiting(job, error: error)
                continue
            }
            guard reservations.acquire(id: id, scopes: job.scopes) else { return }
            waiting.removeFirst()
            active[id] = job
            item.state = .running; item.isEstimating = true; item.resetSpeed()
            directory.error = nil
            updateSummary()
            Task { await run(job, makeClient: makeClient) }
        }
    }

    private func run(_ job: TransferJob, makeClient: () throws -> SFTPClient) async {
        let item = job.item, id = item.id
        func requireCurrent() throws {
            guard active[id] === job, directory.connectionID == item.connectionID else {
                throw SFTPError.message("连接已变化，请确认传输结果后重试。")
            }
        }
        var failure: Error?
        var detail: String?
        var registered = false
        do {
            // 入队时先占用槽位，后台持久化完成前不能发起任何 SFTP 操作。
            try await job.request.ticket.ready()
            registered = true
            try requireCurrent()
            guard !job.cancelRequested else { throw SFTPError.message("传输已取消。") }
            for scope in job.scopes { try scope.revalidate() }
            let client = try makeClient()
            job.client = client
            if job.cancelRequested { client.cancel() }
            if item.state == .paused { client.setPaused(true) }
            let total = try await job.estimate(client)
            try requireCurrent()
            for scope in job.scopes { try scope.revalidate() }
            item.finishEstimation(total)
            let result = try await job.transfer(client) {
                try requireCurrent()
                updateSummary()
            }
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
        // 没有启动过写入的排队项立即退出可见队列；登记完成、释放占用后才回复 Finder。
        finishItem(job, error: error)
        Task { await job.request.finish(error) }
    }

    private func finishItem(_ job: TransferJob, error: Error?, detail: String? = nil) {
        let item = job.item
        guard !item.state.isFinished else { return }
        objectWillChange.send()
        let cancelled = job.cancelRequested || job.conflicts.wasCancelledByUser
        item.state = error == nil ? .completed : cancelled ? .cancelled : .failed
        item.detail = error?.localizedDescription ?? detail
        item.isEstimating = false; item.isWaitingForConflict = false; item.resetSpeed()
    }

    func pause(_ id: UUID) {
        guard let job = active[id] ?? waiting.first(where: { $0.item.id == id }),
              job.item.state == .running || job.item.state == .queued else { return }
        job.item.state = .paused; job.item.resetSpeed()
        job.client?.setPaused(true)
    }

    func resume(_ id: UUID) {
        guard let job = active[id] ?? waiting.first(where: { $0.item.id == id }), job.item.state == .paused else { return }
        job.item.state = active[id] != nil ? .running : .queued
        job.item.resetSpeed()
        if active[id] != nil { job.client?.setPaused(false) }
        else { startNext() }
    }

    func cancel(_ id: UUID) {
        if let job = active[id] {
            job.cancel(SFTPError.message("已取消本批下载，已完成的文件保留。"), byUser: true)
        } else if let index = waiting.firstIndex(where: { $0.item.id == id }) {
            let job = waiting.remove(at: index)
            let failure = SFTPError.message("已取消等待中的任务。")
            job.cancel(failure, byUser: true)
            finishWaiting(job, error: failure)
            startNext()
        }
    }

    func cancelRunning() { for id in Array(active.keys) { cancel(id) } }
    func clearCompleted() { transferItems.removeAll { $0.state == .completed } }
    func clearFinished() { transferItems.removeAll { $0.state.isFinished } }
}
