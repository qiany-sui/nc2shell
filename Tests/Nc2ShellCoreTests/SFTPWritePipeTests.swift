import XCTest
import Darwin
@testable import Nc2ShellCore

final class SFTPWritePipeTests: XCTestCase {
    func testStalledPipeTimesOutAndClosedReaderDoesNotTerminateProcess() throws {
        let pipe = Pipe()
        let writer = try SFTPWritePipe(pipe.fileHandleForWriting)
        let data = Data(repeating: 7, count: 1_048_576)
        XCTAssertThrowsError(try writer.write(data, deadline: .now + .milliseconds(80), checkCancellation: {})) {
            XCTAssertTrue($0.localizedDescription.contains("超时"), $0.localizedDescription)
        }
        try pipe.fileHandleForReading.close()
        XCTAssertThrowsError(try writer.write(data, deadline: .now + .seconds(1), checkCancellation: {})) {
            XCTAssertFalse($0.localizedDescription.contains("超时"))
        }
    }

    func testCancellationInterruptsBackpressureBeforeDeadline() throws {
        let pipe = Pipe()
        let writer = try SFTPWritePipe(pipe.fileHandleForWriting)
        let transport = SFTPTransport(arguments: [], bandwidthLimiter: nil, requestWindow: 1)
        let stopped = expectation(description: "取消唤醒受阻写入")
        DispatchQueue.global().async {
            defer { stopped.fulfill() }
            do {
                try writer.write(Data(repeating: 0, count: 1_048_576), deadline: .now + .seconds(5),
                                 checkCancellation: transport.checkCancellation)
                XCTFail("停读时不应写完")
            } catch { XCTAssertTrue(error.localizedDescription.contains("取消")) }
        }
        var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&descriptor, 1, 2_000), 1)
        transport.cancel()
        wait(for: [stopped], timeout: 2)
    }

    func testPartialWritesDeliverExactlyOneFrame() throws {
        let pipe = Pipe()
        let writer = try SFTPWritePipe(pipe.fileHandleForWriting)
        let data = Data((0..<262_144).map { UInt8(truncatingIfNeeded: $0) })
        let done = expectation(description: "短写补齐")
        DispatchQueue.global().async {
            defer { done.fulfill() }
            XCTAssertEqual(try? pipe.fileHandleForReading.readToEnd(), data)
        }
        try writer.write(data, deadline: .now + .seconds(5), checkCancellation: {})
        try writer.handle.close()
        wait(for: [done], timeout: 3)
    }
}
