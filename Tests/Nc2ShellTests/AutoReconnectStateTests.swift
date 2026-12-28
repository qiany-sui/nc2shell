import XCTest
@testable import Nc2Shell

final class AutoReconnectStateTests: XCTestCase {
    @MainActor
    func testOnlyNormalWaitStatusesProduceSSHExitCodes() {
        XCTAssertEqual(SSHRuntime.normalExitCode(0), 0)
        XCTAssertEqual(SSHRuntime.normalExitCode(256), 1)
        XCTAssertEqual(SSHRuntime.normalExitCode(65024), 254)
        XCTAssertEqual(SSHRuntime.normalExitCode(65280), 255)
        for status: Int32? in [nil, -1, 9, 0x137f, 0xffff, 0x100ff00, 0x80] {
            XCTAssertNil(SSHRuntime.normalExitCode(status))
        }
    }

    func testPreflightRecognizesSupportedDiagnosticFormatsAndStopsOnAmbiguousOutput() throws {
        let settings = """
        user isolated
        hostname fixture.test
        port 22
        controlmaster true
        stricthostkeychecking true
        batchmode yes
        """
        for header in ["OpenSSH_9.9p2, LibreSSL 3.3.6", "debug1: OpenSSH_10.0p1, OpenSSL", "OpenSSH_8.9p1"] {
            let output = "\(header)\r\n\(settings)\n"
            XCTAssertEqual(try SSHReconnectPreflight.validate(output: output), "fixture.test")
            XCTAssertNoThrow(try SSHReconnectPreflight.validate(output: output + "proxycommand none\n"))
            for unsafe in ["hostname 192.0.2.2", "ProxyJump jump.test", "proxycommand\t/usr/bin/false", "proxyjump", "debug2: checking match for 'exec'",
                           "debug3: /config line 3: Match final", "debug1: match found"] {
                XCTAssertThrowsError(try SSHReconnectPreflight.validate(output: output + unsafe))
            }
            XCTAssertThrowsError(try SSHReconnectPreflight.validate(output: output.replacingOccurrences(of: "port 22", with: "port xx")))
            XCTAssertThrowsError(try SSHReconnectPreflight.validate(output: output.replacingOccurrences(of: "stricthostkeychecking true", with: "stricthostkeychecking ask")))
        }
        for output in ["OpenSSH_9.9p2\nhostname fixture.test\n", settings, "unknown\n\(settings)", "OpenSSH_99.0p1\n\(settings)"] {
            XCTAssertThrowsError(try SSHReconnectPreflight.validate(output: output))
        }
    }
}
