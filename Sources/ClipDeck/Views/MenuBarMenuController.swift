import AppKit
import Carbon
import Combine
import UniformTypeIdentifiers

/// ClipDeck's menu-bar item and its menu. A real `NSMenu` gets the system's own
/// shape, material, highlight, keyboard navigation, and dismissal, so it looks
/// and behaves like every other menu-bar menu instead of imitating one.
@MainActor
final class MenuBarMenuController: NSObject, NSMenuDelegate {
    static let recentItemLimit = 8
    /// Titles are cut to this width so long clips never stretch the menu.
    static let maximumTitleWidth: CGFloat = 300

    let menu = NSMenu()

    private let store: ClipboardStore
    private let hotKeyManager: GlobalHotKeyManager
    private let windowCoordinator: WindowCoordinator
    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []
    private var isMenuOpen = false

    init(
        store: ClipboardStore,
        hotKeyManager: GlobalHotKeyManager,
        windowCoordinator: WindowCoordinator
    ) {
        self.store = store
        self.hotKeyManager = hotKeyManager
        self.windowCoordinator = windowCoordinator
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    /// Adds the status item. Called once at launch.
    func install() {
        guard statusItem == nil else {
            return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu
        statusItem = item
        updateStatusImage(
            isMonitoring: store.isMonitoring,
            hasShortcutError: hotKeyManager.errorMessage != nil
        )

        // `@Published` emits before the property changes, so use the emitted values.
        store.$isMonitoring
            .combineLatest(hotKeyManager.$errorMessage)
            .sink { [weak self] isMonitoring, errorMessage in
                MainActor.assumeIsolated {
                    self?.updateStatusImage(
                        isMonitoring: isMonitoring,
                        hasShortcutError: errorMessage != nil
                    )
                }
            }
            .store(in: &cancellables)

        // An image that finishes processing while the menu is open appears right
        // away. Delivered on the next main-queue turn, after `items` has changed.
        store.$items
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isMenuOpen else {
                        return
                    }
                    self.rebuildMenu()
                }
            }
            .store(in: &cancellables)
    }

    private func updateStatusImage(isMonitoring: Bool, hasShortcutError: Bool) {
        let symbolName: String
        if hasShortcutError {
            symbolName = "exclamationmark.triangle"
        } else {
            symbolName = isMonitoring ? "doc.on.clipboard" : "pause.circle"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ClipDeck")
        image?.isTemplate = true
        statusItem?.button?.image = image
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Rebuilt on every open, so relative times and the copied mark stay current.
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    // MARK: Building the menu

    func rebuildMenu() {
        menu.removeAllItems()
        menu.addItem(sectionHeader(L10n.string("最近剪贴板")))

        let recentItems = store.items.prefix(Self.recentItemLimit)
        if recentItems.isEmpty {
            menu.addItem(emptyHistoryItem())
        } else {
            for (index, item) in recentItems.enumerated() {
                let tile = MenuItemTileImage.make(for: item, side: Self.tileSide)
                menu.addItem(historyItem(for: item, index: index, image: tile))
                menu.addItem(detailsAlternate(for: item, index: index, image: tile))
            }
        }

        let warnings = warningItems()
        if !warnings.isEmpty {
            menu.addItem(.separator())
            for warning in warnings {
                menu.addItem(warning)
            }
        }

        menu.addItem(.separator())
        menu.addItem(captureItem())
        menu.addItem(openHistoryItem())
        menu.addItem(actionItem(
            L10n.string("设置…"),
            action: #selector(openSettings(_:)),
            keyEquivalent: ",",
            modifiers: .command
        ))
        menu.addItem(.separator())
        let quit = actionItem(
            L10n.string("退出 ClipDeck"),
            action: #selector(quit(_:)),
            keyEquivalent: "q",
            modifiers: .command
        )
        quit.toolTip = L10n.string("退出后会清除本次会话的历史")
        menu.addItem(quit)
    }

    /// Two-line items (title plus source app and time) fit a larger preview.
    private static var tileSide: CGFloat {
        if #available(macOS 14.4, *) {
            return 28
        }
        return 18
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return NSMenuItem.sectionHeader(title: title)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func historyItem(for item: ClipboardItem, index: Int, image: NSImage) -> NSMenuItem {
        let menuItem = actionItem(
            Self.truncated(item.preview, toWidth: Self.maximumTitleWidth),
            action: #selector(copyHistoryItem(_:)),
            keyEquivalent: "\(index + 1)",
            modifiers: .command
        )
        menuItem.representedObject = item.id
        menuItem.image = image
        // The check marks what ClipDeck last put on the clipboard.
        menuItem.state = store.lastCopiedItemID == item.id ? .on : .off
        menuItem.toolTip = item.captureNote.map { item.preview + "\n" + $0 } ?? item.preview
        Self.setSubtitle(subtitle(for: item), on: menuItem)
        return menuItem
    }

    /// Holding Option swaps each item for "View details", which opens it in history.
    private func detailsAlternate(for item: ClipboardItem, index: Int, image: NSImage) -> NSMenuItem {
        let alternate = actionItem(
            Self.truncated(L10n.string("查看详情：%@", item.preview), toWidth: Self.maximumTitleWidth),
            action: #selector(showHistoryItemDetails(_:)),
            keyEquivalent: "\(index + 1)",
            modifiers: [.command, .option]
        )
        alternate.isAlternate = true
        alternate.representedObject = item.id
        alternate.image = image
        alternate.state = store.lastCopiedItemID == item.id ? .on : .off
        // Same subtitle, so the row keeps its height when Option is pressed.
        Self.setSubtitle(subtitle(for: item), on: alternate)
        return alternate
    }

    private func subtitle(for item: ClipboardItem) -> String {
        var parts: [String] = []
        if item.isPinned {
            parts.append(L10n.string("已置顶"))
        }
        if let appInfo = SourceAppMetadataCache.shared.info(for: item.sourceAppBundleIdentifier) {
            parts.append(appInfo.name)
        }
        parts.append(item.timestampText)
        return parts.joined(separator: " · ")
    }

    private func emptyHistoryItem() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.string("暂无剪贴板历史"), action: nil, keyEquivalent: "")
        item.isEnabled = false
        Self.setSubtitle(
            store.isMonitoring
                ? L10n.string("复制文字、图片或文件后会显示在这里。")
                : L10n.string("开启“记录”后开始保存新的内容。"),
            on: item
        )
        return item
    }

    private func warningItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if let hotKeyError = hotKeyManager.errorMessage {
            items.append(warningItem(hotKeyError, systemImage: "keyboard.badge.exclamationmark"))
            let retry = actionItem(L10n.string("重试"), action: #selector(retryGlobalShortcut(_:)))
            retry.toolTip = L10n.string("再次尝试启用全局快捷键")
            items.append(retry)
            items.append(actionItem(L10n.string("更换快捷键…"), action: #selector(openSettings(_:))))
        }
        if let accessStatus = store.accessStatus {
            items.append(warningItem(accessStatus, systemImage: "lock.trianglebadge.exclamationmark"))
            items.append(actionItem(
                L10n.string("打开系统设置"),
                action: #selector(openPasteboardPrivacySettings(_:))
            ))
        }
        let notices: [(String?, String)] = [
            (store.storageWarning, "externaldrive.badge.exclamationmark"),
            (store.captureWarning, "photo.badge.exclamationmark"),
        ]
        for (message, systemImage) in notices {
            if let message {
                items.append(warningItem(message, systemImage: systemImage))
            }
        }
        return items
    }

    /// A disabled, wrapped status line, like the gray notes other menus show.
    private func warningItem(_ message: String, systemImage: String) -> NSMenuItem {
        let font = NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)
        let item = NSMenuItem(title: message, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(
            string: Self.wrapped(message, toWidth: Self.maximumTitleWidth, font: font),
            attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        )
        item.isEnabled = false
        item.toolTip = message
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
        item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        return item
    }

    private func captureItem() -> NSMenuItem {
        let item = actionItem(
            store.isMonitoring ? L10n.string("暂停记录") : L10n.string("开始记录"),
            action: #selector(toggleCapture(_:)),
            keyEquivalent: "r",
            modifiers: [.command, .option]
        )
        item.toolTip = store.isMonitoring
            ? L10n.string("暂停记录新的剪贴板内容")
            : L10n.string("开始记录新的剪贴板内容")
        return item
    }

    /// Shows the global shortcut when it works, since that is how history opens anywhere.
    private func openHistoryItem() -> NSMenuItem {
        let item = actionItem(
            L10n.string("打开历史"),
            action: #selector(openHistory(_:)),
            keyEquivalent: "o",
            modifiers: .command
        )
        if hotKeyManager.errorMessage == nil,
           let shortcut = hotKeyManager.shortcut,
           let equivalent = Self.keyEquivalent(for: shortcut) {
            item.keyEquivalent = equivalent.key
            item.keyEquivalentModifierMask = equivalent.modifiers
        }
        item.toolTip = L10n.string("打开可搜索的完整历史窗口")
        return item
    }

    private func actionItem(
        _ title: String,
        action: Selector,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = []
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    private static func setSubtitle(_ subtitle: String, on item: NSMenuItem) {
        if #available(macOS 14.4, *) {
            item.subtitle = subtitle
        }
    }

    // MARK: Actions

    @objc private func copyHistoryItem(_ sender: NSMenuItem) {
        guard let item = historyItem(from: sender) else {
            return
        }
        if store.copy(item) {
            announce(item.localizedCopiedAnnouncement)
        } else {
            // The reason appears in the menu and the history window as a warning.
            NSSound.beep()
            announce(L10n.string("复制失败"))
        }
    }

    @objc private func showHistoryItemDetails(_ sender: NSMenuItem) {
        guard let item = historyItem(from: sender) else {
            return
        }
        windowCoordinator.openHistory(selecting: item.id)
    }

    @objc private func toggleCapture(_ sender: NSMenuItem) {
        store.isMonitoring.toggle()
    }

    @objc private func openHistory(_ sender: NSMenuItem) {
        windowCoordinator.openHistory(selecting: nil)
    }

    @objc private func openSettings(_ sender: NSMenuItem) {
        windowCoordinator.presentSettings()
    }

    @objc private func retryGlobalShortcut(_ sender: NSMenuItem) {
        hotKeyManager.retry()
    }

    @objc private func openPasteboardPrivacySettings(_ sender: NSMenuItem) {
        PasteboardAccess.openSettings()
    }

    @objc private func quit(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }

    private func historyItem(from sender: NSMenuItem) -> ClipboardItem? {
        guard let id = sender.representedObject as? ClipboardItem.ID else {
            return nil
        }
        return store.items.first { $0.id == id }
    }

    private func announce(_ message: String) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    // MARK: Text helpers

    /// Cuts `text` with an ellipsis so it renders no wider than `maxWidth`.
    static func truncated(
        _ text: String,
        toWidth maxWidth: CGFloat,
        font: NSFont = .menuFont(ofSize: 0)
    ) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        func width(_ candidate: String) -> CGFloat {
            (candidate as NSString).size(withAttributes: attributes).width
        }
        guard width(text) > maxWidth else {
            return text
        }
        let characters = Array(text)
        var low = 0
        var high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if width(String(characters[..<middle]) + "…") <= maxWidth {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return String(characters[..<low]).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Breaks `text` into lines no wider than `maxWidth`: between words for
    /// space-separated scripts, between characters for Chinese and Japanese.
    static func wrapped(_ text: String, toWidth maxWidth: CGFloat, font: NSFont) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        func width(_ candidate: String) -> CGFloat {
            (candidate as NSString).size(withAttributes: attributes).width
        }

        var tokens: [String] = []
        var word = ""
        for character in text {
            if character == " " {
                tokens.append(word + " ")
                word = ""
            } else if character.unicodeScalars.allSatisfy(\.isASCII) {
                word.append(character)
            } else {
                if !word.isEmpty {
                    tokens.append(word)
                    word = ""
                }
                tokens.append(String(character))
            }
        }
        if !word.isEmpty {
            tokens.append(word)
        }

        var lines: [String] = []
        var line = ""
        for token in tokens {
            let candidate = line + token
            if line.isEmpty || width(candidate.trimmingCharacters(in: .whitespaces)) <= maxWidth {
                line = candidate
            } else {
                lines.append(line.trimmingCharacters(in: .whitespaces))
                // Keep the token's trailing space; it separates it from the next word.
                line = token
            }
        }
        if !line.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append(line.trimmingCharacters(in: .whitespaces))
        }
        return lines.joined(separator: "\n")
    }

    /// The menu key equivalent for a recorded global shortcut, when it has one.
    static func keyEquivalent(
        for shortcut: HotKeyShortcut
    ) -> (key: String, modifiers: NSEvent.ModifierFlags)? {
        var modifiers: NSEvent.ModifierFlags = []
        if shortcut.carbonModifiers & UInt32(cmdKey) != 0 { modifiers.insert(.command) }
        if shortcut.carbonModifiers & UInt32(shiftKey) != 0 { modifiers.insert(.shift) }
        if shortcut.carbonModifiers & UInt32(optionKey) != 0 { modifiers.insert(.option) }
        if shortcut.carbonModifiers & UInt32(controlKey) != 0 { modifiers.insert(.control) }

        let label = shortcut.keyLabel
        if label == "Space" {
            return (" ", modifiers)
        }
        if label.count > 1, label.hasPrefix("F"), let number = Int(label.dropFirst()), (1...20).contains(number),
           let scalar = UnicodeScalar(NSF1FunctionKey + number - 1) {
            return (String(Character(scalar)), modifiers)
        }
        guard label.count == 1,
              let scalar = label.unicodeScalars.first,
              scalar.isASCII,
              !CharacterSet.controlCharacters.contains(scalar) else {
            return nil
        }
        return (label.lowercased(), modifiers)
    }
}

/// Small rounded previews for menu items: a tinted tile for text and links, the
/// picture itself for images, a swatch for colors, and the document icon for files.
/// Drawn lazily, so colors follow the menu's light or dark appearance.
@MainActor
enum MenuItemTileImage {
    static func make(for item: ClipboardItem, side: CGFloat) -> NSImage {
        let content = MenuItemTileContent(item: item)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            content.draw(in: rect)
            return true
        }
        image.accessibilityDescription = item.localizedContentType
        return image
    }
}

/// The drawing inputs, captured up front so the drawing handler never touches
/// main-actor state. It only holds immutable images and colors, hence unchecked.
private struct MenuItemTileContent: @unchecked Sendable {
    enum Kind {
        case image(NSImage)
        case file(NSImage, count: Int)
        case color(NSColor)
        case symbol(String, isLink: Bool)
    }

    let kind: Kind

    @MainActor
    init(item: ClipboardItem) {
        if let image = item.image {
            kind = .image(image.thumbnail)
        } else if let files = item.files, let first = files.references.first {
            kind = .file(FileTypeIconCache.icon(for: first), count: files.references.count)
        } else if let color = item.detectedColor {
            kind = .color(color.nsColor)
        } else if item.isMultiPart {
            kind = .symbol("square.stack", isLink: false)
        } else if item.webURL != nil {
            kind = .symbol("link", isLink: true)
        } else {
            kind = .symbol("text.alignleft", isLink: false)
        }
    }

    func draw(in rect: NSRect) {
        let radius = (rect.width * 0.24).rounded()
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let hairline = NSBezierPath(
            roundedRect: rect.insetBy(dx: 0.25, dy: 0.25),
            xRadius: radius - 0.25,
            yRadius: radius - 0.25
        )
        hairline.lineWidth = 0.5

        switch kind {
        case .image(let thumbnail):
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            NSColor.quaternaryLabelColor.setFill()
            rect.fill()
            thumbnail.draw(in: aspectFill(thumbnail.size, in: rect))
            NSGraphicsContext.restoreGraphicsState()
            NSColor.labelColor.withAlphaComponent(0.12).setStroke()
            hairline.stroke()

        case .file(let icon, let count):
            icon.draw(in: rect)
            if count > 1 {
                drawCountBadge(count, in: rect)
            }

        case .color(let color):
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            color.setFill()
            rect.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.labelColor.withAlphaComponent(0.16).setStroke()
            hairline.stroke()

        case .symbol(let name, let isLink):
            (isLink
                ? NSColor.controlAccentColor.withAlphaComponent(0.18)
                : NSColor.labelColor.withAlphaComponent(0.08)
            ).setFill()
            shape.fill()
            let configuration = NSImage.SymbolConfiguration(
                pointSize: (rect.height * 0.42).rounded(),
                weight: .semibold
            ).applying(NSImage.SymbolConfiguration(
                paletteColors: [isLink ? .controlAccentColor : .secondaryLabelColor]
            ))
            if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) {
                let size = symbol.size
                symbol.draw(in: NSRect(
                    x: rect.midX - size.width / 2,
                    y: rect.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                ))
            }
        }
    }

    private func aspectFill(_ size: NSSize, in rect: NSRect) -> NSRect {
        guard size.width > 0, size.height > 0 else {
            return rect
        }
        let scale = max(rect.width / size.width, rect.height / size.height)
        let fitted = NSSize(width: size.width * scale, height: size.height * scale)
        return NSRect(
            x: rect.midX - fitted.width / 2,
            y: rect.midY - fitted.height / 2,
            width: fitted.width,
            height: fitted.height
        )
    }

    private func drawCountBadge(_ count: Int, in rect: NSRect) {
        let text = NSAttributedString(
            string: "\(count)",
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: max(8, rect.height * 0.3), weight: .bold),
                .foregroundColor: NSColor.white,
            ]
        )
        let textSize = text.size()
        let height = textSize.height + 1
        let width = max(height, textSize.width + 6)
        let badge = NSRect(x: rect.maxX - width, y: rect.minY, width: width, height: height)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: badge, xRadius: height / 2, yRadius: height / 2).fill()
        text.draw(at: NSPoint(
            x: badge.midX - textSize.width / 2,
            y: badge.midY - textSize.height / 2
        ))
    }
}

/// System document icons by file type. Only the extension is consulted, so the
/// lookup never touches the file itself (which may be on a slow or missing volume).
@MainActor
enum FileTypeIconCache {
    private static var icons: [String: NSImage] = [:]

    static func icon(for reference: ClipboardFileReference) -> NSImage {
        let key = reference.isDirectory ? "/" : reference.url.pathExtension.lowercased()
        if let cached = icons[key] {
            return cached
        }
        let type: UTType = reference.isDirectory
            ? .folder
            : UTType(filenameExtension: key) ?? .data
        let icon = NSWorkspace.shared.icon(for: type)
        if icons.count >= 64 {
            icons.removeAll(keepingCapacity: true)
        }
        icons[key] = icon
        return icon
    }
}
