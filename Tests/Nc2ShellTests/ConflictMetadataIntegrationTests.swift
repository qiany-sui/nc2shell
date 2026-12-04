import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class ConflictMetadataIntegrationTests: XCTestCase {
    func testExistingConflictInitializerDefaultsToUnknownMetadata() {
        let conflict = TransferConflict(sourcePath: "/source", destinationPath: "/destination",
                                        sourceIsDirectory: false, destinationIsDirectory: false, canKeepBoth: true)
        XCTAssertNil(conflict.sourceSize)
        XCTAssertNil(conflict.destinationSize)
        XCTAssertNil(conflict.sourceModifiedTime)
        XCTAssertNil(conflict.destinationModifiedTime)
    }

    @MainActor
    func testUploadAndDownloadReportBothFilesWithAndWithoutCheckpoint() async throws {
        let (session, client, root) = try await connected()
        defer { client.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let local = try writeFile(root, "local/empty.bin", count: 0, time: 1_700_000_012.75)
        let remote = try writeFile(root, "remote/existing.bin", count: 9, time: 1_700_000_101)

        for recovering in [false, true] {
            let uploadCheckpoint = recovering ? try TransferCheckpoint(fileURL: root.appendingPathComponent("upload.json")) : nil
            let upload = try await client.upload(local: local, remote: remote.path, resolveConflict: skip(
                source: local, destination: remote, sourceSize: 0, destinationSize: 9,
                sourceTime: 1_700_000_012, destinationTime: 1_700_000_101), checkpoint: uploadCheckpoint)
            XCTAssertEqual(upload.skippedCount, 1)
            XCTAssertEqual(upload.bytes, 0)

            let downloadCheckpoint = recovering ? try TransferCheckpoint(fileURL: root.appendingPathComponent("download.json")) : nil
            let download = try await client.download(remote: remote.path, local: local, resolveConflict: skip(
                source: remote, destination: local, sourceSize: 9, destinationSize: 0,
                sourceTime: 1_700_000_101, destinationTime: 1_700_000_012), checkpoint: downloadCheckpoint)
            XCTAssertEqual(download.skippedCount, 1)
            XCTAssertEqual(download.bytes, 0)
        }
    }

    @MainActor
    func testRemoteCopyAndMoveReportDistinctSourceAndDestinationAttributes() async throws {
        let (session, client, root) = try await connected()
        defer { client.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = try writeFile(root, "from/report.bin", count: 3, time: 1_700_000_201)
        let destination = try writeFile(root, "to/report.bin", count: 11, time: 1_700_000_309)
        let from = source.deletingLastPathComponent().path, to = destination.deletingLastPathComponent().path
        let listing = try await client.list(path: from)
        let file = try XCTUnwrap(listing.files.first { $0.name == source.lastPathComponent })
        let resolve = skip(source: source, destination: destination, sourceSize: 3, destinationSize: 11,
                           sourceTime: 1_700_000_201, destinationTime: 1_700_000_309)

        let copy = try await client.copy(file, from: from, toDirectory: to, resolveConflict: resolve)
        let move = try await client.move(file, from: from, toDirectory: to, resolveConflict: resolve)

        XCTAssertEqual(copy.skippedCount, 1)
        XCTAssertEqual(move.skippedCount, 1)
        XCTAssertEqual(try Data(contentsOf: source).count, 3)
        XCTAssertEqual(try Data(contentsOf: destination).count, 11)
    }

    @MainActor
    func testUnknownRemoteAttributesStayMissingInBothDirections() async throws {
        let (session, client, root) = try await connected()
        defer { client.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let local = try writeFile(root, "local/known.bin", count: 8, time: 1_700_000_410)
        let remote = try writeFile(root, "remote/unknown.bin", count: 4, time: 1_700_000_520)
        let policy = ["sourceName": "unknown.bin", "unknownSize": true, "unknownTime": true] as [String: Any]
        try JSONSerialization.data(withJSONObject: policy).write(to: root.appendingPathComponent(".nc2-metadata.json"))

        let upload = try await client.upload(local: local, remote: remote.path, resolveConflict: skip(
            source: local, destination: remote, sourceSize: 8, destinationSize: nil,
            sourceTime: 1_700_000_410, destinationTime: nil))
        let checkpoint = try TransferCheckpoint(fileURL: root.appendingPathComponent("unknown.json"))
        let download = try await client.download(remote: remote.path, local: local, resolveConflict: skip(
            source: remote, destination: local, sourceSize: nil, destinationSize: 8,
            sourceTime: nil, destinationTime: 1_700_000_410), checkpoint: checkpoint)

        XCTAssertEqual(upload.skippedCount, 1)
        XCTAssertEqual(download.skippedCount, 1)
    }

    @MainActor
    func testDirectoryAttributesAreOmittedWithoutHidingTheOtherFilesAttributes() async throws {
        let (session, client, root) = try await connected()
        defer { client.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("local/directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let remote = try writeFile(root, "remote/file.bin", count: 6, time: 1_700_000_622)

        let checkpoint = try TransferCheckpoint(fileURL: root.appendingPathComponent("directory.json"))
        let upload = try await client.upload(local: directory, remote: remote.path, resolveConflict: skip(
            source: directory, destination: remote, sourceSize: nil, destinationSize: 6,
            sourceTime: nil, destinationTime: 1_700_000_622, sourceIsDirectory: true), checkpoint: checkpoint)
        let download = try await client.download(remote: remote.path, local: directory, resolveConflict: skip(
            source: remote, destination: directory, sourceSize: 6, destinationSize: nil,
            sourceTime: 1_700_000_622, destinationTime: nil, destinationIsDirectory: true))

        XCTAssertEqual(upload.skippedCount, 1)
        XCTAssertEqual(download.skippedCount, 1)
    }

    @MainActor
    func testLocalTimesOutsideSFTPRangeStayMissing() async throws {
        let (session, client, root) = try await connected()
        defer { client.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let remote = try writeFile(root, "remote/file.bin", count: 6, time: 1_700_000_733)
        for (name, time) in [("before-epoch", -0.25), ("after-maximum", 4_294_967_296.0)] {
            let local = try writeFile(root, "local/\(name)", count: 2, time: time)
            let upload = try await client.upload(local: local, remote: remote.path, resolveConflict: skip(
                source: local, destination: remote, sourceSize: 2, destinationSize: 6,
                sourceTime: nil, destinationTime: 1_700_000_733))
            XCTAssertEqual(upload.skippedCount, 1)
        }
    }

    @MainActor
    private func connected() async throws -> (TerminalSession, SFTPClient, URL) {
        guard let path = ProcessInfo.processInfo.environment["NC2SHELL_TEST_FIXTURE"] else { throw XCTSkip("需要隔离 SSH 服务") }
        let fixture = try JSONDecoder().decode(SSHIntegrationTests.Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let profile = ConnectionProfile(name: "冲突元数据测试", host: "127.0.0.1", port: fixture.port, username: "key-test", identityFile: fixture.key)
        let session = TerminalSession(profile: profile, directoryBookmarks: makeTestDirectoryBookmarks()) { profile, controlPath in
            ["-F", "/dev/null", "-o", "UserKnownHostsFile=\(fixture.knownHosts)", "-o", "GlobalKnownHostsFile=/dev/null",
             "-o", "StrictHostKeyChecking=yes", "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes"] +
                (try SSHCommand.arguments(profile: profile, controlPath: controlPath))
        }
        session.start()
        do {
            for _ in 0..<150 {
                if session.state == .connected { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard session.state == .connected else { throw SFTPError.message(session.statusText) }
            let client = try SFTPClient(profile: profile, controlPath: XCTUnwrap(session.controlPath))
            let root = URL(fileURLWithPath: fixture.directory).appendingPathComponent("conflict-metadata-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            return (session, client, root)
        } catch {
            session.disconnect()
            throw error
        }
    }

    private func writeFile(_ root: URL, _ name: String, count: Int, time: TimeInterval) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: count).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
        return url
    }

    private func skip(source: URL, destination: URL, sourceSize: UInt64?, destinationSize: UInt64?,
                      sourceTime: UInt32?, destinationTime: UInt32?, sourceIsDirectory: Bool = false,
                      destinationIsDirectory: Bool = false, file: StaticString = #filePath, line: UInt = #line) -> TransferConflictResolver {
        { conflict in
            XCTAssertEqual(conflict.sourcePath, source.path, file: file, line: line)
            XCTAssertEqual(conflict.destinationPath, destination.path, file: file, line: line)
            XCTAssertEqual(conflict.sourceSize, sourceSize, file: file, line: line)
            XCTAssertEqual(conflict.destinationSize, destinationSize, file: file, line: line)
            XCTAssertEqual(conflict.sourceModifiedTime, sourceTime, file: file, line: line)
            XCTAssertEqual(conflict.destinationModifiedTime, destinationTime, file: file, line: line)
            XCTAssertEqual(conflict.sourceIsDirectory, sourceIsDirectory, file: file, line: line)
            XCTAssertEqual(conflict.destinationIsDirectory, destinationIsDirectory, file: file, line: line)
            return .skip
        }
    }
}
