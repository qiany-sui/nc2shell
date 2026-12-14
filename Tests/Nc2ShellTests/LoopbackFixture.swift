import XCTest
import Nc2ShellCore
@testable import Nc2Shell

struct LoopbackFixture: Decodable {
    let port: Int
    let key: String
    let knownHosts: String
    let wrongKnownHosts: String
    let password: String
    let directory: String
    let encryptedKey: String
    let keyPassphrase: String

    func arguments(profile: ConnectionProfile, controlPath: String) throws -> [String] {
        ["-F", "/dev/null", "-o", "UserKnownHostsFile=\(knownHosts)", "-o", "GlobalKnownHostsFile=/dev/null",
         "-o", "StrictHostKeyChecking=yes", "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes"] +
            (try SSHCommand.arguments(profile: profile, controlPath: controlPath))
    }

    func profile(_ name: String) -> ConnectionProfile {
        ConnectionProfile(name: name, host: "127.0.0.1", port: port, username: "key-test", identityFile: key)
    }
}

extension XCTestCase {
    func loopbackFixture() throws -> LoopbackFixture {
        guard let path = ProcessInfo.processInfo.environment["NC2SHELL_TEST_FIXTURE"] else {
            throw XCTSkip("运行 scripts/integration-smoke.py 才会启用隔离 SSH 联调")
        }
        return try JSONDecoder().decode(LoopbackFixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    @MainActor
    func connectedSFTP() async throws -> (TerminalSession, SFTPClient, URL) {
        let fixture = try loopbackFixture()
        let profile = fixture.profile("隔离 SFTP")
        let session = TerminalSession(profile: profile, environment: makeTestEnvironment(),
                                      argumentBuilder: fixture.arguments)
        session.start()
        do {
            try await eventually { session.state == .connected || session.state == .failed }
            guard session.state == .connected else { throw ProfileError("隔离 SSH 登录失败") }
            let client = try SFTPClient(profile: profile, controlPath: XCTUnwrap(session.controlPath))
            let root = URL(fileURLWithPath: fixture.directory).appendingPathComponent("sftp-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            return (session, client, root)
        } catch {
            session.disconnect()
            throw error
        }
    }

    @MainActor
    func connectedQueue(serial: Bool = false, present: @escaping TransferConflictPrompt.Presenter = { _, _, reply in
        reply(.skip, false); return {}
    }) async throws -> (TerminalSession, RemoteFilesModel, URL) {
        let fixture = try loopbackFixture(), profile = fixture.profile("传输队列")
        let environment = makeTestEnvironment(serial: serial)
        let session = TerminalSession(profile: profile, environment: environment, argumentBuilder: fixture.arguments)
        let model = RemoteFilesModel(environment: environment, conflictPresenter: present)
        let root = URL(fileURLWithPath: fixture.directory).appendingPathComponent("queue-\(UUID())")
        do {
            for name in ["remote", "local", "next", "download"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            session.start()
            try await eventually { session.state == .connected }
            model.connect(profile: profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("remote").path)
            try await eventually { model.canTransfer }
            return (session, model, root)
        } catch {
            model.disconnect()
            session.disconnect()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    @MainActor
    func eventually(timeout: TimeInterval = 15, message: @autoclosure () -> String = "等待隔离测试条件超时",
                    file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                let reason = message()
                XCTFail(reason, file: file, line: line)
                throw ProfileError(reason)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
