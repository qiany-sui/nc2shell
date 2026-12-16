import Foundation
import Darwin

struct SFTPWritePipe {
    let handle: FileHandle

    init(_ handle: FileHandle) throws {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        // 子进程停读时不能卡在一次大于管道剩余空间的 write，关闭时也不能触发 SIGPIPE。
        guard flags >= 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw SFTPError.message("无法设置文件连接的写入管道。")
        }
        self.handle = handle
    }

    func write(_ data: Data, deadline: ContinuousClock.Instant, checkCancellation: () throws -> Void) throws {
        var pipe = pollfd(fd: handle.fileDescriptor, events: Int16(POLLOUT), revents: 0)
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                try checkCancellation()
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw SFTPError.message("文件连接写入超时，传输已停止。") }
                let count = Darwin.write(pipe.fd, base.advanced(by: sent), bytes.count - sent)
                if count > 0 { sent += count; continue }
                if count < 0, errno == EINTR { continue }
                guard count < 0, errno == EAGAIN else { throw SFTPError.message("写入文件连接失败。") }
                let interval = min(remaining, .milliseconds(200))
                let milliseconds = max(1, Int32(interval.components.attoseconds / 1_000_000_000_000_000))
                let ready = poll(&pipe, 1, milliseconds)
                if ready < 0, errno == EINTR { continue }
                guard ready >= 0, pipe.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0 else {
                    throw SFTPError.message("文件连接写入通道已关闭。")
                }
            }
        }
    }
}

/// 每个通道只有一个协议队列，暂停、取消和冲突答复仍可从队列之外唤醒。
final class SFTPTransport: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.nc2oding.sftp", qos: .userInitiated)
    private let lock = NSCondition()
    private var cancelled = false
    private var paused = false
    private var conflictWait: ConflictDecisionWait?
    private var child: Process?
    private var input: SFTPWritePipe?
    private var output: FileHandle?
    private let arguments: [String]
    private let bandwidthLimiter: TransferBandwidthLimiter?
    private let requestWindow: Int
    private var sequence: UInt32 = 0

    init(arguments: [String], bandwidthLimiter: TransferBandwidthLimiter?, requestWindow: Int) {
        self.arguments = arguments
        self.bandwidthLimiter = bandwidthLimiter
        self.requestWindow = min(16, max(1, requestWindow))
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        self.paused = paused
        lock.broadcast()
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.broadcast()
        let process = child
        let waiting = conflictWait
        lock.unlock()
        waiting?.cancel()
        if let process, process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    deinit { cancel(); try? input?.handle.close(); try? output?.close() }

    func perform<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { try self.waitUntilResumed(); try self.start(); continuation.resume(returning: try operation()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func checkCancellation() throws {
        if isCancelled { throw SFTPError.message("传输已取消或连接已断开。") }
    }

    func waitUntilResumed() throws {
        lock.lock()
        while paused && !cancelled { lock.wait() }
        let stopped = cancelled
        lock.unlock()
        if stopped { throw SFTPError.message("传输已取消或连接已断开。") }
    }

    private func start() throws {
        if child != nil { return }
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: SSHCommand.executable)
        process.arguments = arguments
        process.standardInput = stdin; process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in self?.cancel() }
        let writer = try SFTPWritePipe(stdin.fileHandleForWriting)
        lock.lock()
        guard !cancelled else { lock.unlock(); throw SFTPError.message("文件连接已取消。") }
        do { try process.run() } catch { lock.unlock(); throw error }
        child = process
        input = writer; output = stdout.fileHandleForReading
        lock.unlock()
        try? stdin.fileHandleForReading.close(); try? stdout.fileHandleForWriting.close()
        var hello = SFTPWriter(); hello.byte(1); hello.uint32(3)
        do {
            try writePacket(hello.data)
            var reply = SFTPReader(try readPacket())
            guard try reply.byte() == 2, try reply.uint32() == 3 else { throw SFTPError.message("服务器不支持 SFTP v3。") }
        } catch {
            cancel()
            throw error
        }
    }

    private func writePacket(_ data: Data) throws {
        var framed = SFTPWriter(); framed.string(data)
        guard let input else { throw SFTPError.message("文件连接未建立。") }
        try input.write(framed.data, deadline: .now + .seconds(30), checkCancellation: checkCancellation)
    }

    private func readBytes(_ count: Int, checkCancelled: Bool) throws -> Data {
        guard let output else { throw SFTPError.message("文件连接未建立。") }
        var result = Data()
        let deadline = ContinuousClock.now + .seconds(30)
        while result.count < count {
            if checkCancelled { try checkCancellation() }
            guard ContinuousClock.now < deadline else { throw SFTPError.message("文件服务器响应超时。") }
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 200)
            if ready < 0 { if errno == EINTR { continue }; throw SFTPError.message("读取文件连接失败。") }
            if ready == 0 { continue }
            var buffer = [UInt8](repeating: 0, count: min(count - result.count, 65536))
            let readCount = Darwin.read(output.fileDescriptor, &buffer, buffer.count)
            if readCount < 0, errno == EINTR { continue }
            guard readCount > 0 else { throw SFTPError.message("SFTP 通道已关闭，请确认服务器启用了 SFTP 并重新连接。") }
            result.append(contentsOf: buffer.prefix(readCount))
        }
        return result
    }

    private func readPacket(checkCancelled: Bool = true) throws -> Data {
        var header = SFTPReader(try readBytes(4, checkCancelled: checkCancelled))
        let count = try header.uint32()
        guard count > 0, count <= 1_048_576 else { throw SFTPError.message("SFTP 响应长度无效。") }
        return try readBytes(Int(count), checkCancelled: checkCancelled)
    }

    func request(_ type: UInt8, _ body: SFTPWriter, expecting: UInt8) throws -> SFTPReader {
        // 已发送请求仍完整读完响应，暂停时间不计入服务器响应超时。
        try waitUntilResumed()
        do {
            sequence &+= 1
            var packet = SFTPWriter(); packet.byte(type); packet.uint32(sequence); packet.data.append(body.data)
            try writePacket(packet.data)
            var response = SFTPReader(try readPacket(), onMalformed: cancel)
            let received = try response.byte()
            guard try response.uint32() == sequence else { throw SFTPError.message("SFTP 响应序号不匹配。") }
            if received == 101 {
                let code = try response.uint32(), message = try response.text()
                if code != 0 { throw SFTPError.status(code, message) }
            }
            guard received == expecting else { throw SFTPError.message("SFTP 返回了意外响应。") }
            return response
        } catch let error as SFTPError {
            if case .status(let code, _) = error, code != 6, code != 7 { throw error }
            cancel()
            throw error
        } catch {
            cancel()
            throw error
        }
    }

    private struct PayloadRequest {
        let type: UInt8
        let body: SFTPWriter
        let expecting: UInt8
        var uploadBytes = 0
        var downloadBytes = 0
    }

    private func payloadResponses(_ requests: [PayloadRequest]) throws -> [Result<SFTPReader, Error>] {
        var positions: [UInt32: Int] = [:]
        var results = [Result<SFTPReader, Error>?](repeating: nil, count: requests.count)
        do {
            for (index, request) in requests.enumerated() {
                try waitUntilResumed()
                if request.uploadBytes > 0 { try acquirePayload(request.uploadBytes, direction: .upload) }
                if request.downloadBytes > 0 { try acquirePayload(request.downloadBytes, direction: .download) }
                sequence &+= 1
                positions[sequence] = index
                var packet = SFTPWriter(); packet.byte(request.type); packet.uint32(sequence); packet.data.append(request.body.data)
                try writePacket(packet.data)
            }
            // 完整收齐窗口再处理回调，暂停、保存检查点或应用层错误不会留下未读响应。
            for _ in requests {
                var response = SFTPReader(try readPacket(), onMalformed: cancel)
                let type = try response.byte(), id = try response.uint32()
                guard let index = positions.removeValue(forKey: id) else { throw SFTPError.message("SFTP 响应序号重复或不匹配。") }
                if type == 101 {
                    let code = try response.uint32(), message = try response.text()
                    if code != 0 {
                        bandwidthLimiter?.refundUnusedReadBytes(requests[index].downloadBytes)
                        if code == 6 || code == 7 { throw SFTPError.status(code, message) }
                        results[index] = .failure(SFTPError.status(code, message)); continue
                    }
                }
                guard type == requests[index].expecting else { throw SFTPError.message("SFTP 返回了意外响应。") }
                if requests[index].downloadBytes > 0 {
                    var copy = response
                    let count = try copy.string().count
                    guard count > 0, count <= requests[index].downloadBytes else { throw SFTPError.message("文件数据长度无效。") }
                    bandwidthLimiter?.refundUnusedReadBytes(requests[index].downloadBytes - count)
                }
                results[index] = .success(response)
            }
        } catch {
            // 协议错误、断线和取消无法保证响应边界，不能在这个通道继续 CLOSE 或新操作。
            cancel()
            throw error
        }
        return results.map { $0! }
    }

    private func acquirePayload(_ count: Int, direction: TransferTrafficDirection) throws {
        try waitUntilResumed()
        try bandwidthLimiter?.acquire(bytes: count, direction: direction, check: { try self.waitUntilResumed() })
    }

    func payloadWindow(_ direction: TransferTrafficDirection) -> Int {
        guard let rate = bandwidthLimiter?.limit(for: direction), rate > 0 else { return requestWindow }
        // 低速时缩短批次，避免等满 16 块额度后才显示第一块进度。
        return Int(min(UInt64(requestWindow), max(1, rate / (4 * 32768))))
    }

    func writePayload(_ chunks: [(offset: UInt64, data: Data)], handle: Data,
                              confirmed: (UInt64, Data) throws -> Void) throws {
        var requests: [PayloadRequest] = []
        for chunk in chunks {
            var body = SFTPWriter(); body.string(handle); body.uint64(chunk.offset); body.string(chunk.data)
            requests.append(PayloadRequest(type: 6, body: body, expecting: 101, uploadBytes: chunk.data.count))
        }
        let responses = try payloadResponses(requests)
        for (index, result) in responses.enumerated() {
            try waitUntilResumed()
            _ = try result.get()
            // 只把从低偏移开始连续确认的 WRITE 交给进度和检查点。
            try confirmed(chunks[index].offset, chunks[index].data)
        }
    }

    @discardableResult
    func readPayload(_ handle: Data, offset start: UInt64 = 0, limit: UInt64? = nil,
                             consume: (UInt64, Data) throws -> Void) throws -> UInt64 {
        var offset = start
        while limit.map({ offset < $0 }) ?? true {
            var offsets: [UInt64] = [], lengths: [Int] = [], data: [Data] = [], ended: [Bool] = []
            for _ in 0..<payloadWindow(.download) {
                let next = offset + UInt64(offsets.count * 32768)
                if let limit, next >= limit { break }
                offsets.append(next); lengths.append(Int(min(32768, limit.map { $0 - next } ?? 32768)))
                data.append(Data()); ended.append(false)
            }
            while true {
                let pending = offsets.indices.filter { !ended[$0] && data[$0].count < lengths[$0] }
                if pending.isEmpty { break }
                let requests = pending.map { index -> PayloadRequest in
                    var body = SFTPWriter(); body.string(handle); body.uint64(offsets[index] + UInt64(data[index].count))
                    body.uint32(UInt32(lengths[index] - data[index].count))
                    return PayloadRequest(type: 5, body: body, expecting: 103, downloadBytes: lengths[index] - data[index].count)
                }
                let responses = try payloadResponses(requests)
                for (index, result) in zip(pending, responses) {
                    do {
                        var reply = try result.get()
                        let part = try reply.string()
                        guard !part.isEmpty, part.count <= lengths[index] - data[index].count else { throw SFTPError.message("文件数据长度无效。") }
                        data[index].append(part)
                    } catch SFTPError.status(1, _) {
                        ended[index] = true
                        if limit != nil { throw SFTPError.message("来源长度已变化，读取在预期长度之前结束。") }
                    }
                }
            }
            var eof = false
            for index in offsets.indices {
                guard !eof || data[index].isEmpty else { throw SFTPError.message("SFTP 在文件结束之后返回了数据。") }
                if !data[index].isEmpty {
                    try waitUntilResumed()
                    try consume(offsets[index], data[index])
                    offset += UInt64(data[index].count)
                }
                eof = eof || ended[index]
            }
            if eof { break }
        }
        return offset
    }

    func uploadPayload(_ source: FileHandle, handle: Data, offset start: UInt64 = 0,
                               confirmed: (UInt64, Data) throws -> Void) throws {
        var offset = start, finished = false
        try source.seek(toOffset: offset)
        while !finished {
            var chunks: [(offset: UInt64, data: Data)] = []
            for _ in 0..<payloadWindow(.upload) {
                try waitUntilResumed()
                let data = try source.read(upToCount: 32768) ?? Data()
                if data.isEmpty { finished = true; break }
                chunks.append((offset, data)); offset += UInt64(data.count)
            }
            if !chunks.isEmpty { try writePayload(chunks, handle: handle, confirmed: confirmed) }
        }
    }

    func performEstimate(_ operation: @escaping () throws -> UInt64?) async throws -> UInt64? {
        try await perform {
            do {
                let result = try operation()
                try self.waitUntilResumed()
                return result
            } catch {
                // 估算不能抢先阻止后续的冲突跳过；只有取消或通道中断必须继续抛出。
                if case SFTPError.status(let code, _) = error, code == 6 || code == 7 { throw error }
                guard !self.isCancelled else { throw error }
                guard self.child?.isRunning == true else { throw error }
                if let output = self.output {
                    // EOF 可能早于进程退出回调，不能把此时的断线误报为未知总量。
                    var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    if poll(&descriptor, 1, 0) > 0, descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                        throw error
                    }
                }
                return nil
            }
        }
    }

    // SFTP 的阻塞读写和等待均留在串行队列；用户选择在独立 Task 中进入 MainActor。
    func waitForDecision(_ conflict: TransferConflict, with resolver: @escaping TransferConflictResolver) throws -> TransferConflictChoice {
        let waiting = ConflictDecisionWait()
        lock.lock()
        if cancelled { lock.unlock(); try checkCancellation() }
        else { conflictWait = waiting; lock.unlock() }
        defer { lock.lock(); conflictWait = nil; lock.unlock() }
        let task = Task.detached {
            do { waiting.finish(.success(try await resolver(conflict))) }
            catch { waiting.finish(.failure(error)) }
        }
        waiting.attach(task)
        let choice = try waiting.wait()
        try checkCancellation()
        return choice
    }

    func readChunk(_ handle: Data, offset: UInt64, count: Int) throws -> Data {
        try acquirePayload(count, direction: .download)
        var body = SFTPWriter(); body.string(handle); body.uint64(offset); body.uint32(UInt32(count))
        var reply: SFTPReader
        do { reply = try request(5, body, expecting: 103) }
        catch SFTPError.status(1, _) { bandwidthLimiter?.refundUnusedReadBytes(count); return Data() }
        catch { bandwidthLimiter?.refundUnusedReadBytes(count); throw error }
        let data = try reply.string()
        guard !data.isEmpty, data.count <= count else { throw reply.malformed("续传数据长度无效。") }
        bandwidthLimiter?.refundUnusedReadBytes(count - data.count)
        return data
    }
}

private final class ConflictDecisionWait: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Result<TransferConflictChoice, Error>?
    private var task: Task<Void, Never>?

    func attach(_ task: Task<Void, Never>) {
        condition.lock()
        self.task = task
        let completed = result != nil
        condition.unlock()
        if completed { task.cancel() }
    }

    func finish(_ result: Result<TransferConflictChoice, Error>) {
        condition.lock()
        if self.result == nil { self.result = result; condition.signal() }
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        if result == nil { result = .failure(SFTPError.message("传输已取消或连接已断开。")); condition.signal() }
        let pending = task
        condition.unlock()
        pending?.cancel()
    }

    func wait() throws -> TransferConflictChoice {
        condition.lock()
        while result == nil { condition.wait() }
        let value = result!
        task = nil
        condition.unlock()
        return try value.get()
    }
}
