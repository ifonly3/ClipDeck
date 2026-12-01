import AppKit
import Carbon
import Testing
@testable import ClipDeck

@MainActor
private struct MenuFixture {
    let suiteName = "ClipDeckMenuTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let pasteboard: NSPasteboard
    let store: ClipboardStore
    let controller: MenuBarMenuController

    init(
        pasteboardAccess: @escaping @MainActor (NSPasteboard) -> PasteboardAccess = PasteboardAccess.current(for:)
    ) throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
        pasteboard = NSPasteboard(name: .init(suiteName))
        store = ClipboardStore(
            pasteboard: pasteboard,
            startsMonitoring: false,
            performsLegacyCleanup: false,
            userDefaults: defaults,
            pasteboardAccess: pasteboardAccess
        )
        controller = MenuBarMenuController(
            store: store,
            hotKeyManager: GlobalHotKeyManager(enablesSystemRegistration: false, defaults: defaults),
            windowCoordinator: WindowCoordinator(defaults: defaults)
        )
    }

    func tearDown() {
        pasteboard.releaseGlobally()
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The rebuilt menu's history rows, without their Option alternates.
    func historyRows() -> [NSMenuItem] {
        controller.rebuildMenu()
        return controller.menu.items.filter { $0.representedObject is UUID && !$0.isAlternate }
    }

    func item(titled title: String) -> NSMenuItem? {
        controller.rebuildMenu()
        return controller.menu.items.first { $0.title == title }
    }

    @discardableResult
    func choose(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else {
            return false
        }
        return NSApplication.shared.sendAction(action, to: item.target, from: item)
    }
}

@Test @MainActor
func menuListsTheEightNewestItemsWithCommandNumberShortcuts() throws {
    let fixture = try MenuFixture()
    defer { fixture.tearDown() }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    for index in 1...9 {
        fixture.store.restore(ClipboardItem(
            text: "Synthetic clipboard item \(index)",
            copiedAt: start.addingTimeInterval(Double(index))
        ))
    }

    let rows = fixture.historyRows()
    #expect(rows.count == MenuBarMenuController.recentItemLimit)
    #expect(rows.map(\.keyEquivalent) == (1...8).map { "\($0)" })
    #expect(rows.allSatisfy { $0.keyEquivalentModifierMask == .command && $0.isEnabled })
    #expect(rows.first?.title == "Synthetic clipboard item 9")

    // Each row is followed by its Option alternate, which opens the details.
    let items = fixture.controller.menu.items
    for row in rows {
        let index = try #require(items.firstIndex(of: row))
        let alternate = items[index + 1]
        #expect(alternate.isAlternate)
        #expect(alternate.keyEquivalent == row.keyEquivalent)
        #expect(alternate.keyEquivalentModifierMask == [.command, .option])
        #expect(alternate.representedObject as? UUID == row.representedObject as? UUID)
    }
}

@Test @MainActor
func choosingAHistoryItemCopiesItAndChecksIt() throws {
    let fixture = try MenuFixture()
    defer { fixture.tearDown() }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    fixture.store.restore(ClipboardItem(text: "older clip", copiedAt: start))
    fixture.store.restore(ClipboardItem(text: "newer clip", copiedAt: start.addingTimeInterval(1)))

    let older = try #require(fixture.historyRows().last)
    #expect(older.state == .off)
    #expect(fixture.choose(older))
    #expect(fixture.pasteboard.string(forType: .string) == "older clip")

    let checked = fixture.historyRows().filter { $0.state == .on }
    #expect(checked.count == 1)
    #expect(checked.first?.representedObject as? UUID == older.representedObject as? UUID)
}

@Test @MainActor
func emptyHistoryShowsADisabledPlaceholderAndTheFooterActions() throws {
    let fixture = try MenuFixture()
    defer { fixture.tearDown() }

    #expect(fixture.historyRows().isEmpty)
    let placeholder = try #require(fixture.item(titled: L10n.string("暂无剪贴板历史")))
    #expect(!placeholder.isEnabled)
    for title in ["暂停记录", "打开历史", "设置…", "退出 ClipDeck"] {
        let action = try #require(fixture.item(titled: L10n.string(title)))
        #expect(action.isEnabled && action.action != nil)
    }
}

@Test @MainActor
func captureItemTogglesRecordingAndRenamesItself() throws {
    let fixture = try MenuFixture()
    defer { fixture.tearDown() }
    #expect(fixture.store.isMonitoring)

    let pause = try #require(fixture.item(titled: L10n.string("暂停记录")))
    #expect(pause.keyEquivalent == "r" && pause.keyEquivalentModifierMask == [.command, .option])
    #expect(fixture.choose(pause))
    #expect(!fixture.store.isMonitoring)
    #expect(fixture.item(titled: L10n.string("开始记录")) != nil)
}

@Test @MainActor
func openHistoryShowsTheGlobalShortcutWhenItCanBeTyped() throws {
    let fixture = try MenuFixture()
    defer { fixture.tearDown() }

    let openHistory = try #require(fixture.item(titled: L10n.string("打开历史")))
    #expect(openHistory.keyEquivalent == "v")
    #expect(openHistory.keyEquivalentModifierMask == [.control, .option])

    let f5 = HotKeyShortcut(keyCode: UInt32(kVK_F5), carbonModifiers: UInt32(cmdKey | shiftKey), keyLabel: "F5")
    let mappedF5 = try #require(MenuBarMenuController.keyEquivalent(for: f5))
    #expect(mappedF5.key.unicodeScalars.first?.value == UInt32(NSF5FunctionKey))
    #expect(mappedF5.modifiers == [.command, .shift])

    let space = HotKeyShortcut(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(optionKey), keyLabel: "Space")
    #expect(MenuBarMenuController.keyEquivalent(for: space)?.key == " ")

    let arrow = HotKeyShortcut(keyCode: UInt32(kVK_LeftArrow), carbonModifiers: UInt32(controlKey), keyLabel: "←")
    #expect(MenuBarMenuController.keyEquivalent(for: arrow) == nil)
}

@Test @MainActor
func storeWarningsAppearAsDisabledWrappedNotes() throws {
    let fixture = try MenuFixture()
    defer { fixture.tearDown() }
    let missing = URL(fileURLWithPath: "/tmp/clipdeck-menu-tests-\(UUID().uuidString)/missing.txt")
    let files = try #require(ClipboardFileList(urls: [missing]))
    fixture.store.restore(ClipboardItem(files: files))
    let fileItem = try #require(fixture.store.items.first)
    #expect(!fixture.store.copy(fileItem))
    let warning = try #require(fixture.store.captureWarning)

    fixture.controller.rebuildMenu()
    let note = try #require(fixture.controller.menu.items.first { $0.toolTip == warning && $0.action == nil })
    #expect(!note.isEnabled)
    #expect(note.attributedTitle?.string.replacingOccurrences(of: "\n", with: " ") == warning
        || note.attributedTitle?.string.replacingOccurrences(of: "\n", with: "") == warning)
}

@Test(arguments: [PasteboardAccess.asksEachTime, .denied])
@MainActor
func pasteAccessNoticeIsFollowedByAnOpenSystemSettingsItem(access: PasteboardAccess) throws {
    let fixture = try MenuFixture(pasteboardAccess: { _ in access })
    defer { fixture.tearDown() }
    let notice = try #require(fixture.store.accessStatus)

    fixture.controller.rebuildMenu()
    let items = fixture.controller.menu.items
    let noteIndex = try #require(items.firstIndex { $0.toolTip == notice && $0.action == nil })
    #expect(!items[noteIndex].isEnabled)
    try #require(items.indices.contains(noteIndex + 1))
    let openSettings = items[noteIndex + 1]
    #expect(openSettings.title == L10n.string("打开系统设置"))
    #expect(openSettings.action == NSSelectorFromString("openPasteboardPrivacySettings:"))
    #expect(openSettings.target === fixture.controller)
}

@Test @MainActor
func allowedPasteAccessAddsNoNoticeToTheMenu() throws {
    let fixture = try MenuFixture(pasteboardAccess: { _ in .allowed })
    defer { fixture.tearDown() }
    #expect(fixture.store.accessStatus == nil)
    #expect(fixture.item(titled: L10n.string("打开系统设置")) == nil)
}

@Test @MainActor
func longTitlesAreCutToTheMenuWidthAndNotesWrapByScript() {
    let font = NSFont.menuFont(ofSize: 0)
    func width(_ text: some StringProtocol) -> CGFloat {
        (String(text) as NSString).size(withAttributes: [.font: font]).width
    }

    let long = String(repeating: "ClipDeck keeps a native clipboard history. ", count: 6)
    let title = MenuBarMenuController.truncated(long, toWidth: 300, font: font)
    #expect(title.hasSuffix("…"))
    #expect(width(title) <= 300)
    #expect(MenuBarMenuController.truncated("short", toWidth: 300, font: font) == "short")

    let english = "The clipboard exceeds the size limits and was not fully captured."
    let englishLines = MenuBarMenuController.wrapped(english, toWidth: 150, font: font)
        .split(separator: "\n")
    #expect(englishLines.count > 1)
    #expect(englishLines.allSatisfy { width($0) <= 150 })
    #expect(englishLines.joined(separator: " ") == english)

    let chinese = String(repeating: "剪贴板内容超过容量限制，本次未完整记录。", count: 3)
    let chineseLines = MenuBarMenuController.wrapped(chinese, toWidth: 200, font: font)
        .split(separator: "\n")
    #expect(chineseLines.count > 1)
    #expect(chineseLines.allSatisfy { width($0) <= 200 })
    #expect(chineseLines.joined() == chinese)
}
