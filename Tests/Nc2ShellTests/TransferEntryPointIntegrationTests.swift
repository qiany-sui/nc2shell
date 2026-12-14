import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class TransferEntryPointIntegrationTests: XCTestCase {
    private enum Entry: CaseIterable { case exclusive, interactive, recoverable }

    private func run(_ entry: Entry, upload: Bool, client: SFTPClient, source: URL, target: URL,
                     choice: TransferConflictChoice = .cancel,
                     progress: @escaping SFTPClient.Progress = { _ in }) async throws {
        if entry == .exclusive {
            if upload { _ = try await client.upload(local: source, remote: target.path, progress: progress) }
            else { try await client.download(remote: source.path, local: target, progress: progress) }
            return
        }
        let checkpoint = entry == .recoverable ? try TransferCheckpoint(fileURL: target.appendingPathExtension("json")) : nil
        let resolve: TransferConflictResolver = { conflict in
            XCTAssertEqual(conflict.sourcePath, source.path)
            XCTAssertEqual(conflict.destinationPath, target.path)
            return choice
        }
        if upload {
            _ = try await client.upload(local: source, remote: target.path, resolveConflict: resolve, checkpoint: checkpoint, progress: progress)
        } else {
            _ = try await client.download(remote: source.path, local: target, resolveConflict: resolve, checkpoint: checkpoint, progress: progress)
        }
    }

    private func checkpointPhase(_ target: URL) throws -> String? {
        let url = target.appendingPathExtension("json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let records = try XCTUnwrap(json["records"] as? [String: [String: Any]])
        return records.values.first?["phase"] as? String
    }

    @MainActor
    func testEntriesPreserveSourcesInstallOnceAndRespectCollisionPolicy() async throws {
        let (session, client, root) = try await connectedSFTP()
        defer { client.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let data = Data(repeating: 72, count: 65_537), old = Data("older".utf8)
        let source = root.appendingPathComponent("source")
        try data.write(to: source)
        for upload in [true, false] {
            for entry in Entry.allCases {
                let target = root.appendingPathComponent("\(entry)-\(upload)")
                try await run(entry, upload: upload, client: client, source: source, target: target)
                XCTAssertEqual(try Data(contentsOf: target), data)
                XCTAssertEqual(try checkpointPhase(target), entry == .recoverable ? "complete" : nil)
                let collision = target.appendingPathExtension("txt")
                try old.write(to: collision)
                if entry == .exclusive {
                    do {
                        try await run(entry, upload: upload, client: client, source: source, target: collision)
                        XCTFail("基础入口禁止替换同名目标")
                    } catch { XCTAssertTrue(error.localizedDescription.contains("存在"), error.localizedDescription) }
                    XCTAssertEqual(try Data(contentsOf: collision), old)
                } else {
                    try await run(entry, upload: upload, client: client, source: source, target: collision, choice: .replace)
                    XCTAssertEqual(try Data(contentsOf: collision), data)
                    let skipped = target.appendingPathExtension("skipped")
                    try old.write(to: skipped)
                    try await run(entry, upload: upload, client: client, source: source, target: skipped, choice: .skip)
                    XCTAssertEqual(try Data(contentsOf: skipped), old)
                    XCTAssertEqual(try checkpointPhase(skipped), entry == .recoverable ? "skipped" : nil)
                    let copy = target.appendingPathExtension("copy")
                    try old.write(to: copy)
                    try await run(entry, upload: upload, client: client, source: source, target: copy, choice: .keepBoth)
                    XCTAssertEqual(try Data(contentsOf: copy), old)
                    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("\(target.lastPathComponent) (2).copy")), data)
                }
                XCTAssertEqual(try Data(contentsOf: source), data)
                XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".nc2shell-") })
            }
        }
    }

    @MainActor
    func testEntriesCancelAtAcknowledgedBlockWithoutInstallingOrLeakingBackups() async throws {
        let (session, initial, root) = try await connectedSFTP()
        defer { initial.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let data = Data(repeating: 11, count: 262_177)
        let source = root.appendingPathComponent("source")
        try data.write(to: source)
        for upload in [true, false] {
            for entry in Entry.allCases {
                let client = try SFTPClient(profile: session.profile, controlPath: XCTUnwrap(session.controlPath))
                defer { client.cancel() }
                let folder = root.appendingPathComponent("\(entry)-\(upload)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let target = folder.appendingPathComponent("target")
                do {
                    try await run(entry, upload: upload, client: client, source: source, target: target) { count in
                        if count >= 32_768 { client.cancel() }
                    }
                    XCTFail("取消后不应安装")
                } catch {
                    if upload { XCTAssertTrue(error.localizedDescription.contains(".nc2shell-upload-"), error.localizedDescription) }
                }
                XCTAssertEqual(try Data(contentsOf: source), data)
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                XCTAssertFalse(names.contains { $0.hasPrefix(".nc2shell-backup-") })
                let staging = names.filter { $0.hasPrefix(".nc2shell-") }
                XCTAssertEqual(staging.count, upload || entry == .recoverable ? 1 : 0)
                XCTAssertEqual(try checkpointPhase(target), entry == .recoverable ? "copying" : nil)
                if !upload, entry == .recoverable, let name = staging.first {
                    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), data.prefix(32_768))
                }
            }
        }
    }

    @MainActor
    func testTransientDownloadCancellationCleansOnlyOwnedChildren() async throws {
        let (session, initial, root) = try await connectedSFTP()
        defer { initial.cancel(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("directory")
        let first = Data("first".utf8), second = Data(repeating: 30, count: 98_304)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try first.write(to: source.appendingPathComponent("a"))
        try second.write(to: source.appendingPathComponent("b"))
        for changed in [false, true] {
            let client = try SFTPClient(profile: session.profile, controlPath: XCTUnwrap(session.controlPath))
            defer { client.cancel() }
            let folder = root.appendingPathComponent("destination-\(changed)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let target = folder.appendingPathComponent("download")
            let external = Data("other".utf8)
            do {
                try await run(.interactive, upload: false, client: client, source: source, target: target) { count in
                    guard count == UInt64(first.count + 32_768) else { return }
                    if changed {
                        do {
                            let paths = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                            let completed = try XCTUnwrap(paths.first).appendingPathComponent("a")
                            XCTAssertEqual(try Data(contentsOf: completed), first)
                            try external.write(to: completed)
                        } catch { XCTFail(error.localizedDescription) }
                    }
                    client.cancel()
                }
                XCTFail("取消后不应安装")
            } catch {
                if changed { XCTAssertTrue(error.localizedDescription.contains(".nc2shell-"), error.localizedDescription) }
            }
            let paths = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(paths.count, changed ? 1 : 0)
            if changed {
                let retained = try XCTUnwrap(paths.first)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: retained.path), ["a"])
                XCTAssertEqual(try Data(contentsOf: retained.appendingPathComponent("a")), external)
            }
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("a")), first)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("b")), second)
        }
    }
}
