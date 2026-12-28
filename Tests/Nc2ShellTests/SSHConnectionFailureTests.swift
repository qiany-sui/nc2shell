import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class SSHConnectionFailureTests: XCTestCase {
    private let profile = ConnectionProfile(name: "测试", host: "192.0.2.1", port: 2222)

    func testOnlyMatchingConnectErrorsQualifyForPathCheck() throws {
        let cases: [(String, SSHConnectionFailure, Bool)] = [
            ("No route to host", .unreachable, true), ("Network is unreachable", .unreachable, true),
            ("Host is down", .unreachable, true), ("Permission denied", .restricted, true),
            ("Operation not permitted", .restricted, true), ("Connection refused", .refused, false),
            ("Connection timed out", .timeout, false), ("Operation timed out", .timeout, false)
        ]
        for (reason, issue, checkPath) in cases {
            var diagnostic = SSHStartupDiagnostic()
            diagnostic.append(Array((String(repeating: "x", count: 4096) + "\r\nssh: connect to ho").utf8)[...])
            diagnostic.append(Array("st 192.0.2.1 port 2222: \(reason)\r\n".utf8)[...])
            let result = try XCTUnwrap(diagnostic.failure(for: profile))
            XCTAssertEqual(result.issue, issue)
            XCTAssertEqual(result.checkPath, checkPath)
            XCTAssertFalse(result.issue.message.contains("本地网络"))
        }
        for target in ["192.0.2.2 port 2222", "192.0.2.1 port 22"] {
            var diagnostic = SSHStartupDiagnostic()
            diagnostic.append(Array("ssh: connect to host \(target): No route to host\r\n".utf8)[...])
            XCTAssertEqual(diagnostic.failure(for: profile)?.checkPath, false)
        }
    }

    func testOnlyFinalOpenSSHErrorCounts() {
        let cases: [(String, SSHConnectionFailure?)] = [
            ("fixture@192.0.2.1: Permission denied (publickey,password,keyboard-interactive).", .authentication),
            ("Host key verification failed.", .hostKey),
            ("ssh: Could not resolve hostname example.local: unknown host", .resolution),
            ("Connection timed out during banner exchange", .timeout),
            ("Connection to 192.0.2.1 port 2222 timed out", .timeout),
            ("Permission denied, please try again.", nil), ("Load key \"fixture\": Permission denied", nil),
            ("bind [127.0.0.1]:22: Permission denied", nil), ("Local network prohibited", nil),
            ("channel 3: open failed: connect failed: Connection refused", nil),
            ("ssh: connect to host 192.0.2.1 port 2222: No route to host\r\nother failure", nil)
        ]
        for (line, expected) in cases {
            var diagnostic = SSHStartupDiagnostic()
            diagnostic.append(Array((line + "\r\n").utf8)[...])
            XCTAssertEqual(diagnostic.failure(for: profile)?.issue, expected, line)
        }
    }

    func testNetworkCheckNeverResolvesNamesOrTouchesLoopback() {
        for host in ["alias", "server.local", "127.0.0.1", "::1", "0.0.0.0", "::", "224.0.0.1", "ff02::1"] {
            XCTAssertNil(SSHLocalNetwork.endpoint(host: host, port: 22), host)
        }
        for host in ["192.0.2.1", "2001:db8::1"] {
            XCTAssertNotNil(SSHLocalNetwork.endpoint(host: host, port: 2222))
        }
    }

    @MainActor
    private func isolatedSession(denied: @escaping (String, Int) async -> Bool) -> TerminalSession {
        let profile = ConnectionProfile(name: "隔离诊断", host: "127.0.0.1", autoReconnect: true)
        return TerminalSession(profile: profile, localNetworkDenied: denied, environment: makeTestEnvironment()) { profile, path in
            // 静默退出 255，不接触网络。下面分片送入模拟的本次 SSH 启动错误。
            ["-q", "-F", "/dev/null", "-o", "ProxyCommand=/usr/bin/false", "-o", "IdentityFile=none",
             "-o", "IdentityAgent=none"] + (try SSHCommand.arguments(profile: profile, controlPath: path))
        }
    }

    @MainActor
    func testPermissionGuidanceRequiresSystemEvidenceAndDoesNotSurviveManualRetry() async throws {
        var denied = true
        let session = isolatedSession { _, _ in denied }
        defer { session.disconnect() }
        for expected in [SSHConnectionFailure.localNetworkDenied, .unreachable] {
            session.start()
            session.runtime.dataReceived(slice: Array("ssh: connect to host 127.0.0.1 port 22: ".utf8)[...])
            session.runtime.dataReceived(slice: Array("No route to host\r\n".utf8)[...])
            try await eventually { !session.isRunning }
            XCTAssertEqual(session.state, .failed)
            XCTAssertEqual(session.statusText, expected.message)
            denied = false
        }
        session.start()
        try await eventually { !session.isRunning }
        XCTAssertFalse(session.statusText.contains("不可达"))
        XCTAssertFalse(session.statusText.contains("本地网络"))
    }

    @MainActor
    func testCancellingPendingCheckDoesNotPublishDenial() async throws {
        let (results, reply) = AsyncStream<Bool>.makeStream()
        let started = expectation(description: "开始检查路径")
        let session = isolatedSession { _, _ in
            started.fulfill()
            for await value in results { return value }
            return true
        }
        defer { reply.finish(); session.disconnect() }
        session.start()
        session.runtime.dataReceived(slice: Array("ssh: connect to host 127.0.0.1 port 22: Operation not permitted\r\n".utf8)[...])
        await fulfillment(of: [started], timeout: 5)
        session.disconnect()
        reply.yield(true)
        try await eventually { !session.isRunning }
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.statusText.contains("本地网络"))
    }
}
