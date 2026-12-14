import Foundation

/// 数据块的确认仍然逐个处理。只有用于显示的累计进度合并，结束或等待用户决定前立即交付最后一笔。
final class TransferProgress: @unchecked Sendable {
    private let item: TransferQueueItem
    private let lock = NSLock()
    private var scheduled = false
    private var latest: UInt64?
    private var reused: UInt64 = 0

    init(item: TransferQueueItem) { self.item = item }

    func reuse(_ value: UInt64) {
        lock.withLock { reused = reused.addingProgress(value) }
    }

    func update(_ value: UInt64) {
        let schedule = lock.withLock {
            latest = value
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
                self?.flush(timerFired: true)
            }
        }
    }

    @MainActor
    func flush(timerFired: Bool = false) {
        let (total, reusedBytes) = lock.withLock {
            if timerFired { scheduled = false }
            let result = (latest, reused)
            latest = nil
            reused = 0
            return result
        }
        if reusedBytes > 0 { item.recordReused(reusedBytes) }
        if let total { item.record(total) }
    }
}
