import AppKit
import Combine
import Foundation

extension Notification.Name {
    static let clipDeckMainWindowPresented = Notification.Name(
        "com.qiaoni.clipdeck.main-window-presented"
    )
}

/// Owns the small AppKit boundary needed to return focus after choosing history.
@MainActor
final class WindowCoordinator: ObservableObject {
    static let closesWindowAfterCopyDefaultsKey =
        "com.qiaoni.ClipDeck.closesWindowAfterCopy"

    @Published var closesWindowAfterCopy: Bool {
        didSet {
            guard closesWindowAfterCopy != oldValue else {
                return
            }
            defaults.set(
                closesWindowAfterCopy,
                forKey: Self.closesWindowAfterCopyDefaultsKey
            )
        }
    }

    @Published private(set) var previousApplicationName: String?
    private(set) var requestedItemID: ClipboardItem.ID?
    private(set) var presentationID = UUID()

    private let defaults: UserDefaults
    private var previousApplication: NSRunningApplication?
    private var lastExternalApplication: NSRunningApplication?
    private var mainWindowOpener: (() -> Void)?
    private var settingsOpener: (() -> Void)?
    nonisolated(unsafe) private var workspaceActivationObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.closesWindowAfterCopyDefaultsKey) == nil {
            self.closesWindowAfterCopy = true
        } else {
            self.closesWindowAfterCopy = defaults.bool(
                forKey: Self.closesWindowAfterCopyDefaultsKey
            )
        }

        if let frontmost = NSWorkspace.shared.frontmostApplication,
           Self.isTrackableExternalRegularApplication(frontmost) {
            self.lastExternalApplication = frontmost
        }

        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else {
                    return
                }
                guard let candidate = activated ?? NSWorkspace.shared.frontmostApplication else {
                    return
                }
                self.handleActivatedApplication(candidate)
            }
        }
    }

    deinit {
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver)
        }
    }

    /// Views that can open SwiftUI windows hand over their `openWindow` action,
    /// so the global shortcut works whichever surface appeared first.
    func registerMainWindowOpener(_ opener: @escaping () -> Void) {
        mainWindowOpener = opener
    }

    /// On macOS 14 and later only a SwiftUI action can open Settings, so a
    /// window view hands its `openSettings` over for the menu-bar menu to use.
    func registerSettingsOpener(_ opener: @escaping () -> Void) {
        settingsOpener = opener
    }

    /// Opens history from AppKit surfaces such as the menu-bar menu, which
    /// have no `openWindow` action of their own.
    func openHistory(selecting itemID: ClipboardItem.ID?) {
        presentMainWindow(
            selecting: itemID,
            open: mainWindowOpener ?? Self.openMainWindowThroughWindowMenu
        )
    }

    /// Opens Settings from AppKit surfaces such as the menu-bar menu.
    func presentSettings() {
        guard let settingsOpener else {
            SettingsWindowPresenter.openLegacySettings()
            return
        }
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        settingsOpener()
        SettingsWindowPresenter.bringSettingsForward()
    }

    /// The global shortcut toggles history: it opens the window, or closes it
    /// and returns to the previous app when the window is already in front.
    func handleGlobalShortcut() {
        if NSApp.isActive,
           let mainWindow = Self.mainWindow,
           mainWindow.isVisible,
           mainWindow.isKeyWindow || mainWindow.attachedSheet != nil {
            returnToPreviousApplication(closeKeyWindow: true)
            return
        }
        presentMainWindow(open: mainWindowOpener ?? Self.openMainWindowThroughWindowMenu)
    }

    /// Fallback before any SwiftUI view has appeared: SwiftUI lists the window
    /// in the Window menu, and choosing that item opens it again.
    private static func openMainWindowThroughWindowMenu() {
        guard mainWindow == nil else { return }
        let menuItems = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
        guard let item = menuItems.first(where: {
            $0.title == "ClipDeck" && $0.submenu == nil && $0.action != nil
        }), let action = item.action else {
            return
        }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    /// Records the app the user came from, then presents the existing SwiftUI window.
    func presentMainWindow(selecting itemID: ClipboardItem.ID? = nil, open: () -> Void) {
        presentationID = UUID()
        requestedItemID = itemID
        rememberFrontmostApplication()
        if let existingWindow = Self.mainWindow {
            Self.configureMainWindowBehavior(existingWindow)
        }
        open()
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        DispatchQueue.main.async {
            guard let mainWindow = Self.mainWindow else {
                return
            }
            Self.configureMainWindowBehavior(mainWindow)
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
            NotificationCenter.default.post(name: .clipDeckMainWindowPresented, object: mainWindow)
        }
    }

    /// Closes the active ClipDeck surface and returns to the app used before ClipDeck.
    func returnToPreviousApplicationIfNeeded(closeMainWindow: Bool = true) {
        guard closesWindowAfterCopy else {
            return
        }

        returnToPreviousApplication(closeKeyWindow: closeMainWindow)
    }

    func returnToPreviousApplication(closeKeyWindow: Bool = true) {
        let candidate = previousApplication ?? lastExternalApplication
        let applicationToRestore = candidate.flatMap { Self.isExternalApplication($0) ? $0 : nil }
        forgetPreviousApplication()

        if closeKeyWindow,
           let mainWindow = Self.mainWindow,
           mainWindow.isVisible {
            Self.dismissSheetsAndClose(mainWindow)
        }

        if let applicationToRestore {
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: applicationToRestore)
                _ = applicationToRestore.activate(options: [])
            } else {
                _ = applicationToRestore.activate(options: [.activateIgnoringOtherApps])
            }
        }
    }

    func forgetPreviousApplication() {
        previousApplication = nil
        previousApplicationName = nil
    }

    func takeRequestedItemID() -> ClipboardItem.ID? {
        defer { requestedItemID = nil }
        return requestedItemID
    }

    static func isMainWindow(_ window: NSWindow?) -> Bool {
        guard let window, !(window is NSPanel) else {
            return false
        }
        return window.identifier?.rawValue == "main" || window.title == "ClipDeck"
    }

    private static var mainWindow: NSWindow? {
        NSApp.windows.first(where: { isMainWindow($0) })
    }

    func rememberFrontmostApplication() {
        if let candidate = NSWorkspace.shared.frontmostApplication,
           Self.isExternalApplication(candidate) {
            if candidate.activationPolicy == .regular {
                lastExternalApplication = candidate
            }
            previousApplication = candidate
            previousApplicationName = candidate.localizedName
            return
        }

        if let fallback = lastExternalApplication,
           Self.isExternalApplication(fallback) {
            previousApplication = fallback
            previousApplicationName = fallback.localizedName
        } else {
            forgetPreviousApplication()
        }
    }

    private func handleActivatedApplication(_ candidate: NSRunningApplication) {
        guard Self.isTrackableExternalRegularApplication(candidate) else {
            return
        }
        lastExternalApplication = candidate
        if previousApplication != nil {
            previousApplication = candidate
            previousApplicationName = candidate.localizedName
        }
    }

    private static func isExternalApplication(_ candidate: NSRunningApplication) -> Bool {
        guard !candidate.isTerminated,
              candidate.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        if let mainBundleID = Bundle.main.bundleIdentifier,
           candidate.bundleIdentifier == mainBundleID {
            return false
        }
        return true
    }

    private static func isTrackableExternalRegularApplication(_ candidate: NSRunningApplication) -> Bool {
        isExternalApplication(candidate) && candidate.activationPolicy == .regular
    }

    private static func configureMainWindowBehavior(_ window: NSWindow) {
        if !window.collectionBehavior.contains(.canJoinAllSpaces),
           !window.collectionBehavior.contains(.moveToActiveSpace) {
            window.collectionBehavior.insert(.moveToActiveSpace)
        }
    }

    private static func dismissSheetsAndClose(_ window: NSWindow) {
        for sheet in window.sheets.reversed() {
            window.endSheet(sheet, returnCode: .cancel)
        }
        if let attachedSheet = window.attachedSheet {
            window.endSheet(attachedSheet, returnCode: .cancel)
        }
        window.performClose(nil)
        if window.isVisible {
            window.close()
        }
    }
}
