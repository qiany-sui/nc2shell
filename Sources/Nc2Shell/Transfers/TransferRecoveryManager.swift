import Foundation
import Combine
import Nc2ShellCore

struct TransferRecoveryTicket {
    let record: RecoverableTransfer
    let token: UUID
    let manager: TransferRecoveryManager
    fileprivate let preparation: Task<Void, Error>

    @MainActor
    func ready() async throws {
        try await preparation.value
        guard manager.owns(self) else { throw ProfileError("任务占用已失效，请重新检查。") }
    }
}

@MainActor
final class TransferRecoveryManager: ObservableObject {
    @Published private(set) var records: [RecoverableTransfer] = []
    @Published private(set) var issues: [UUID: TransferRecoveryStore.RecordIssue] = [:]
    @Published private(set) var error: String?
    let store: TransferRecoveryStore
    private let io = DispatchQueue(label: "nc2shell.transfer-recovery", qos: .utility)
    @Published private var leases: [UUID: UUID] = [:]
    // 从登记发布或领取前一直持有到回调收尾，覆盖排队、冲突等待及两个根之间的空隙。
    private var taskLocks: [UUID: StorageFileLock] = [:]
    private var lastUpdate: Task<Void, Never>?
    private var verified: [UUID: TransferRecoveryStore.Descriptor] = [:]

    init(store: TransferRecoveryStore) {
        self.store = store
        refresh()
    }

    var activeIDs: Set<UUID> { Set(leases.keys) }
    var activity: AnyPublisher<Bool, Never> {
        $leases.map { !$0.isEmpty }.removeDuplicates().eraseToAnyPublisher()
    }
    var pendingRecords: [RecoverableTransfer] { records.filter { leases[$0.id] == nil } }

    func canRecover(_ id: UUID) -> Bool {
        error == nil && leases[id] == nil && records.contains { $0.id == id && $0.cleanupStartedAt == nil }
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable (TransferRecoveryStore) throws -> T) async throws -> T {
        let store = store
        return try await withCheckedThrowingContinuation { continuation in
            io.async { continuation.resume(with: Result { try work(store) }) }
        }
    }

    private final class Registrations {
        var entries: [(record: RecoverableTransfer, token: UUID)] = []
        var failures: [UUID: Error] = [:]
    }
    private var collecting: (group: Registrations, work: Task<Void, Error>)?

    // 同时按提交顺序发布结果，避免一次较早的刷新覆盖已经完成的登记或删除。
    private func update(_ change: @escaping @Sendable (TransferRecoveryStore, [RecoverableTransfer]) throws -> [RecoverableTransfer] = { _, records in records },
                        refresh: Bool = false, group: Registrations? = nil, acquiring: UUID? = nil,
                        onFailure: @escaping @MainActor (Error) -> Void = { _ in }) -> Task<Void, Error> {
        collecting = nil
        let previous = lastUpdate
        let task = Task {
            await previous?.value
            // 等待上一项期间可以继续收集相邻登记。一旦发往存储队列就封闭本组。
            if let group, collecting?.group === group { collecting = nil }
            let additions = group?.entries.map(\.record) ?? []
            let current = records, knownIssues = issues
            // 首次载入失败时，空数组不能代表磁盘上没有任务。只有完整重读成功才能继续变更。
            let reload = refresh || self.error != nil
            do {
                let previous = verified
                let (next, problems, checked, failures, locks) = try await perform { store in
                    var (known, problems) = try reload ? store.loadCatalog() : (current, knownIssues)
                    var checked = previous
                    var failures: [UUID: Error] = [:]
                    var locks: [UUID: StorageFileLock] = [:]
                    if let acquiring { locks[acquiring] = try store.lockTask(acquiring) }
                    if additions.isEmpty { known = try change(store, known) }
                    else {
                        failures = try store.register(additions, records: &known, verified: &checked, issues: &problems, locks: &locks)
                    }
                    return (known, problems, checked, failures, locks)
                }
                for (id, lock) in locks where failures[id] == nil { taskLocks[id] = lock }
                if let group {
                    verified = checked
                    group.failures = failures
                } else if next != current || reload { verified.removeAll() }
                if next != current { records = next }
                if problems != knownIssues { issues = problems }
                if reload { self.error = nil }
                if let group, !failures.isEmpty {
                    for entry in group.entries where failures[entry.record.id] != nil {
                        release(entry.record.id, token: entry.token)
                    }
                }
            } catch {
                if let issue = error as? TransferRecoveryStore.RecordIssue {
                    verified[issue.id] = nil
                    records.removeAll { $0.id == issue.id }
                    issues[issue.id] = issue
                }
                if let group {
                    if additions.count > 1 {
                        // 组末核验可能在一部分描述已发布后失败。重新列出磁盘原件，但不放行本组任务。
                        verified.removeAll()
                        if let catalog = try? await perform({ try $0.loadCatalog() }) {
                            records = catalog.records
                            issues = catalog.issues
                        }
                    }
                    if !(error is TransferRecoveryStore.RecordIssue) { self.error = "登记恢复任务失败：\(error.localizedDescription)" }
                    for entry in group.entries { release(entry.record.id, token: entry.token) }
                }
                onFailure(error)
                throw error
            }
        }
        lastUpdate = Task { _ = await task.result }
        return task
    }

    func refresh() {
        _ = update(refresh: true, onFailure: { self.error = "读取恢复记录失败：\($0.localizedDescription)" })
    }

    func waitForUpdates() async {
        collecting = nil
        await lastUpdate?.value
    }

    func register(_ record: RecoverableTransfer) throws -> TransferRecoveryTicket {
        if let issue = issues[record.id] { throw issue }
        guard leases[record.id] == nil else { throw ProfileError("此任务已在传输或排队中。") }
        let token = claim(record.id)
        let group: Registrations
        let work: Task<Void, Error>
        if let collecting { (group, work) = collecting }
        else {
            group = Registrations()
            work = update(group: group)
            collecting = (group, work)
        }
        group.entries.append((record, token))
        // 限制首项等待的登记数量。组内仍整组复核，下一组按原提交顺序衔接。
        if group.entries.count >= 32 { collecting = nil }
        let preparation = Task {
            try await work.value
            if let failure = group.failures[record.id] { throw failure }
        }
        return TransferRecoveryTicket(record: record, token: token, manager: self, preparation: preparation)
    }

    func acquire(_ id: UUID, profile: ConnectionProfile, allowingCleanup: Bool = false) throws -> TransferRecoveryTicket {
        guard leases[id] == nil else { throw ProfileError("此任务已在其他会话传输或排队中。") }
        guard let record = records.first(where: { $0.id == id }), record.account.matches(profile) else {
            throw ProfileError("恢复记录与当前服务器或账户不匹配，请连接原服务器。")
        }
        guard allowingCleanup || record.cleanupStartedAt == nil else { throw ProfileError("此任务已放弃续传，请继续检查并清理。") }
        let token = claim(id)
        let preparation = update({ store, records in
            guard records.contains(record), try store.load(id: id) == record else {
                throw ProfileError("恢复任务在确认后已变化，请刷新恢复记录后重试。")
            }
            try store.requireCheckpoint(for: record)
            return records
        }, acquiring: id, onFailure: { _ in self.release(id, token: token) })
        return TransferRecoveryTicket(record: record, token: token, manager: self, preparation: preparation)
    }

    func checkpoint(_ ticket: TransferRecoveryTicket, binding localPaths: [String]? = nil,
                    onReusedBytes: @escaping @Sendable (UInt64) -> Void = { _ in }) async throws -> TransferCheckpoint {
        try await ticket.ready()
        let record = ticket.record
        guard let lock = taskLocks[record.id] else { throw ProfileError("任务占用已失效。") }
        do {
            return try await perform { store in
                // 等待槽位、统计大小及用户暂停都可能跨越另一次外部修改。
                try store.requireClaim(lock, for: record)
                let checkpoint = try store.checkpoint(for: record, onReusedBytes: onReusedBytes)
                if let localPaths { try checkpoint.bindRoots(for: record, localPaths: localPaths) }
                return checkpoint
            }
        } catch let issue as TransferRecoveryStore.RecordIssue {
            // 检查点读取不在变更队列内，按提交顺序重新读取，避免晚到错误覆盖后续修复。
            refresh()
            throw issue
        }
    }

    func markCleanupStarted(_ ticket: TransferRecoveryTicket) async throws -> RecoverableTransfer {
        guard owns(ticket), let lock = taskLocks[ticket.record.id] else { throw ProfileError("任务占用已失效，请重新检查。") }
        let record = ticket.record
        try await update({ store, records in
            let marked = try store.markCleanupStarted(record.id, expected: record, held: lock)
            return records.map { $0.id == record.id ? marked : $0 }
        }).value
        guard let marked = records.first(where: { $0.id == record.id }), marked.cleanupStartedAt != nil else {
            throw ProfileError("任务已变化，请重新检查。")
        }
        var expected = record
        expected.cleanupStartedAt = marked.cleanupStartedAt
        guard expected == marked else { throw ProfileError("任务已变化，请重新检查。") }
        return marked
    }

    func completeCleanup(_ ticket: TransferRecoveryTicket, marked: RecoverableTransfer, checkpoint: TransferCheckpoint) async throws {
        guard owns(ticket), let lock = taskLocks[ticket.record.id] else { throw ProfileError("任务占用已失效。") }
        let id = ticket.record.id
        try await update({ store, records in
            try store.removeCompletedCleanup(id, expected: marked, completed: checkpoint, held: lock)
            return records.filter { $0.id != id }
        }, onFailure: { failure in
            // 描述已移除，后续刷新和排队都不能再把该任务当成待恢复记录。
            guard failure is TransferRecoveryStore.CheckpointRetained else { return }
            self.verified[id] = nil
            self.records.removeAll { $0.id == id }
        }).value
    }

    private func claim(_ id: UUID) -> UUID {
        let token = UUID()
        leases[id] = token
        return token
    }

    private func release(_ id: UUID, token: UUID) {
        guard leases[id] == token else { return }
        taskLocks[id] = nil
        leases[id] = nil
    }

    func owns(_ ticket: TransferRecoveryTicket) -> Bool { leases[ticket.record.id] == ticket.token }

    // 清理控制器只在检查操作已经返回后释放，不再触发重复的磁盘写入。
    func releasePrepared(_ ticket: TransferRecoveryTicket) {
        release(ticket.record.id, token: ticket.token)
    }

    func finish(_ ticket: TransferRecoveryTicket, completed: Bool) async {
        collecting = nil
        guard owns(ticket) else { return }
        _ = await ticket.preparation.result
        guard owns(ticket) else { return }
        if completed {
            do { try await remove(ticket.record) }
            catch {
                if !(error is TransferRecoveryStore.RecordIssue) {
                    self.error = "文件已传输，但恢复记录未能清理：\(error.localizedDescription)"
                }
            }
        }
        release(ticket.record.id, token: ticket.token)
    }

    private func remove(_ record: RecoverableTransfer) async throws {
        let lock = taskLocks[record.id]
        try await update({ store, records in
            try store.remove(record.id, expected: record, held: lock)
            return records.filter { $0.id != record.id }
        }).value
    }

    func removeRecord(_ record: RecoverableTransfer) async throws {
        guard leases[record.id] == nil else { throw ProfileError("请先停止此任务，再移除恢复记录。") }
        guard records.contains(record) else { throw ProfileError("任务已变化，请刷新恢复记录。") }
        let token = claim(record.id)
        defer { release(record.id, token: token) }
        try await remove(record)
    }

    func orphanedMetadata() async throws -> TransferRecoveryStore.MetadataPreview {
        await waitForUpdates()
        var preview = try await perform { try $0.orphanedCatalog() }
        preview.candidates.removeAll { issues[$0.id] != nil || leases[$0.id] != nil }
        return preview
    }

    func removeOrphanedMetadata(_ candidates: [RecoveryMetadataCandidate]) async throws {
        await waitForUpdates()
        guard candidates.allSatisfy({ issues[$0.id] == nil }) else { throw ProfileError("恢复记录异常，请先刷新检查。") }
        guard candidates.allSatisfy({ leases[$0.id] == nil }) else { throw ProfileError("恢复资料正在使用，请重新检查。") }
        let claims = candidates.map { ($0.id, claim($0.id)) }
        defer { for (id, token) in claims { release(id, token: token) } }
        try await perform { store in
            for candidate in candidates { try store.removeOrphanedMetadata(expected: candidate) }
        }
    }
}
