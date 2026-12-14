import AppKit
import SwiftUI
import Nc2ShellCore

/// 一批传输共享选择；取消/断线必须结束等待，不能留下悬挂的文件承诺。
@MainActor
final class TransferConflictPrompt {
    typealias Reply = @MainActor (TransferConflictChoice, Bool) -> Void
    typealias Presenter = @MainActor (String, TransferConflict, @escaping Reply) -> (() -> Void)
    typealias DecisionCheck = @MainActor () -> Bool
    private struct Kind: Hashable {
        let sourceDirectory: Bool
        let destinationDirectory: Bool
    }
    private final class ConflictSheetWindow: NSWindow {
        var onCancel: (() -> Void)?

        override func cancelOperation(_ sender: Any?) {
            // 没有 SwiftUI 控件持有键盘焦点时，AppKit 将 Esc 交给窗口。
            onCancel?()
        }
    }
    private let server: String
    private let present: Presenter?
    private let captureDecisionCheck: (@MainActor () -> DecisionCheck)?
    private var remembered: [Kind: TransferConflictChoice] = [:]
    private var pending: (id: UUID, continuation: CheckedContinuation<TransferConflictChoice, Error>)?
    private var closePrompt: (() -> Void)?
    private var cancelled = false
    // 断线会调用 cancel()；只有用户回复取消才把队列任务标为“已取消”。
    private(set) var wasCancelledByUser = false

    convenience init(server: String, present: Presenter? = nil) {
        self.init(server: server, captureDecisionCheck: nil, present: present)
    }

    init(server: String, captureDecisionCheck: (@MainActor () -> DecisionCheck)?, present: Presenter? = nil) {
        self.server = server
        self.captureDecisionCheck = captureDecisionCheck
        self.present = present
    }

    func resolve(_ conflict: TransferConflict) async throws -> TransferConflictChoice {
        if cancelled || Task.isCancelled { return .cancel }
        let kind = Kind(sourceDirectory: conflict.sourceIsDirectory, destinationDirectory: conflict.destinationIsDirectory)
        if let choice = remembered[kind], choice != .keepBoth || conflict.canKeepBoth { return choice }
        guard pending == nil else { throw SFTPError.message("已有文件冲突等待处理，请先完成当前选择。") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !cancelled, !Task.isCancelled else { continuation.resume(returning: .cancel); return }
                let id = UUID()
                pending = (id, continuation)
                var decisionIsCurrent: DecisionCheck?
                let show: Presenter = { [captureDecisionCheck, present] server, conflict, reply in
                    // 排队时仍可浏览，只有真正打开给用户的判断才和当前目录版本绑定。
                    let capture: @MainActor () -> Void = { decisionIsCurrent = captureDecisionCheck?() }
                    if let present {
                        capture()
                        return present(server, conflict, reply)
                    }
                    return Self.presentSheet(server, conflict, capture: capture, reply: reply)
                }
                let close = TransferConflictPresentationQueue.shared.enqueue(server: server, conflict: conflict, present: show) { [weak self] choice, applyToBatch in
                    guard let self, self.pending?.id == id else { return }
                    let valid = choice != .merge || (conflict.sourceIsDirectory && conflict.destinationIsDirectory)
                    let allowed = valid && (choice != .keepBoth || conflict.canKeepBoth)
                    let result: TransferConflictChoice = allowed ? choice : .cancel
                    if result != .cancel, decisionIsCurrent?() == false {
                        self.finish(id, .failure(SFTPError.message("目录列表或连接已变化，本次冲突选择未应用。")))
                        return
                    }
                    if result == .cancel { self.cancelled = true; self.wasCancelledByUser = true }
                    else if applyToBatch { self.remembered[kind] = result }
                    self.finish(id, .success(result))
                }
                if pending?.id == id { closePrompt = close } else { close() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() {
        cancelled = true
        if let pending { finish(pending.id, .success(.cancel)) }
    }

    private func finish(_ id: UUID, _ result: Result<TransferConflictChoice, Error>) {
        guard let current = pending, current.id == id else { return }
        pending = nil
        let close = closePrompt; closePrompt = nil
        close?()
        current.continuation.resume(with: result)
    }

    private static func presentSheet(_ server: String, _ conflict: TransferConflict,
                                     capture: @escaping @MainActor () -> Void, reply: @escaping Reply) -> () -> Void {
        // Finder 或系统授权框持有焦点时，工作区仍可承载弹窗，但 mainWindow 和 keyWindow 都可能为空。
        let workspaceWindow = NSApp.windows.first { $0.delegate is AppDelegate }
        guard var window = workspaceWindow ?? NSApp.mainWindow ?? NSApp.keyWindow else {
            reply(.cancel, false); return {}
        }
        while let parent = window.sheetParent { window = parent }
        let content = NSHostingView(rootView: TransferConflictSheet(server: server, conflict: conflict, reply: reply))
        let sheet = ConflictSheetWindow(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                                        styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        sheet.onCancel = { reply(.cancel, false) }
        sheet.isReleasedWhenClosed = false
        sheet.appearance = NSAppearance(named: .darkAqua)
        sheet.titlebarAppearsTransparent = true
        sheet.titleVisibility = .hidden
        sheet.backgroundColor = NSColor(WorkspaceAppearance.panel)
        sheet.contentView = content
        let owner = window
        let show = {
            capture()
            owner.beginSheet(sheet) { _ in reply(.cancel, false) }
        }
        // SwiftUI 的 Sheet 可能不出现在 attachedSheet 中，也不发出 AppKit 的结束通知。
        let hasSheet = {
            owner.attachedSheet != nil || NSApp.windows.contains { $0.sheetParent === owner && $0.isVisible }
        }
        let waiting: Task<Void, Never>?
        if hasSheet() {
            waiting = Task {
                while !Task.isCancelled && hasSheet() { try? await Task.sleep(for: .milliseconds(50)) }
                if !Task.isCancelled { show() }
            }
        } else {
            waiting = nil
            show()
        }
        return {
            waiting?.cancel()
            if sheet.sheetParent === owner || owner.sheets.contains(sheet) { owner.endSheet(sheet, returnCode: .abort) }
            sheet.orderOut(nil)
        }
    }
}
