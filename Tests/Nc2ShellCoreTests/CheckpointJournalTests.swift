import XCTest
import Darwin
import CryptoKit
@testable import Nc2ShellCore

final class CheckpointJournalTests: XCTestCase {
    private func fixture() throws -> (TransferRecoveryStore, RecoverableTransfer) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("journal-\(UUID())")
        addTeardownBlock { if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) } }
        let task = RecoverableTransfer(account: .init(profile: .init(name: "test", host: "example.test")), name: "job",
                                       direction: .upload, roots: [.init(localPath: "/local/file", remotePath: "/remote/file")])
        let store = TransferRecoveryStore(directoryURL: root)
        try store.register(task)
        return (store, task)
    }

    private func manifest(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testNewTasksUseIsolatedDirectoryAndRejectLegacySubstitution() throws {
        let (store, task) = try fixture()
        let url = store.checkpointURL(for: task.id)
        XCTAssertEqual(url.path, store.directoryURL.appendingPathComponent("v4/\(task.id.uuidString)/checkpoint.json").path)
        XCTAssertEqual(try manifest(url)["version"] as? Int, 4)
        XCTAssertEqual(try store.load(), [task])
        let replacement = Data(#"{"version":1,"roots":{},"records":{}}"#.utf8)
        try replacement.write(to: url, options: .atomic)
        XCTAssertThrowsError(try store.checkpoint(for: task))
        XCTAssertEqual(try Data(contentsOf: url), replacement)
    }

    func testExistingV1ThroughV3StayInPlaceAlongsideJournalTasks() throws {
        let (store, current) = try fixture()
        for version in 1...3 {
            let id = UUID()
            let directory = store.directoryURL.appendingPathComponent(id.uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let descriptor = directory.appendingPathComponent("task.json")
            var task = try manifest(store.checkpointURL(for: current.id).deletingLastPathComponent().appendingPathComponent("task.json"))
            task["id"] = id.uuidString
            task["checkpointFormat"] = nil
            task["requiresCheckpoint"] = nil
            task["attributes"] = nil
            var contents: [String: Any] = ["version": version, "records": [:], "roots": [:]]
            if version == 2 {
                task["cleanupStartedAt"] = 500
                contents["cleanupPlan"] = ["taskID": id.uuidString, "items": []]
            }
            if version == 3 {
                let attributes = ["preservePermissions": true, "preserveModificationTime": false]
                task["attributes"] = attributes
                contents["attributes"] = attributes
            }
            try JSONSerialization.data(withJSONObject: task).write(to: descriptor)
            let file = directory.appendingPathComponent("checkpoint.json")
            try JSONSerialization.data(withJSONObject: contents).write(to: file)
            let legacy = try XCTUnwrap(store.load(id: id))
            let checkpoint = try store.checkpoint(for: legacy)
            XCTAssertEqual(checkpoint.attributes.isEnabled, version == 3)
            XCTAssertEqual(checkpoint.cleanupPlan?.taskID, version == 2 ? id : nil)
            if version != 2 {
                try checkpoint.bindRoots(for: legacy, localPaths: ["/local/file"])
            }
            try store.save(legacy)
            XCTAssertNil(try manifest(descriptor)["checkpointFormat"])
            XCTAssertEqual(try manifest(file)["version"] as? Int, version)
            XCTAssertNoThrow(try store.checkpoint(for: legacy))
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.directoryURL.appendingPathComponent("v4/\(id)").path))
        }
        XCTAssertEqual(try store.load().count, 4)
    }

    func testDuplicateIDAcrossVersionsCannotBeClaimedOverwrittenOrRemoved() throws {
        let (store, task) = try fixture()
        let file = store.checkpointURL(for: task.id)
        let old = store.directoryURL.appendingPathComponent(task.id.uuidString)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        var json = try manifest(file.deletingLastPathComponent().appendingPathComponent("task.json"))
        json.removeValue(forKey: "checkpointFormat")
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: old.appendingPathComponent("task.json"))
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.load(id: task.id))
        XCTAssertThrowsError(try store.checkpoint(for: task))
        XCTAssertThrowsError(try store.save(task))
        XCTAssertThrowsError(try store.remove(task.id))
        XCTAssertThrowsError(try store.orphanedMetadata())
        XCTAssertEqual(try Data(contentsOf: old.appendingPathComponent("task.json")), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testUnknownFormatAndMissingRequiredMarkerAreIsolated() throws {
        let (store, task) = try fixture()
        let file = store.checkpointURL(for: task.id).deletingLastPathComponent().appendingPathComponent("task.json")
        let original = try manifest(file)
        for key in ["checkpointFormat", "requiresCheckpoint"] {
            var json = original
            json.removeValue(forKey: key)
            try JSONSerialization.data(withJSONObject: json).write(to: file)
            XCTAssertThrowsError(try store.load())
            XCTAssertNotNil(try store.loadCatalog().issues[task.id])
        }
        var unknown = original
        unknown["checkpointFormat"] = 5
        try JSONSerialization.data(withJSONObject: unknown).write(to: file)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.register(task))
    }

    private func populated() throws -> (TransferRecoveryStore, RecoverableTransfer, TransferCheckpoint, URL) {
        let (store, task) = try fixture()
        let cp = try store.checkpoint(for: task)
        try cp.bindRoots(for: task, localPaths: ["/local/file"])
        try cp.begin(); defer { cp.end() }
        let key = TransferCheckpoint.key(upload: true, source: "/local/file", requested: "/remote/file")
        var record = TransferCheckpoint.Record(id: cp.identifier(for: key), source: "/local/file", requested: "/remote/file",
                                              upload: true, canKeepBoth: true, sourceSnapshot: .init(directory: false, size: 131072, modified: 1),
                                              target: "/remote/file", choice: .new)
        try cp.save(record, key: key)
        record.phase = .copying
        try cp.save(record, key: key)
        record.offset = 32768
        record.prefixDigest = String(repeating: "a", count: 64)
        try cp.save(record, key: key)
        let generation = try XCTUnwrap(manifest(cp.fileURL)["generation"] as? String)
        let log = cp.fileURL.deletingLastPathComponent().appendingPathComponent("checkpoint-\(generation).log")
        return (store, task, cp, log)
    }

    func testCommittedBytesMustMatchEvenWithTheSameSizeAndDate() throws {
        let (store, task, cp, log) = try populated()
        try cp.begin(); defer { cp.end() }
        let saved = try Data(contentsOf: cp.fileURL)
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: log.path)[.modificationDate] as? Date)
        var bytes = try Data(contentsOf: log)
        bytes[0] ^= 1
        let handle = try FileHandle(forWritingTo: log)
        try handle.write(contentsOf: bytes)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: log.path)
        XCTAssertThrowsError(try cp.markCleanupStarted(.init(taskID: task.id, items: [])))
        XCTAssertThrowsError(try store.checkpoint(for: task))
        XCTAssertEqual(try Data(contentsOf: cp.fileURL), saved)
        XCTAssertEqual(try Data(contentsOf: log), bytes)
    }

    func testMissingTruncatedReorderedOrLinkedJournalCannotRestart() throws {
        for variant in ["missing", "short", "reordered", "link", "hardlink", "sequence", "tail", "length", "generation"] {
            let (store, task, cp, log) = try populated()
            let bytes = try Data(contentsOf: log)
            var json = try manifest(cp.fileURL)
            switch variant {
            case "missing": try FileManager.default.removeItem(at: log)
            case "short": try bytes.dropLast().write(to: log)
            case "reordered":
                var parts = bytes.split(separator: 10).map { Data($0) }
                parts.swapAt(1, 2)
                try (Data(parts.joined(separator: Data([10]))) + Data([10])).write(to: log)
            case "link", "hardlink":
                let other = log.appendingPathExtension("original")
                try FileManager.default.moveItem(at: log, to: other)
                if variant == "link" { try FileManager.default.createSymbolicLink(at: log, withDestinationURL: other) }
                else { try FileManager.default.linkItem(at: other, to: log) }
            default:
                if variant == "sequence" { json["sequence"] = Int.max }
                if variant == "tail" { json["tail"] = "" }
                if variant == "length" { json["length"] = 0 }
                if variant == "generation" { json["generation"] = UUID().uuidString }
                try JSONSerialization.data(withJSONObject: json).write(to: cp.fileURL)
            }
            let before = try Data(contentsOf: cp.fileURL)
            XCTAssertThrowsError(try store.checkpoint(for: task), variant)
            XCTAssertEqual(try Data(contentsOf: cp.fileURL), before)
        }
    }

    func testAppendNearLimitCannotMakePreviousManifestUnreadable() throws {
        let (store, task) = try fixture()
        let checkpoint = try store.checkpoint(for: task)
        let first = "/" + String(repeating: "a", count: 640)
        try checkpoint.begin()
        try checkpoint.bindRoot(source: first, requested: "/a", upload: true, resolvedSource: first, resolvedTarget: "/a")
        checkpoint.end()
        let file = checkpoint.fileURL
        var head = try JSONDecoder().decode(TransferCheckpoint.Journal.Manifest.self, from: Data(contentsOf: file))
        let log = TransferCheckpoint.Journal.logURL(for: file, generation: head.generation)
        // 用合法 JSON 空白扩大初始快照。旧清单内含尾记录，新清单较小，追加后两者的预算不同。
        do {
            var bytes = Data(repeating: 32, count: CheckpointFile.limit - 4_600 - head.length)
            bytes.append(try Data(contentsOf: log))
            head.length = bytes.count
            var digest = SHA256()
            digest.update(data: bytes)
            digest.update(data: Data("\(head.length):".utf8))
            digest.update(data: head.tail)
            head.digest = Data(digest.finalize())
            try bytes.write(to: log)
            try JSONEncoder().encode(head).write(to: file, options: .atomic)
        }
        let before = try Data(contentsOf: file)
        let current = try store.checkpoint(for: task)
        try current.begin(); defer { current.end() }
        let next = "/" + String(repeating: "b", count: 1_200)
        try current.bindRoot(source: next, requested: "/b", upload: true, resolvedSource: next, resolvedTarget: "/b")
        // 同代追加时还原发布前的清单，检验中断后的可读性；换代则旧日志未被追加。
        if try manifest(file)["generation"] as? String == head.generation.uuidString {
            try before.write(to: file, options: .atomic)
            XCTAssertNoThrow(try store.checkpoint(for: task))
            XCTFail("新日志若超过旧清单的预算，发布前就应该换代")
        }
        XCTAssertNoThrow(try store.checkpoint(for: task))
    }

    func testUncommittedTailIsNotAppliedOrDeletedOnNextCommit() throws {
        let (store, task, cp, log) = try populated()
        let oldGeneration = try XCTUnwrap(manifest(cp.fileURL)["generation"] as? String)
        let original = try Data(contentsOf: log)
        let half = Data(#"{"sequence":3,"change":{"cleanup":"#.utf8)
        try (original + half).write(to: log)
        let reopened = try store.checkpoint(for: task)
        XCTAssertEqual(reopened.records.first?.offset, 32768)
        XCTAssertNil(reopened.cleanupPlan)
        try reopened.begin(); defer { reopened.end() }
        var record = try XCTUnwrap(reopened.records.first)
        record.offset = 65536
        record.prefixDigest = String(repeating: "b", count: 64)
        let key = TransferCheckpoint.key(upload: true, source: record.source, requested: record.requested)
        try reopened.save(record, key: key)
        XCTAssertEqual(try store.checkpoint(for: task).records.first?.offset, 65536)
        XCTAssertEqual(reopened.retainedLog?.path, log.path)
        XCTAssertEqual(try Data(contentsOf: log), original + half)
        XCTAssertNotEqual(try manifest(cp.fileURL)["generation"] as? String, oldGeneration)
    }

    func testOrphanRemovalChecksEveryFileAndKeepsUnrelatedOnes() throws {
        let (store, task, cp, log) = try populated()
        try store.remove(task.id)
        let bytes = try Data(contentsOf: log)
        let unknown = log.deletingLastPathComponent().appendingPathComponent("checkpoint-\(UUID()).log")
        try bytes.write(to: unknown)
        let item = try XCTUnwrap(store.orphanedMetadata().first)
        XCTAssertEqual(item.bytes, UInt64(try Data(contentsOf: cp.fileURL).count + bytes.count))
        XCTAssertEqual(item.details.map(\.path), [cp.fileURL.path, log.path])
        XCTAssertEqual(item.details.last?.digest, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(item.details.last?.bytes, bytes.count)
        try bytes.dropLast().write(to: log)
        XCTAssertThrowsError(try store.removeOrphanedMetadata(expected: item))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cp.fileURL.path))
        try bytes.write(to: log)
        try store.removeOrphanedMetadata(expected: XCTUnwrap(store.orphanedMetadata().first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cp.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: unknown), bytes)
    }

    func testReplacedManifestAndInvalidProgressDoNotAppendOrChangeState() throws {
        let (store, task, cp, log) = try populated()
        try cp.begin(); defer { cp.end() }
        let head = try Data(contentsOf: cp.fileURL)
        let original = try Data(contentsOf: log)
        var record = try XCTUnwrap(cp.records.first)
        let key = TransferCheckpoint.key(upload: true, source: record.source, requested: record.requested)
        record.offset = 1
        XCTAssertThrowsError(try cp.save(record, key: key))
        XCTAssertEqual(cp.records.first?.offset, 32768)
        XCTAssertEqual(try Data(contentsOf: cp.fileURL), head)
        try (head + Data([32])).write(to: cp.fileURL, options: .atomic)
        XCTAssertThrowsError(try cp.markCleanupStarted(.init(taskID: task.id, items: [])))
        XCTAssertEqual(try Data(contentsOf: log), original)
        XCTAssertEqual(try store.checkpoint(for: task).records.first?.offset, 32768)
    }

    func testCompactionReopensEveryRecordAndRetiresOnlyTheVerifiedGeneration() throws {
        let (store, task) = try fixture()
        let cp = try store.checkpoint(for: task)
        try cp.begin(); defer { cp.end() }
        let generation = try XCTUnwrap(manifest(cp.fileURL)["generation"] as? String)
        let directory = cp.fileURL.deletingLastPathComponent()
        let other = directory.appendingPathComponent("checkpoint-\(UUID()).log")
        let unrelated = Data("unpublished".utf8)
        try unrelated.write(to: other)
        let children = Dictionary(uniqueKeysWithValues: (0..<160).map {
            ("item-\($0)", TransferCheckpoint.Snapshot(directory: false, size: 6, modified: 100, digest: String(repeating: "a", count: 64)))
        })
        for i in 0..<17 {
            let source = "/local/dir-\(i)", target = "/remote/dir-\(i)"
            let key = TransferCheckpoint.key(upload: true, source: source, requested: target)
            let record = TransferCheckpoint.Record(id: cp.identifier(for: key), source: source, requested: target, upload: true,
                canKeepBoth: true, sourceSnapshot: .init(directory: true, children: children), target: target, choice: .new)
            try cp.save(record, key: key)
        }
        XCTAssertNotEqual(try manifest(cp.fileURL)["generation"] as? String, generation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("checkpoint-\(generation).log").path))
        XCTAssertEqual(try Data(contentsOf: other), unrelated)
        let reopened = try store.checkpoint(for: task)
        XCTAssertEqual(Set(reopened.records.map(\.id)), Set(cp.records.map(\.id)))
        XCTAssertTrue(reopened.records.allSatisfy { $0.sourceSnapshot.children == children })
    }

    func testRepeatedCompactionAndReopenPreserveAllConfirmedEntriesAndLocks() throws {
        let (store, sample) = try fixture()
        let roots = (0..<640).map { RecoverableTransfer.Root(localPath: "/local/data/entry-\($0)", remotePath: "/remote/entry-\($0)") }
        let task = RecoverableTransfer(account: sample.account, name: "轮换", direction: .upload, roots: roots)
        try store.register(task)
        var checkpoint = try store.checkpoint(for: task)
        try checkpoint.bindRoots(for: task, localPaths: roots.map(\.localPath))
        let folder = checkpoint.fileURL.deletingLastPathComponent()
        func lockIDs() throws -> [ino_t] {
            try ["metadata.lock", "checkpoint.json.lock"].map {
                try XCTUnwrap(CheckpointFile.Revision.named(folder.appendingPathComponent($0))).inode
            }
        }
        let locks = try lockIDs()
        let snapshot = TransferCheckpoint.Snapshot(directory: false, size: 32768, modified: 1, digest: String(repeating: "f", count: 64))
        var generations = Set<String>()
        for index in stride(from: 0, to: roots.count, by: 32) {
            try checkpoint.begin()
            do {
                defer { checkpoint.end() }
                for root in roots[index..<(index + 32)] {
                    let key = TransferCheckpoint.key(upload: true, source: root.localPath, requested: root.remotePath)
                    var record = TransferCheckpoint.Record(id: checkpoint.identifier(for: key), source: root.localPath, requested: root.remotePath,
                                                           upload: true, canKeepBoth: true, sourceSnapshot: snapshot, target: root.remotePath, choice: .new)
                    try checkpoint.save(record, key: key)
                    record.phase = .copying
                    try checkpoint.save(record, key: key)
                    record.offset = 32768
                    record.prefixDigest = snapshot.digest
                    try checkpoint.save(record, key: key)
                    record.phase = .installing
                    try checkpoint.save(record, key: key)
                    record.phase = .complete
                    record.result = snapshot
                    record.bytes = 32768
                    try checkpoint.save(record, key: key)
                }
            }
            generations.insert(try XCTUnwrap(manifest(checkpoint.fileURL)["generation"] as? String))
            checkpoint = try store.checkpoint(for: task)
            XCTAssertEqual(checkpoint.records.count, index + 32)
            XCTAssertTrue(checkpoint.records.allSatisfy { $0.phase == .complete && $0.bytes == 32768 && $0.offset == 32768 })
        }
        XCTAssertGreaterThanOrEqual(generations.count, 3)
        XCTAssertEqual(try checkpoint.cleanupRoots(for: task).count, roots.count)
        try store.remove(task.id)
        try store.removeOrphanedMetadata(expected: XCTUnwrap(store.orphanedMetadata().first))
        XCTAssertEqual(try lockIDs(), locks)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["checkpoint.json.lock", "metadata.lock"])
    }

    func testOldCheckpointCannotAdoptV4AndV4RootCannotBeALink() throws {
        let (store, task) = try fixture()
        let url = store.checkpointURL(for: task)
        let oldDir = store.directoryURL.appendingPathComponent("old/\(task.id)")
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        let file = oldDir.appendingPathComponent("checkpoint.json")
        try TransferCheckpoint.prepare(fileURL: file, attributes: .init())
        let legacy = try TransferCheckpoint(fileURL: file)
        try Data(contentsOf: url).write(to: file, options: .atomic)
        XCTAssertThrowsError(try legacy.begin())
        XCTAssertThrowsError(try TransferCheckpoint(fileURL: file))
        let folder = store.directoryURL.appendingPathComponent("v4")
        let moved = folder.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.remove(task.id))
        XCTAssertThrowsError(try store.orphanedMetadata())
        XCTAssertThrowsError(try store.checkpoint(for: task))
        XCTAssertThrowsError(try store.save(task))
    }

    func testInvalidOrphanManifestDoesNotAuthorizeRemovingTheGroup() throws {
        let (store, task, cp, log) = try populated()
        try store.remove(task.id)
        let content = try Data(contentsOf: log)
        let candidate = try XCTUnwrap(store.orphanedMetadata().first)
        let broken = Data("broken".utf8)
        try broken.write(to: cp.fileURL, options: .atomic)
        XCTAssertThrowsError(try store.orphanedMetadata())
        XCTAssertThrowsError(try store.removeOrphanedMetadata(expected: candidate))
        XCTAssertEqual(try Data(contentsOf: cp.fileURL), broken)
        XCTAssertEqual(try Data(contentsOf: log), content)
    }

    func testOrphanCatalogIsolatesDamagedOrUncommittedLogButRejectsLink() throws {
        let (store, task, cp, log) = try populated()
        try store.remove(task.id)
        let original = try Data(contentsOf: log)
        let candidate = try XCTUnwrap(store.orphanedMetadata().first)
        for bytes in [Data("broken".utf8), original + Data("unconfirmed".utf8)] {
            try bytes.write(to: log, options: .atomic)
            let preview = try store.orphanedCatalog()
            XCTAssertEqual(preview.issues.map(\.id), [task.id])
            XCTAssertTrue(preview.candidates.isEmpty)
            XCTAssertThrowsError(try store.orphanedMetadata())
            XCTAssertThrowsError(try store.removeOrphanedMetadata(expected: candidate))
            XCTAssertEqual(try Data(contentsOf: log), bytes)
            XCTAssertTrue(FileManager.default.fileExists(atPath: cp.fileURL.path))
        }
        let other = log.appendingPathExtension("copy")
        try FileManager.default.moveItem(at: log, to: other)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: other)
        XCTAssertThrowsError(try store.orphanedCatalog())
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testManifestChangedDuringDescriptorRemovalPreservesItsOriginalLog() throws {
        let (store, task) = try fixture()
        let cp = try store.checkpoint(for: task)
        try cp.bindRoots(for: task, localPaths: ["/local/file"])
        let another = RecoverableTransfer(account: task.account, name: "other", direction: task.direction, roots: task.roots)
        XCTAssertThrowsError(try cp.cleanupRoots(for: another))
        XCTAssertThrowsError(try cp.bindRoots(for: another, localPaths: ["/local/file"]))
        let marked = try store.markCleanupStarted(task.id, expected: task)
        try cp.begin()
        try cp.markCleanupStarted(.init(taskID: task.id, items: []))
        cp.end()
        let generation = try XCTUnwrap(manifest(cp.fileURL)["generation"] as? String)
        let log = cp.fileURL.deletingLastPathComponent().appendingPathComponent("checkpoint-\(generation).log")
        let bytes = try Data(contentsOf: log)
        let replacement = Data("external".utf8)
        let changing = TransferRecoveryStore(directoryURL: store.directoryURL) { url in
            try FileManager.default.removeItem(at: url)
            if url.lastPathComponent == "task.json" { try replacement.write(to: cp.fileURL, options: .atomic) }
        }
        XCTAssertThrowsError(try changing.removeCompletedCleanup(task.id, expected: marked, completed: cp)) {
            XCTAssertTrue($0 is TransferRecoveryStore.CheckpointRetained)
        }
        XCTAssertTrue(try store.load().isEmpty)
        XCTAssertEqual(try Data(contentsOf: log), bytes)
        XCTAssertEqual(try Data(contentsOf: cp.fileURL), replacement)
    }
}
