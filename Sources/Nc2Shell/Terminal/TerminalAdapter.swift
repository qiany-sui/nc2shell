import AppKit
import Combine
import SwiftTerm
import Nc2ShellCore

@MainActor
final class TerminalAdapter: NSObject, ObservableObject, @preconcurrency TerminalViewDelegate {
    weak var runtime: SSHRuntime?
    private let follower: DirectoryFollower
    @Published private(set) var terminal: SessionTerminalView {
        didSet {
            oldValue.terminalDelegate = nil
            oldValue.onScrollbackReduced = nil
            configureTerminal()
        }
    }
    @Published private(set) var theme: TerminalTheme
    @Published private(set) var logURL: URL?
    @Published var logError: String?
    @Published private(set) var searchVisible = false
    @Published private(set) var searchFocusRequest = 0
    @Published private(set) var searchSummary = ""
    @Published var searchText = "" {
        didSet { if searchText != oldValue { scheduleSearch() } }
    }
    @Published var searchOptions = SearchOptions() {
        didSet { if searchOptions != oldValue { scheduleSearch() } }
    }
    private var pendingSearch: Task<Void, Never>?
    private var searchMatch: (start: Position, end: Position, line: BufferLine, generation: UInt64)?
    private var bufferRevision: UInt64 = 0
    private var fontSize: CGFloat
    private var defaultFontSize: CGFloat
    private var scrollbackLines: Int
    private var optionAsMetaKey: Bool
    // 不能直接传 .main，SwiftTerm 在默认主队列上会延后分片，可能在输出交付前收到退出通知。
    let outputQueue = DispatchQueue(label: "Nc2Shell.output.\(UUID())", target: .main)
    @Published private var outputLog: TerminalLogWriter?
    var isLogging: Bool { outputLog != nil }
    private var logGeneration = UUID()
    private(set) var pendingLogClose: Task<Void, Never>?
    var isOutputSuspended: Bool { outputLog?.isSuspended == true }

    init(follower: DirectoryFollower) {
        self.follower = follower
        let defaults = TerminalPreferences()
        theme = defaults.theme
        fontSize = defaults.fontSize
        defaultFontSize = defaults.fontSize
        scrollbackLines = defaults.scrollbackLines
        optionAsMetaKey = defaults.optionAsMetaKey
        terminal = Self.makeTerminal(fontSize: defaults.fontSize, theme: defaults.theme,
                                     scrollbackLines: defaults.scrollbackLines, optionAsMetaKey: defaults.optionAsMetaKey)
        super.init()
        configureTerminal()
    }

    private func configureTerminal() {
        terminal.terminalDelegate = self
        terminal.onScrollbackReduced = { [weak self] in self?.cancelSearch() }
    }

    func reset(restoring view: SessionTerminalView? = nil) {
        cancelSearch()
        terminal = view ?? Self.makeTerminal(fontSize: fontSize, theme: theme, scrollbackLines: scrollbackLines, optionAsMetaKey: optionAsMetaKey)
        searchText = ""
        searchVisible = false
    }

    func prepareReconnect() async throws -> SessionTerminalView {
        let source = terminal
        let screen = source.getTerminal()
        // 断线输出已收尾。新视图在恢复完成前不替换旧视图，也不接入进程和日志。
        while true {
            try Task.checkCancellation()
            let frame = source.frame
            let appearance = (fontSize, theme, scrollbackLines, optionAsMetaKey)
            var history = Data()
            if screen.isCurrentBufferAlternate {
                // SwiftTerm 仅对活动缓冲区提供逐行读取，不能切换旧终端的全屏模式。
                history = screen.getBufferAsData(kind: .normal)
                history.append(contentsOf: "\n[断线前的全屏内容]\n".utf8)
            }
            var row = 0
            while let line = screen.bufferLine(atRow: row) {
                // 组合字符的实际内容保存在 Terminal 中，单独读取 CharData 会把它变成空格。
                let text = Self.text(of: line, in: screen)
                history.append(contentsOf: text.utf8)
                history.append(10)
                row += 1
                if row.isMultiple(of: 128) {
                    await Task.yield()
                    try Task.checkCancellation()
                }
            }
            let bytes = await Self.plainHistory(history)
            try Task.checkCancellation()
            let view = Self.makeTerminal(fontSize: fontSize, theme: theme, scrollbackLines: scrollbackLines, optionAsMetaKey: optionAsMetaKey)
            view.frame = frame
            for start in stride(from: 0, to: bytes.count, by: 8192) {
                view.feed(byteArray: bytes[start..<min(start + 8192, bytes.count)])
                await Task.yield()
                try Task.checkCancellation()
            }
            guard source === terminal else { throw CancellationError() }
            // 用户调整窗口或历史容量时旧缓冲区会重新排版，不能拼接两种布局。
            guard frame.size == source.frame.size, appearance == (fontSize, theme, scrollbackLines, optionAsMetaKey) else { continue }
            view.feed(text: "\r\n[Nc2Shell 正在尝试自动重连，不会重放命令]\r\n")
            return view
        }
    }

    private nonisolated static func plainHistory(_ history: Data) async -> [UInt8] {
        // 只保留可见文字，绝不把旧终端的控制序列交给新进程。
        let visible = String(decoding: history, as: UTF8.self).unicodeScalars.filter {
            $0.value == 10 || ($0.value >= 32 && !(127...159).contains($0.value))
        }
        return Array(String(visible).trimmingCharacters(in: .newlines).replacingOccurrences(of: "\n", with: "\r\n").utf8)
    }

    private static func text(of line: BufferLine, in screen: Terminal) -> String {
        line.translateToString(trimRight: true, skipNullCellsFollowingWide: true, characterProvider: screen.getCharacter(for:))
    }

    func reportIncompleteOutput() {
        if outputLog != nil { logError = "进程已退出，但输出通道连续 5 秒没有数据且未结束；日志尾部可能不完整。" }
    }

    func receive(_ slice: ArraySlice<UInt8>) {
        // 仅此远端输出入口写日志；按键、粘贴和密码输入不进入日志器。
        outputLog?.append(slice)
        bufferRevision &+= 1
        let match = terminal.selectionActive ? searchMatch : nil
        terminal.feed(byteArray: slice)
        // PTY 改变尺寸后，提示符重绘也会清空 SwiftTerm 选区。仅保留未移动、未改写的单行命中。
        guard let match, let selection = terminal.selection, !selection.active,
              selection.start == match.start, selection.end == match.end,
              !terminal.getTerminal().synchronizedOutputActive,
              terminal.getTerminal().bufferLine(atRow: match.start.row) === match.line,
              match.line.generation == match.generation else {
            searchMatch = nil
            return
        }
        selection.setSelection(start: match.start, end: match.end)
    }

    func getWindowSize() -> winsize {
        let screen = terminal.getTerminal()
        return winsize(ws_row: UInt16(clamping: screen.rows), ws_col: UInt16(clamping: screen.cols), ws_xpixel: 0, ws_ypixel: 0)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard source === terminal else { return }
        bufferRevision &+= 1
        runtime?.resize(to: getWindowSize())
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard source === terminal else { return }
        runtime?.send(data)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard source === terminal else { return }
        follower.receive(directory)
    }

    // 远端标题不覆盖用户保存的连接名称；滚动与绘制完全交给终端组件。
    func setTerminalTitle(source: TerminalView, title: String) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    // Cmd+C / Cmd+V 仍由终端视图处理；禁止远端 OSC52 主动获取或改写本机剪贴板。
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func clipboardCopy(source: TerminalView, content: Data) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard source === terminal, let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
        NSWorkspace.shared.open(url)
    }

    func changeFontSize(by amount: CGFloat) {
        setFontSize(min(28, max(10, fontSize + amount)))
    }

    func resetFontSize() {
        setFontSize(defaultFontSize)
    }

    private func setFontSize(_ size: CGFloat) {
        guard fontSize != size else { return }
        fontSize = size
        terminal.setFontPreservingState(.monospacedSystemFont(ofSize: size, weight: .light))
    }

    func applyPreferences(_ preferences: TerminalPreferences) {
        let themeChanged = theme != preferences.theme
        theme = preferences.theme
        defaultFontSize = preferences.fontSize
        if fontSize != defaultFontSize { resetFontSize() }
        scrollbackLines = preferences.scrollbackLines
        optionAsMetaKey = preferences.optionAsMetaKey
        terminal.setScrollback(scrollbackLines)
        terminal.optionAsMetaKey = optionAsMetaKey
        // 未改主题时不重新安装色板，避免无关设置重置远端通过OSC设置的颜色。
        if themeChanged {
            terminal.nativeBackgroundColor = theme.background
            terminal.nativeForegroundColor = theme.foreground
            terminal.caretColor = theme.caret
            terminal.installColors(theme.ansiColors)
        }
    }

    func showFind(_ action: NSFindPanelAction = .showFindPanel) {
        if action == .showFindPanel || searchText.isEmpty {
            let reopened = !searchVisible && !searchText.isEmpty
            searchVisible = true
            if reopened {
                cancelSearch()
                // 窗口中的终端要等查找栏完成布局，SwiftTerm 会在缩放时清除选区。
                if terminal.window == nil { resumeSearchIfNeeded() }
            }
            searchFocusRequest += 1
        } else {
            updateSearch(forward: action != .previous)
        }
    }

    func resumeSearchIfNeeded() {
        guard searchVisible, !searchText.isEmpty, searchSummary.isEmpty, pendingSearch == nil else { return }
        scheduleSearch()
    }

    func closeSearch() {
        searchVisible = false
        cancelSearch()
        terminal.clearSearch()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.searchVisible else { return }
            self.terminal.window?.makeFirstResponder(self.terminal)
        }
    }

    private func cancelSearch() {
        pendingSearch?.cancel()
        pendingSearch = nil
        searchMatch = nil
        searchSummary = ""
    }

    private func scheduleSearch() {
        cancelSearch()
        terminal.clearSearch()
        guard !searchText.isEmpty else { return }
        // SwiftTerm 的选区和查找都绑定当前视图。长历史只在连续编辑停下后扫描一次。
        guard searchVisible, terminal.getTerminal().bufferLine(atRow: 512) != nil else {
            updateSearch()
            return
        }
        pendingSearch = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            let absent = await self.canExcludeLiteral()
            guard !Task.isCancelled else { return }
            self.pendingSearch = nil
            if absent { self.searchSummary = "无匹配" }
            else { self.updateSearch() }
        }
    }

    // 大段无匹配的输出可逐行排除。折行、正则、输出变化或可能命中时，列定位与计数全部交给 SwiftTerm。
    private func canExcludeLiteral() async -> Bool {
        let screen = terminal.getTerminal()
        guard !searchOptions.regex, !screen.synchronizedOutputActive else { return false }
        let revision = bufferRevision
        let options: String.CompareOptions = searchOptions.caseSensitive ? [] : .caseInsensitive
        var row = 0
        while let line = screen.bufferLine(atRow: row) {
            guard !line.isWrapped else { return false }
            let text = Self.text(of: line, in: screen).replacingOccurrences(of: "\0", with: " ")
            if text.range(of: searchText, options: options) != nil { return false }
            row += 1
            if row.isMultiple(of: 128) {
                await Task.yield()
                guard !Task.isCancelled, revision == bufferRevision else { return false }
            }
        }
        return true
    }

    private func updateSearch(forward: Bool = true) {
        pendingSearch?.cancel()
        pendingSearch = nil
        searchMatch = nil
        guard !searchText.isEmpty else { searchSummary = ""; return }
        if searchOptions.regex, (try? NSRegularExpression(pattern: searchText)) == nil {
            searchSummary = "正则表达式无效"
            return
        }
        let found = forward ? terminal.findNext(searchText, options: searchOptions) : terminal.findPrevious(searchText, options: searchOptions)
        guard found else { searchSummary = "无匹配"; return }
        let screen = terminal.getTerminal()
        if searchVisible, let selection = terminal.selection, selection.active, !selection.isMultiLine,
           !screen.synchronizedOutputActive, let line = screen.bufferLine(atRow: selection.start.row) {
            searchMatch = (selection.start, selection.end, line, line.generation)
        }
        let summary = terminal.searchMatchSummary(searchText, options: searchOptions)
        searchSummary = "\(summary.index) / \(summary.total == 1000 ? "≥1000" : String(summary.total))"
    }

    func startLogging(to url: URL) throws {
        guard runtime?.state == .connected, outputLog == nil else { throw ProfileError("请在已连接且尚未记录日志的会话中开始。") }
        logGeneration = UUID()
        logError = nil
        outputLog = TerminalLogWriter(delivery: outputQueue, open: { try TerminalOutputLog(fileURL: url) }, onOpened: { [weak self] writer in
            guard let self, self.outputLog === writer else { return }
            self.logURL = url
        }) { [weak self] writer in
            guard let self, self.outputLog === writer else { return }
            self.stopLogging()
        }
    }

    func stopLogging() {
        guard let log = outputLog else { return }
        outputLog = nil
        logURL = nil
        let generation = logGeneration
        let previous = pendingLogClose
        pendingLogClose = Task { [weak self] in
            await previous?.value
            do { try await log.close() }
            catch {
                if self?.logGeneration == generation {
                    self?.logError = "日志写入失败，已停止记录；终端仍可使用：\(error.localizedDescription)"
                }
            }
            if self?.logGeneration == generation { self?.pendingLogClose = nil }
        }
    }

    func toggleLogging() {
        if outputLog != nil { stopLogging(); return }
        guard runtime?.state == .connected else { return }
        let processAtSelection = runtime?.process
        let panel = NSSavePanel()
        panel.title = "保存会话日志"
        panel.message = "选择新的本机文本文件，不覆盖已有文件。仅记录之后收到的远端输出；输出可能含敏感信息。日志不是完整终端录像。"
        panel.nameFieldStringValue = "Nc2Shell-\(Date().formatted(.iso8601).replacingOccurrences(of: ":", with: "-" )).log"
        panel.canCreateDirectories = true
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            guard self.runtime?.process === processAtSelection, self.runtime?.state == .connected else {
                self.logError = "选择文件期间会话已变化，请重新开始日志。"
                return
            }
            do { try self.startLogging(to: url) }
            catch { self.logError = error.localizedDescription }
        }
        if let window = terminal.window { panel.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(panel.runModal()) }
    }

    private static func makeTerminal(fontSize: CGFloat, theme: TerminalTheme,
                                     scrollbackLines: Int, optionAsMetaKey: Bool) -> SessionTerminalView {
        let view = SessionTerminalView(frame: NSRect(x: 0, y: 0, width: 880, height: 560),
                                font: .monospacedSystemFont(ofSize: fontSize, weight: .light),
                                options: TerminalOptions(scrollback: scrollbackLines))
        view.setScrollback(scrollbackLines)
        view.optionAsMetaKey = optionAsMetaKey
        view.nativeBackgroundColor = theme.background
        view.nativeForegroundColor = theme.foreground
        view.caretColor = theme.caret
        view.installColors(theme.ansiColors)
        return view
    }
}
