import Foundation

/// SwiftTerm 按会话串行交付输出。慢盘积压时只暂停该会话的交付队列，让 PTY 自然反压，主队列仍可响应。
@MainActor
final class TerminalLogWriter {
    // FileHandle 与跨块解析状态只由同一个串行写队列访问。
    private final class Sink: @unchecked Sendable {
        let log: TerminalOutputLog
        private var failure: Error?

        init(_ log: TerminalOutputLog) { self.log = log }

        func write(_ bytes: ArraySlice<UInt8>) -> Bool {
            guard failure == nil else { return false }
            do { try log.append(bytes); return false }
            catch { failure = error; return true }
        }

        func close() throws {
            if let failure { try? log.close(); throw failure }
            try log.close()
        }
    }

    private let io = DispatchQueue(label: "nc2shell.terminal-log", qos: .utility)
    private let delivery: DispatchQueue
    private let sink: Sink
    private let onFailure: @MainActor (TerminalLogWriter) -> Void
    private var bytesPending = 0
    private var blocksPending = 0
    private(set) var isSuspended = false

    init(_ log: TerminalOutputLog, delivery: DispatchQueue, onFailure: @escaping @MainActor (TerminalLogWriter) -> Void) {
        precondition(delivery !== DispatchQueue.main)
        self.sink = Sink(log)
        self.delivery = delivery
        self.onFailure = onFailure
    }

    func append(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        let count = bytes.count
        bytesPending += count
        blocksPending += 1
        if !isSuspended && (bytesPending >= 1_048_576 || blocksPending >= 128) {
            isSuspended = true
            delivery.suspend()
        }
        io.async { [self, sink] in
            let failed = sink.write(bytes)
            DispatchQueue.main.async {
                self.bytesPending -= count
                self.blocksPending -= 1
                if self.isSuspended && self.bytesPending <= 262_144 && self.blocksPending <= 32 {
                    self.isSuspended = false
                    self.delivery.resume()
                }
                if failed { self.onFailure(self) }
            }
        }
    }

    func close() async throws {
        try await withCheckedThrowingContinuation { continuation in
            io.async { [sink] in
                let result = Result { try sink.close() }
                // 同步日志前的所有输出交付和失败回调都应在调用方观察到结束之前完成。
                DispatchQueue.main.async { continuation.resume(with: result) }
            }
        }
    }
}
