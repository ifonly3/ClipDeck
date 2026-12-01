import AppKit

/// What the "Paste from Other Apps" privacy setting (macOS 15.4 and later)
/// currently lets ClipDeck do with the general pasteboard.
///
/// An app that has never triggered the system's paste alert reports
/// `.default`. Its first alert switches it to `.ask`, and only then does the
/// app appear in System Settings, where the user can allow or deny it. So
/// ClipDeck keeps reading in the `.default` state, and explains the setting
/// once macOS has started asking.
enum PasteboardAccess: Equatable, Sendable {
    /// Reads go ahead: older macOS, "always allow", or no alert so far.
    case allowed
    /// macOS asks before each read, so any capture can show an alert.
    case asksEachTime
    /// macOS refuses every read without asking.
    case denied

    /// Privacy & Security > Paste from Other Apps.
    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard"
    )!

    @available(macOS 15.4, *)
    init(_ behavior: NSPasteboard.AccessBehavior) {
        switch behavior {
        case .ask:
            self = .asksEachTime
        case .alwaysDeny:
            self = .denied
        case .default, .alwaysAllow:
            self = .allowed
        @unknown default:
            self = .allowed
        }
    }

    /// Like every other pasteboard access, read the setting on MainActor.
    @MainActor
    static func current(for pasteboard: NSPasteboard) -> PasteboardAccess {
        guard #available(macOS 15.4, *) else {
            return .allowed
        }
        return PasteboardAccess(pasteboard.accessBehavior)
    }

    /// Explains the setting and where to change it, or nil when nothing needs attention.
    var notice: String? {
        switch self {
        case .allowed:
            return nil
        case .asksEachTime:
            return L10n.string(
                "macOS 会在每次记录前询问是否允许。要自动记录，请在“系统设置 > 隐私与安全性 > 从其他App粘贴”中允许 ClipDeck。"
            )
        case .denied:
            return L10n.string(
                "系统已禁止 ClipDeck 读取其他 App 复制的内容。请在“系统设置 > 隐私与安全性 > 从其他App粘贴”中允许 ClipDeck。"
            )
        }
    }

    @MainActor
    static func openSettings() {
        NSWorkspace.shared.open(settingsURL)
    }
}
