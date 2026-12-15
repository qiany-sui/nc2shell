import XCTest
import Nc2ShellCore
@testable import Nc2Shell

final class WorkspaceInteractionTests: XCTestCase {
    @MainActor
    func testSidebarRestoresMostRecentTabAndCyclesOnlyMatchingTabs() throws {
        let model = isolatedModel()
        let profile = ConnectionProfile(name: "Example", host: "same.example")
        let another = ConnectionProfile(name: "Example", host: "same.example")
        let first = try XCTUnwrap(model.connect(profile))
        let split = try XCTUnwrap(model.split())
        let second = try XCTUnwrap(model.connect(profile))
        let different = try XCTUnwrap(model.connect(another))

        XCTAssertEqual(model.workspace.workspaces(for: profile).count, 2)
        model.selectExistingWorkspace(for: profile)
        XCTAssertTrue(model.selectedSession === second)
        model.selectExistingWorkspace(for: profile)
        XCTAssertTrue(model.selectedSession === split)
        XCTAssertTrue(model.workspaces[0].sessionIDs.contains(first.id))
        model.selectExistingWorkspace(for: another)
        XCTAssertTrue(model.selectedSession === different)
        model.selectExistingWorkspace(for: profile)
        XCTAssertTrue(model.selectedSession === split)
        XCTAssertEqual(model.sessions.count, 4)
    }

    @MainActor
    func testPanelPreferencesPersistClampedWidthsAndIgnoreTemporaryColumnLayout() throws {
        let suite = "Nc2ShellTests.workspace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = isolatedModel(defaults: defaults)
        model.sidebarWidth = 100
        model.filePanelWidth = 900
        model.filesVisible = false
        XCTAssertEqual(model.sidebarWidth, 260)
        XCTAssertEqual(model.filePanelWidth, 550)
        _ = model.connect(.init(name: "Demo", host: "example.test"))
        _ = model.split(.columns)
        XCTAssertFalse(model.sidebarVisible)
        XCTAssertFalse(model.filesVisible)
        model.filesVisible = true
        model.workspace.focusNextPane()
        XCTAssertTrue(model.filesVisible)

        let reloaded = isolatedModel(defaults: defaults)
        XCTAssertEqual(reloaded.sidebarWidth, 260)
        XCTAssertEqual(reloaded.filePanelWidth, 550)
        XCTAssertTrue(reloaded.sidebarVisible)
        XCTAssertFalse(reloaded.filesVisible)

        _ = model.split(.rows)
        XCTAssertTrue(model.sidebarVisible)
        XCTAssertFalse(model.filesVisible)
        model.sidebarVisible = false
        XCTAssertFalse(isolatedModel(defaults: defaults).sidebarVisible)
        XCTAssertTrue(isolatedModel().sidebarVisible)
    }

    func testTabStatusUsesTheMostSeverePaneState() {
        XCTAssertEqual(TerminalWorkspace.tabState(primary: .connected, secondary: .failed), .failed)
        XCTAssertEqual(TerminalWorkspace.tabState(primary: .reconnecting, secondary: .failed), .failed)
        XCTAssertEqual(TerminalWorkspace.tabState(primary: .connected, secondary: .reconnecting), .reconnecting)
        XCTAssertEqual(TerminalWorkspace.tabState(primary: .failed, secondary: .connecting), .failed)
        XCTAssertEqual(TerminalWorkspace.tabState(primary: .disconnected, secondary: .connecting), .connecting)
        XCTAssertEqual(TerminalWorkspace.tabState(primary: .idle, secondary: .connected), .connected)
        XCTAssertEqual(TerminalWorkspace.tabState(primary: .disconnected, secondary: nil), .disconnected)
    }

    @MainActor
    func testCloseOtherTabsIgnoresStaleMenuAndKeepsCurrentTabPanes() throws {
        let model = isolatedModel()
        let profile = ConnectionProfile(name: "Demo", host: "example.test")
        _ = model.connect(profile)
        let stale = try XCTUnwrap(model.selectedWorkspace)
        _ = model.connect(profile)
        let kept = try XCTUnwrap(model.selectedWorkspace)
        _ = model.split()
        _ = model.connect(profile)
        model.closeWorkspace(stale)
        model.closeOtherWorkspaces(keeping: stale.id)
        XCTAssertEqual(model.workspaces.count, 2)

        model.closeOtherWorkspaces(keeping: kept.id)
        XCTAssertEqual(model.workspaces.map(\.id), [kept.id])
        XCTAssertEqual(model.sessions.count, 2)
    }

    @MainActor
    func testTopPlusUsesTheSameDestinationAsItsHint() async throws {
        let model = isolatedModel()
        XCTAssertEqual(model.workspaceAddTitle, "新建连接")
        let profile = ConnectionProfile(name: "Demo", host: "example.test")
        await model.save(profile)
        XCTAssertEqual(model.workspaceAddTitle, "新建会话")
        _ = model.connect(profile)
        model.selectedProfileID = nil
        XCTAssertEqual(model.workspaceAddTitle, "新建会话")
        XCTAssertEqual(model.workspaceAddProfile?.id, profile.id)
    }

    @MainActor
    func testTransferStatusSumsFreshRatesAndCountsRecoveryOnlyOnce() {
        let started = Date(timeIntervalSince1970: 1_000)
        let now = started.addingTimeInterval(1)
        let items = (0..<3).map { index in
            TransferQueueItem(connectionID: UUID(), name: "示例 \(index)", direction: .upload,
                              source: "/local", target: "/remote", recoveryID: UUID())
        }
        for item in items.prefix(2) {
            item.state = .running
            item.resetSpeed(at: started)
            item.record(7_100_000, at: now)
        }
        XCTAssertEqual(WorkspaceTransferStatus(items: items, pendingRecoveryIDs: [], at: now).label,
                       "2 项 · " + WorkspaceTransferSpeed.formatted(14_200_000))
        XCTAssertEqual(WorkspaceTransferStatus(items: items, pendingRecoveryIDs: [], at: now.addingTimeInterval(4)).label, "2 项")
        items[0].state = .failed
        items[1].state = .failed
        items[2].state = .completed
        XCTAssertEqual(WorkspaceTransferStatus(items: items, pendingRecoveryIDs: [items[0].recoveryID, items[1].recoveryID]).label, "2 项待处理")
        XCTAssertEqual(WorkspaceTransferStatus(items: items, pendingRecoveryIDs: [items[1].recoveryID]).label, "1 项待处理")
        XCTAssertNil(WorkspaceTransferStatus(items: [items[2]], pendingRecoveryIDs: []).label)
        XCTAssertNil(WorkspaceTransferStatus(items: [items[0]], pendingRecoveryIDs: []).label,
                     "已移除或已续传成功的恢复记录不应通过旧历史再次成为待办")
    }

    @MainActor
    func testDrawerHeightPersistsAndStillLeavesRoomForBothTerminalPanes() throws {
        let suite = "Nc2ShellTests.drawer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = isolatedModel(defaults: defaults)
        XCTAssertEqual(model.transferDrawerHeight, 220)

        model.transferDrawerHeight = 1_000
        XCTAssertEqual(isolatedModel(defaults: defaults).transferDrawerHeight, 460)
        let large = TransferDrawerDivider.heightLimits(workspaceHeight: 850, splitRows: true)
        XCTAssertEqual(large, 140...460)
        let compact = TransferDrawerDivider.heightLimits(workspaceHeight: 558, splitRows: true)
        XCTAssertLessThan(compact.upperBound, 220)
        XCTAssertGreaterThanOrEqual(558 - WorkspaceAppearance.headerHeight - 1 - TransferDrawerDivider.hitHeight - compact.upperBound, 321)
        let withFiles = TransferDrawerDivider.heightLimits(workspaceHeight: 558, splitRows: false, showsFiles: true)
        let fileSpace = 558 - WorkspaceAppearance.headerHeight - 1 - TransferDrawerDivider.hitHeight - withFiles.upperBound
        XCTAssertGreaterThanOrEqual(fileSpace, 350)

        XCTAssertEqual(TransferDrawerDivider.draggedHeight(initial: 220, verticalOffset: -80, limits: large), 300)
        XCTAssertEqual(TransferDrawerDivider.draggedHeight(initial: 220, verticalOffset: 200, limits: large), 140)
        model.transferDrawerHeight = .nan
        XCTAssertEqual(model.transferDrawerHeight, 460)
        XCTAssertEqual(isolatedModel().transferDrawerHeight, 220)
    }

    @MainActor
    private func isolatedModel(defaults: UserDefaults? = nil) -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return makeTestApp(store: .init(fileURL: root.appendingPathComponent("connections.json")),
                        settingsStore: .init(fileURL: root.appendingPathComponent("settings.json")),
                        workspaceDefaults: defaults)
    }
}
