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
        didSet { if searchText != oldValue { updateSearch(reset: true) } }
    }
    @Published var searchOptions = SearchOptions() {
        didSet { if searchOptions != oldValue { updateSearch(reset: true) } }
    }
    private var fontSize: CGFloat
    private var defaultFontSize: CGFloat
    private var scrollbackLines: Int
    private var optionAsMetaKey: Bool
    // 不能直接传 .main，SwiftTerm 在默认主队列上会延后分片，可能在输出交付前收到退出通知。
    let outputQueue = DispatchQueue(label: "Nc2Shell.output.\(UUID())", target: .main)
    private var outputLog: TerminalLogWriter?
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
        terminal.onScrollbackReduced = { [weak self] in self?.searchSummary = "" }
    }

    func reset(automatic: Bool) {
        if automatic {
            // 保留可见文字用于回看，但不能把旧 vim/OSC/鼠标模式带入新的 SSH。
            let previous = terminal.getTerminal()
            var history = String(decoding: previous.getBufferAsData(kind: .normal), as: UTF8.self)
            if previous.isCurrentBufferAlternate {
                history += "\n[断线前的全屏内容]\n" + String(decoding: previous.getBufferAsData(kind: .alt), as: UTF8.self)
            }
            let plain = String(history.unicodeScalars.filter { $0.value == 10 || ($0.value >= 32 && !((127...159).contains($0.value))) })
                .trimmingCharacters(in: .newlines).replacingOccurrences(of: "\n", with: "\r\n")
            let frame = terminal.frame
            terminal = Self.makeTerminal(fontSize: fontSize, theme: theme, scrollbackLines: scrollbackLines, optionAsMetaKey: optionAsMetaKey)
            terminal.frame = frame
            terminal.feed(text: plain)
            terminal.feed(text: "\r\n[Nc2Shell 正在尝试自动重连，不会重放命令]\r\n")
        } else {
            terminal = Self.makeTerminal(fontSize: fontSize, theme: theme, scrollbackLines: scrollbackLines, optionAsMetaKey: optionAsMetaKey)
        }
        searchText = ""
        searchSummary = ""
        searchVisible = false
    }

    func reportIncompleteOutput() {
        if outputLog != nil { logError = "进程已退出，但输出通道连续 5 秒没有数据且未结束；日志尾部可能不完整。" }
    }

    func receive(_ slice: ArraySlice<UInt8>) {
        // 仅此远端输出入口写日志；按键、粘贴和密码输入不进入日志器。
        outputLog?.append(slice)
        terminal.feed(byteArray: slice)
    }

    func getWindowSize() -> winsize {
        let screen = terminal.getTerminal()
        return winsize(ws_row: UInt16(clamping: screen.rows), ws_col: UInt16(clamping: screen.cols), ws_xpixel: 0, ws_ypixel: 0)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard source === terminal else { return }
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
            if !searchVisible && !searchText.isEmpty { updateSearch(reset: true) }
            searchVisible = true
            searchFocusRequest += 1
        } else {
            updateSearch(forward: action != .previous)
        }
    }

    func closeSearch() {
        searchVisible = false
        searchSummary = ""
        terminal.clearSearch()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.searchVisible else { return }
            self.terminal.window?.makeFirstResponder(self.terminal)
        }
    }

    private func updateSearch(forward: Bool = true, reset: Bool = false) {
        if reset { terminal.clearSearch() }
        guard !searchText.isEmpty else { searchSummary = ""; return }
        if searchOptions.regex, (try? NSRegularExpression(pattern: searchText)) == nil {
            searchSummary = "正则表达式无效"
            return
        }
        let found = forward ? terminal.findNext(searchText, options: searchOptions) : terminal.findPrevious(searchText, options: searchOptions)
        let summary = terminal.searchMatchSummary(searchText, options: searchOptions)
        searchSummary = found ? "\(summary.index) / \(summary.total == 1000 ? "≥1000" : String(summary.total))" : "无匹配"
    }

    func startLogging(to url: URL) throws {
        guard runtime?.state == .connected, outputLog == nil else { throw ProfileError("请在已连接且尚未记录日志的会话中开始。") }
        let log = try TerminalOutputLog(fileURL: url)
        logGeneration = UUID()
        outputLog = TerminalLogWriter(log, delivery: outputQueue) { [weak self] writer in
            guard let self, self.outputLog === writer else { return }
            self.stopLogging()
        }
        logError = nil
        logURL = url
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
