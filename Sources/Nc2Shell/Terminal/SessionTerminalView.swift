import AppKit
import SwiftTerm

final class SessionTerminalView: TerminalView {
    private var preferredScrollbackLines: Int?
    private var updatingFontMetrics = false
    private weak var normalBuffer: Buffer?
    private weak var alternateBuffer: Buffer?
    var onScrollbackReduced: (() -> Void)?

    override var frame: NSRect {
        get { updatingFontMetrics ? .zero : super.frame }
        set { super.frame = newValue }
    }

    func setFontPreservingState(_ newFont: NSFont) {
        let size = frame.size
        let screen = getTerminal()
        let inactiveBuffer = screen.isCurrentBufferAlternate ? normalBuffer : alternateBuffer
        let scrollRegions = [screen.buffer, inactiveBuffer].compactMap { buffer -> (Buffer, Int, Int)? in
            guard let buffer, buffer.scrollTop != 0 || buffer.scrollBottom != screen.rows - 1 else { return nil }
            return (buffer, buffer.scrollTop, buffer.scrollBottom)
        }
        // SwiftTerm 1.18 的 font setter 仅在 frame 非零时走会触发 softReset 的 resize。
        // 同步计算字形尺寸时跳过它，保持 AppKit 实际布局，再走普通窗口的尺寸更新路径。
        do {
            updatingFontMetrics = true
            defer { updatingFontMetrics = false }
            font = newFont
        }
        guard size.width > 0, size.height > 0 else { return }
        super.setFrameSize(size)
        // 普通 resize 会重置滚动区域；仅保留新高度下仍有效的自定义区域。
        for (buffer, top, oldBottom) in scrollRegions {
            let bottom = min(oldBottom, screen.rows - 1)
            guard top < bottom else { continue }
            buffer.scrollTop = top
            buffer.scrollBottom = bottom
        }
    }

    func setScrollback(_ lines: Int) {
        preferredScrollbackLines = lines
        bufferActivated(source: getTerminal())
    }

    override func bufferActivated(source: Terminal) {
        if source.isCurrentBufferAlternate { alternateBuffer = source.buffer }
        else { normalBuffer = source.buffer }
        if let lines = preferredScrollbackLines, !source.isCurrentBufferAlternate, source.options.scrollback != lines {
            // SwiftTerm 裁剪会把屏幕相对 savedY 当成历史行号递减；保留它，避免光标恢复后覆盖新输出。
            // 备用屏幕期间延后调整，返回普通屏幕后才可安全访问对应的光标状态。
            let savedRow = source.buffer.savedY
            if lines < source.options.scrollback {
                // 选区使用绝对缓冲行号，裁剪后不能继续指向原来的行号。
                clearSearch()
                onScrollbackReduced?()
            }
            changeScrollback(lines)
            source.buffer.savedY = savedRow
        }
        super.bufferActivated(source: source)
    }
}
