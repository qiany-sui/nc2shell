import XCTest
import AppKit
import UniformTypeIdentifiers
import Nc2ShellCore
@testable import Nc2Shell

final class FilePromiseTests: XCTestCase {
    @MainActor
    func testPromisePreservesFilenameAndKeepsItsDelegateAlive() {
        let model = RemoteFilesModel()
        for mode: UInt32 in [0o100600, 0o040700] {
            let file = RemoteFile(name: "中文 空格 #.txt", size: 3, mode: mode)
            let promise: NSFilePromiseProvider = RemoteDownloadPromise(file: file, directory: "/remote", connectionID: model.connectionID, model: model)
            XCTAssertEqual(promise.fileType, mode == 0o040700 ? UTType.folder.identifier : UTType.data.identifier)
            XCTAssertTrue(promise.delegate === promise)
            XCTAssertEqual(promise.delegate?.filePromiseProvider(promise, fileNameForType: promise.fileType), "中文 空格 #.txt")
            XCTAssertFalse(model.isTransferring, "起拖仅发布承诺，不能提前下载")
        }
    }

    @MainActor
    func testDisconnectedModelRejectsPromiseAndCompletesDownloadFailureOnce() {
        let model = RemoteFilesModel(), file = RemoteFile(name: "file", size: 1, mode: 0o100600)
        XCTAssertNil(model.promiseProvider(for: file))
        var calls = 0
        model.download(file, to: URL(fileURLWithPath: "/tmp/not-written"), expectedPath: "/remote", connectionID: model.connectionID, revision: model.locationRevision) { error in
            calls += 1
            XCTAssertNotNil(error)
        }
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testPromiseWithReleasedModelFinishesWithError() async {
        var model: RemoteFilesModel? = RemoteFilesModel()
        let file = RemoteFile(name: "file", size: 1, mode: 0o100600)
        let promise = RemoteDownloadPromise(file: file, directory: "/remote", connectionID: model!.connectionID, model: model!)
        weak let weakModel = model
        model = nil
        XCTAssertNil(weakModel)
        let finished = expectation(description: "已关闭会话的文件承诺必须结束")
        promise.filePromiseProvider(promise, writePromiseTo: URL(fileURLWithPath: "/tmp/not-written")) { error in
            XCTAssertNotNil(error)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 3)
    }

    @MainActor
    func testGroupedPromiseRejectsFirstFulfillmentAfterRefresh() async throws {
        let (session, model, root, _) = try await connected()
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let promises = try model.files.map { try XCTUnwrap(model.promiseProvider(for: $0) as? RemoteDownloadPromise) }
        RemoteDownloadPromise.group(promises)
        let originalFiles = model.files
        model.refresh()
        try await eventually { model.canTransfer }
        XCTAssertEqual(model.files, originalFiles)

        let target = root.appendingPathComponent("finder.txt")
        let error = await fulfill(try XCTUnwrap(promises.first), to: target)
        XCTAssertNotNil(error, "刷新应使尚未兑现的批次失效")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(model.transferItems.isEmpty)
    }

    @MainActor
    func testPromiseDoesNotRegisterRecoveryAfterBrowsingAwayAndBack() async throws {
        let (session, model, root, manager) = try await connected(recovery: true)
        defer { model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root) }
        let file = try XCTUnwrap(model.files.first)
        let promise = try XCTUnwrap(model.promiseProvider(for: file) as? RemoteDownloadPromise)
        model.browse(root.appendingPathComponent("b").path)
        try await eventually { model.canTransfer && model.path.hasSuffix("/b") }
        model.browse(root.appendingPathComponent("a").path)
        try await eventually { model.canTransfer && model.path.hasSuffix("/a") }
        XCTAssertTrue(model.files.contains(file))

        let target = root.appendingPathComponent("finder.txt")
        let error = await fulfill(promise, to: target)
        XCTAssertNotNil(error, "回到同一目录也应重新拖出")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(model.transferItems.isEmpty)
        XCTAssertTrue(try manager.store.load().isEmpty, "拒绝前不能登记 Finder 恢复任务")
    }

    @MainActor
    private func connected(recovery: Bool = false) async throws -> (TerminalSession, RemoteFilesModel, URL, TransferRecoveryManager) {
        guard let path = ProcessInfo.processInfo.environment["NC2SHELL_TEST_FIXTURE"] else { throw XCTSkip("需要隔离 SSH 服务") }
        let fixture = try JSONDecoder().decode(SSHIntegrationTests.Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let root = URL(fileURLWithPath: fixture.directory).appendingPathComponent("promises-\(UUID())")
        for name in ["a", "b"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in ["one.txt", "two.txt"] { try Data(name.utf8).write(to: root.appendingPathComponent("a/\(name)")) }
        let profile = ConnectionProfile(name: "Finder 验收", host: "127.0.0.1", port: fixture.port, username: "key-test", identityFile: fixture.key)
        let session = TerminalSession(profile: profile, directoryBookmarks: makeTestDirectoryBookmarks()) { profile, control in
            ["-F", "/dev/null", "-o", "UserKnownHostsFile=\(fixture.knownHosts)", "-o", "GlobalKnownHostsFile=/dev/null",
             "-o", "StrictHostKeyChecking=yes", "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes"] + (try SSHCommand.arguments(profile: profile, controlPath: control))
        }
        let model = RemoteFilesModel()
        let manager = TransferRecoveryManager(store: TransferRecoveryStore(directoryURL: root.appendingPathComponent("records")))
        if recovery { model.configureRecovery(manager, profile: profile) }
        do {
            session.start()
            try await eventually { session.state == .connected }
            model.connect(profile: profile, controlPath: try XCTUnwrap(session.controlPath), initialDirectory: root.appendingPathComponent("a").path)
            try await eventually { model.canTransfer }
        } catch {
            model.disconnect(); session.disconnect(); try? FileManager.default.removeItem(at: root)
            throw error
        }
        return (session, model, root, manager)
    }

    @MainActor
    private func eventually(_ predicate: () -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ProfileError("等待 Finder 测试连接或目录超时")
    }

    @MainActor
    private func fulfill(_ promise: RemoteDownloadPromise, to url: URL) async -> Error? {
        let finished = expectation(description: "文件承诺兑现必须回调一次")
        finished.assertForOverFulfill = true
        var failure: Error?
        promise.filePromiseProvider(promise, writePromiseTo: url) { error in
            failure = error
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        return failure
    }
}
