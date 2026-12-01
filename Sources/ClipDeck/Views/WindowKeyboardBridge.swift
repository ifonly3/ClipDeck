import AppKit
import Carbon
import SwiftUI

/// An AppKit keyboard bridge for history navigation, quick copy, Undo forwarding,
/// and Escape handling that respects active CJK input-method composition.
struct WindowKeyboardBridge: NSViewRepresentable {
    var onEscape: @MainActor () -> Void
    var onMoveUp: (@MainActor () -> Void)? = nil
    var onMoveDown: (@MainActor () -> Void)? = nil
    var onReturn: (@MainActor () -> Void)? = nil
    var onCommandNumber: (@MainActor (Int) -> Void)? = nil
    var onTogglePin: (@MainActor () -> Void)? = nil

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView(frame: .zero)
        applyCallbacks(to: view)
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        applyCallbacks(to: nsView)
        if nsView.window != nil {
            nsView.installMonitorIfNeeded()
        }
    }

    static func dismantleNSView(_ nsView: BridgeNSView, coordinator: ()) {
        nsView.removeMonitor()
    }

    private func applyCallbacks(to view: BridgeNSView) {
        view.onEscape = onEscape
        view.onMoveUp = onMoveUp
        view.onMoveDown = onMoveDown
        view.onReturn = onReturn
        view.onCommandNumber = onCommandNumber
        view.onTogglePin = onTogglePin
    }

    final class BridgeNSView: NSView {
        var onEscape: (@MainActor () -> Void)?
        var onMoveUp: (@MainActor () -> Void)?
        var onMoveDown: (@MainActor () -> Void)?
        var onReturn: (@MainActor () -> Void)?
        var onCommandNumber: (@MainActor (Int) -> Void)?
        var onTogglePin: (@MainActor () -> Void)?
        nonisolated(unsafe) private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                installMonitorIfNeeded()
            } else {
                removeMonitor()
            }
        }

        func installMonitorIfNeeded() {
            guard monitor == nil else {
                return
            }

            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
                [weak self] event in
                guard let self,
                      let hostWindow = self.window,
                      hostWindow.isKeyWindow,
                      event.window === hostWindow,
                      hostWindow.attachedSheet == nil
                else {
                    return event
                }

                // Never steal Escape, arrows, or Return while an IME composition
                // (Pinyin, Kana, Hangul, etc.) has marked text in the field editor.
                if let textView = hostWindow.firstResponder as? NSTextView,
                   textView.hasMarkedText() {
                    return event
                }

                let modifiers = event.modifierFlags.intersection([
                    .command, .control, .option, .shift
                ])
                let keyCode = Int(event.keyCode)

                if modifiers.isEmpty {
                    switch keyCode {
                    case kVK_Escape:
                        if !event.isARepeat {
                            self.onEscape?()
                        }
                        return nil

                    case kVK_UpArrow:
                        guard let onMoveUp = self.onMoveUp else {
                            return event
                        }
                        onMoveUp()
                        return nil

                    case kVK_DownArrow:
                        guard let onMoveDown = self.onMoveDown else {
                            return event
                        }
                        onMoveDown()
                        return nil

                    case kVK_Return, kVK_ANSI_KeypadEnter:
                        if let button = hostWindow.firstResponder as? NSButton,
                           button.keyEquivalent != "\r" {
                            return event
                        }
                        guard let onReturn = self.onReturn else {
                            return event
                        }
                        if !event.isARepeat {
                            onReturn()
                        }
                        return nil

                    default:
                        return event
                    }
                }

                if modifiers == .command,
                   let number = Self.commandNumber(for: keyCode),
                   let onCommandNumber = self.onCommandNumber {
                    if !event.isARepeat {
                        onCommandNumber(number)
                    }
                    return nil
                }

                if modifiers == .command,
                   keyCode == kVK_ANSI_P,
                   let onTogglePin = self.onTogglePin {
                    if !event.isARepeat {
                        onTogglePin()
                    }
                    return nil
                }

                if keyCode == kVK_ANSI_Z,
                   let textView = hostWindow.firstResponder as? NSTextView,
                   let windowUndoManager = hostWindow.undoManager {
                    if modifiers == .command,
                       textView.undoManager?.canUndo != true,
                       windowUndoManager.canUndo {
                        windowUndoManager.undo()
                        return nil
                    }
                    if modifiers == [.command, .shift],
                       textView.undoManager?.canRedo != true,
                       windowUndoManager.canRedo {
                        windowUndoManager.redo()
                        return nil
                    }
                }

                return event
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private static func commandNumber(for keyCode: Int) -> Int? {
            switch keyCode {
            case kVK_ANSI_1: return 1
            case kVK_ANSI_2: return 2
            case kVK_ANSI_3: return 3
            case kVK_ANSI_4: return 4
            case kVK_ANSI_5: return 5
            case kVK_ANSI_6: return 6
            case kVK_ANSI_7: return 7
            case kVK_ANSI_8: return 8
            case kVK_ANSI_9: return 9
            default: return nil
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}
