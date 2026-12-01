import AppKit
import SwiftUI

/// The app's composition root. It exists before any scene appears, so services
/// such as the global shortcut never depend on which window opens first.
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let privacySettings: CapturePrivacySettings
    let clipboardStore: ClipboardStore
    let hotKeyManager: GlobalHotKeyManager
    let loginItemManager: LoginItemManager
    let windowCoordinator: WindowCoordinator
    let menuBarController: MenuBarMenuController

    private init() {
        privacySettings = CapturePrivacySettings()
        clipboardStore = ClipboardStore(privacySettings: privacySettings)
        hotKeyManager = GlobalHotKeyManager()
        loginItemManager = LoginItemManager()
        windowCoordinator = WindowCoordinator()
        menuBarController = MenuBarMenuController(
            store: clipboardStore,
            hotKeyManager: hotKeyManager,
            windowCoordinator: windowCoordinator
        )
    }

    func applicationDidFinishLaunching() {
        let windowCoordinator = windowCoordinator
        hotKeyManager.register {
            windowCoordinator.handleGlobalShortcut()
        }
        menuBarController.install()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        AppEnvironment.shared.applicationDidFinishLaunching()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else {
            return true
        }
        AppEnvironment.shared.windowCoordinator.presentMainWindow {
            guard !NSApp.windows.contains(where: { WindowCoordinator.isMainWindow($0) }) else {
                return
            }
            let menuItems = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
            if let item = menuItems.first(where: {
                $0.title == "ClipDeck" && $0.submenu == nil && $0.action != nil
            }), let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            }
        }
        return false
    }
}

@main
@MainActor
struct ClipDeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var clipboardStore = AppEnvironment.shared.clipboardStore
    @StateObject private var hotKeyManager = AppEnvironment.shared.hotKeyManager
    private let loginItemManager = AppEnvironment.shared.loginItemManager
    private let windowCoordinator = AppEnvironment.shared.windowCoordinator
    private let privacySettings = AppEnvironment.shared.privacySettings

    var body: some Scene {
        Window("ClipDeck", id: "main") {
            ContentView(hotKeyManager: hotKeyManager)
                .environmentObject(clipboardStore)
                .environmentObject(loginItemManager)
                .environmentObject(windowCoordinator)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 780, height: 600)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu(L10n.string("剪贴板")) {
                Button(
                    clipboardStore.isMonitoring
                        ? L10n.string("暂停记录")
                        : L10n.string("开始记录")
                ) {
                    clipboardStore.isMonitoring.toggle()
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
            }
        }

        Settings {
            SettingsView(hotKeyManager: hotKeyManager)
                .environmentObject(clipboardStore)
                .environmentObject(loginItemManager)
                .environmentObject(windowCoordinator)
                .environmentObject(privacySettings)
        }
    }
}
