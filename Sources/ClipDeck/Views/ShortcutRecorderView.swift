import AppKit
import Carbon
import SwiftUI

/// Records a new global shortcut from the next key press in Settings.
struct ShortcutRecorderView: View {
    @ObservedObject var hotKeyManager: GlobalHotKeyManager
    @StateObject private var recorder = KeyPressRecorder()
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: toggleRecording) {
                    Text(buttonTitle)
                        .monospacedDigit()
                        .frame(minWidth: 150)
                }
                .background {
                    RecorderWindowAnchor(recorder: recorder)
                }
                .help(L10n.string("点击后按下新的快捷键"))
                .accessibilityLabel(L10n.string("全局快捷键：%@", buttonTitle))

                if hotKeyManager.shortcut != .default {
                    Button(L10n.string("恢复默认")) {
                        apply(.default)
                    }
                }

                if hotKeyManager.shortcut != nil {
                    Button(L10n.string("关闭")) {
                        apply(nil)
                    }
                    .help(L10n.string("关闭全局快捷键，仍可从菜单栏打开历史"))
                }
            }

            Text(message ?? L10n.string(
                "需包含 ⌃，或 ⌘ 加另一个修饰键；F1–F20 可单独使用。再次按下可关闭历史窗口。"
            ))
            .font(.caption)
            .foregroundStyle(message == nil ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear(perform: cancelRecording)
    }

    private var buttonTitle: String {
        if recorder.isRecording {
            return L10n.string("请按下新的快捷键…")
        }
        return hotKeyManager.shortcutDescription ?? L10n.string("已关闭")
    }

    private func toggleRecording() {
        if recorder.isRecording {
            cancelRecording()
            return
        }
        if recorder.hostWindow == nil {
            recorder.hostWindow = NSApp.keyWindow
        }
        guard let hostWindow = recorder.hostWindow else {
            return
        }
        message = nil
        // Release the current shortcut so pressing it again can be recorded.
        hotKeyManager.suspendForRecording()
        recorder.start(
            in: hostWindow,
            onKeyDown: { event in
                handle(event)
            },
            onCancel: {
                cancelRecording()
            }
        )
    }

    private func handle(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == UInt16(kVK_Escape), modifiers.isEmpty {
            cancelRecording()
            return
        }
        switch HotKeyShortcut.make(from: event) {
        case .success(let shortcut):
            recorder.stop()
            message = hotKeyManager.updateShortcut(shortcut)
        case .failure(.interferesWithTyping):
            message = L10n.string("这个组合会影响正常输入或常用命令。请加上 ⌃，或用 ⌘ 搭配另一个修饰键。")
        case .failure(.unsupportedKey):
            message = L10n.string("无法使用这个按键，请换一个。")
        }
    }

    private func cancelRecording() {
        guard recorder.isRecording else { return }
        recorder.stop()
        hotKeyManager.resumeAfterRecording()
    }

    private func apply(_ shortcut: HotKeyShortcut?) {
        cancelRecording()
        message = hotKeyManager.updateShortcut(shortcut)
    }
}

private struct RecorderWindowAnchor: NSViewRepresentable {
    let recorder: KeyPressRecorder

    func makeNSView(context: Context) -> AnchorNSView {
        let view = AnchorNSView(frame: .zero)
        view.recorder = recorder
        recorder.anchorView = view
        return view
    }

    func updateNSView(_ nsView: AnchorNSView, context: Context) {
        nsView.recorder = recorder
        recorder.anchorView = nsView
        if recorder.hostWindow !== nsView.window {
            recorder.hostWindow = nsView.window
        }
    }

    final class AnchorNSView: NSView {
        weak var recorder: KeyPressRecorder?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            recorder?.anchorView = self
            recorder?.hostWindow = window
        }
    }
}

/// Swallows key presses in the recorder's host window while a shortcut is recorded,
/// and cancels cleanly if focus, active app, or window state changes.
@MainActor
private final class KeyPressRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    weak var hostWindow: NSWindow?
    weak var anchorView: NSView?

    private var keyHandler: (@MainActor (NSEvent) -> Void)?
    private var cancelHandler: (@MainActor () -> Void)?
    nonisolated(unsafe) private var keyMonitor: Any?
    nonisolated(unsafe) private var mouseMonitor: Any?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    func start(
        in window: NSWindow,
        onKeyDown: @escaping @MainActor (NSEvent) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        stop()
        hostWindow = window
        keyHandler = onKeyDown
        cancelHandler = onCancel
        isRecording = true

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let window = self.hostWindow,
                  window.isKeyWindow,
                  event.window === window,
                  window.attachedSheet == nil else {
                return event
            }

            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let ignoredChars = event.charactersIgnoringModifiers?.lowercased()
            if modifiers == .command,
               event.keyCode == UInt16(kVK_ANSI_Q)
                   || event.keyCode == UInt16(kVK_ANSI_W)
                   || ignoredChars == "q"
                   || ignoredChars == "w" {
                self.cancel()
                return event
            }

            if event.isARepeat {
                return nil
            }

            self.keyHandler?(event)
            return nil
        }

        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self else {
                return event
            }
            let clickedRecorderButton: Bool = {
                guard event.type == .leftMouseDown,
                      let anchorView = self.anchorView,
                      let window = anchorView.window,
                      event.window === window else {
                    return false
                }
                let point = anchorView.convert(event.locationInWindow, from: nil)
                return anchorView.bounds.contains(point)
            }()

            self.cancel()
            return clickedRecorderButton ? nil : event
        }

        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.cancel()
                }
            },
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.cancel()
                }
            },
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.cancel()
                }
            }
        ]
    }

    func cancel() {
        cancelHandler?()
    }

    func stop() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        keyHandler = nil
        cancelHandler = nil
        isRecording = false
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
