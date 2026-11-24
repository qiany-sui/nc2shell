import AppKit
import SwiftUI
import Nc2ShellCore

extension AppShortcut {
    var displayText: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") +
            (key == "return" ? "↩" : key.uppercased())
    }

    static func recorded(from event: NSEvent) throws -> AppShortcut {
        guard event.keyCode != 76 else {
            throw ProfileError("数字小键盘的 Enter 无法录制，请改用主键区 Return 或换一个组合。")
        }
        let key = event.keyCode == 36 ? "return" : (event.charactersIgnoringModifiers ?? "").lowercased()
        let flags = event.modifierFlags
        let pressed = AppShortcut(key: key, command: flags.contains(.command), shift: flags.contains(.shift),
                                  option: flags.contains(.option), control: flags.contains(.control))
        let candidate = try pressed.validated()
        // 旧配置按美式布局转换符号。检查 Shift 和基键，避免将其他布局的组合保存成不同按键。
        guard candidate.shift == pressed.shift,
              !pressed.shift || candidate.key == "return" ||
              event.characters(byApplyingModifiers: [])?.lowercased() == candidate.key else {
            throw ProfileError("当前按键无法按原组合录制，请换一个组合。")
        }
        return candidate
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    let action: TerminalAction
    let shortcut: AppShortcut
    let onRecord: (AppShortcut) throws -> Void
    let onError: (String?) -> Void

    func makeNSView(context: Context) -> RecorderButton {
        let button = RecorderButton()
        button.identifier = NSUserInterfaceItemIdentifier("shortcut.\(action.rawValue)")
        button.setAccessibilityLabel("录制\(action.title)快捷键")
        return button
    }

    func updateNSView(_ button: RecorderButton, context: Context) {
        button.shortcut = shortcut
        button.onRecord = onRecord
        button.onError = onError
        button.updateTitle()
    }

    static func dismantleNSView(_ button: RecorderButton, coordinator: ()) { button.stopRecording() }

    final class RecorderButton: NSButton {
        var shortcut = AppShortcut(key: "")
        var onRecord: ((AppShortcut) throws -> Void)?
        var onError: ((String?) -> Void)?
        private var monitor: Any?
        private var recording = false
        private var recordingError: String?

        init() {
            super.init(frame: .zero)
            isBordered = false
            wantsLayer = true
            layer?.cornerRadius = 5
            layer?.borderWidth = 1
            layer?.backgroundColor = NSColor(WorkspaceAppearance.inputFill).cgColor
            font = .monospacedSystemFont(ofSize: 13, weight: .medium)
            target = self
            action = #selector(beginRecording)
        }

        required init?(coder: NSCoder) { super.init(coder: coder) }
        override var acceptsFirstResponder: Bool { true }

        @objc private func beginRecording() {
            guard let window, window.makeFirstResponder(self) else { return }
            stopRecording()
            recording = true
            setRecordingError(nil)
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            // 只在这个控件录制期间拦截本窗口按键，避免组合键先触发应用菜单。
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.recording, event.window === self.window,
                      self.window?.firstResponder === self else { return event }
                return self.consume(event) ? nil : event
            }
        }

        override func keyDown(with event: NSEvent) {
            if !consume(event) { super.keyDown(with: event) }
        }

        private func consume(_ event: NSEvent) -> Bool {
            guard recording else { return false }
            if event.keyCode == 53 || event.keyCode == 51 || event.keyCode == 117 {
                stopRecording()
                setRecordingError(nil)
                return true
            }
            if event.keyCode == 48 { stopRecording(); return false }
            do {
                let candidate = try AppShortcut.recorded(from: event)
                try onRecord?(candidate)
                shortcut = candidate
                stopRecording()
                setRecordingError(nil)
            } catch { setRecordingError(error.localizedDescription) }
            return true
        }

        private func setRecordingError(_ message: String?) {
            recordingError = message
            onError?(message)
            updateTitle()
        }

        @objc private func windowDidResignKey(_ notification: Notification) {
            stopRecording()
        }

        override func resignFirstResponder() -> Bool {
            stopRecording()
            return super.resignFirstResponder()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopRecording() }
        }

        func stopRecording() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if recording {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            }
            recording = false
            updateTitle()
        }

        func updateTitle() {
            title = recording ? "请按快捷键…" : shortcut.displayText
            layer?.borderColor = (recording ? WorkspaceAppearance.orange : NSColor(WorkspaceAppearance.inputBorder)).cgColor
            contentTintColor = recording ? WorkspaceAppearance.orange : NSColor.labelColor
            let value = recording ? "正在录制，Esc 取消" : shortcut.displayText
            setAccessibilityValue(recordingError.map { "\(value)。\($0)" } ?? value)
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
