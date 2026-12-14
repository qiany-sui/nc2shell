import XCTest
import Darwin
@testable import Nc2ShellCore

final class TransferCheckpointTests: XCTestCase {
    private func checkpointURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("checkpoint.json")
    }

    func testCheckpointRejectsFIFOWithoutWaitingForWriter() throws {
        let fifo = try checkpointURL()
        guard mkfifo(fifo.path, 0o600) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            do {
                _ = try TransferCheckpoint(fileURL: fifo)
                XCTFail("FIFO 不能作为检查点读取")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("普通文件"))
            }
        }
        if finished.wait(timeout: .now() + 1) == .timedOut {
            XCTFail("无写端的 FIFO 不应阻塞检查点读取")
            // 旧实现会阻塞在 open，打开写端让测试线程退出。
            let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
            defer { if writer >= 0 { close(writer) } }
            XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
        }
    }

    func testReplacedTransferFileDoesNotBlockOnFIFOAfterMetadataCheck() throws {
        let transport = SFTPTransport(arguments: [], bandwidthLimiter: nil, requestWindow: 1)
        let storage = TransferStorage(remoteFS: .init(transport: transport))
        let url = try checkpointURL()
        try Data("regular".utf8).write(to: url)
        XCTAssertNotNil(try storage.metadata(url.path, remote: false))
        try FileManager.default.removeItem(at: url)
        guard mkfifo(url.path, 0o600) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        for writing in [false, true] {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { done.signal() }
                do {
                    let handle = try storage.open(url.path, remote: false, writing: writing)
                    try? storage.close(handle)
                    XCTFail("替换后的 FIFO 不能作为普通传输文件")
                } catch {}
            }
            if done.wait(timeout: .now() + 1) == .timedOut {
                XCTFail("检查后的路径可能已变化，打开时不应等待另一端")
                let peer = open(url.path, (writing ? O_RDONLY : O_WRONLY) | O_NONBLOCK)
                defer { if peer >= 0 { close(peer) } }
                XCTAssertEqual(done.wait(timeout: .now() + 1), .success)
            }
        }
    }

    func testCheckpointReadsValidRegularFileAndPreservesMalformedData() throws {
        let url = try checkpointURL()
        try Data(#"{"version":1,"records":{},"roots":{}}"#.utf8).write(to: url)
        XCTAssertTrue(try TransferCheckpoint(fileURL: url).records.isEmpty)

        let malformed = Data("{".utf8)
        try malformed.write(to: url)
        XCTAssertThrowsError(try TransferCheckpoint(fileURL: url))
        XCTAssertEqual(try Data(contentsOf: url), malformed)
    }

    func testMissingCheckpointAfterInitialReadCannotRestartAsEmpty() throws {
        let url = try checkpointURL()
        try Data(#"{"version":1,"records":{},"roots":{}}"#.utf8).write(to: url)
        let checkpoint = try TransferCheckpoint(fileURL: url)
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try checkpoint.begin())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCheckpointDoesNotFollowSymbolicLinkToValidFile() throws {
        let url = try checkpointURL()
        let valid = url.deletingLastPathComponent().appendingPathComponent("valid.json")
        try Data(#"{"version":1,"records":{},"roots":{}}"#.utf8).write(to: valid)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: valid)
        XCTAssertThrowsError(try TransferCheckpoint(fileURL: url))
    }
}
