import AppKit
import SwiftUI

struct ContentView: View {
    private enum FocusArea: Hashable {
        case search
        case history
    }

    private struct ScrollTarget: Equatable {
        let requestID = UUID()
        let itemID: ClipboardItem.ID
    }

    @EnvironmentObject private var store: ClipboardStore
    @EnvironmentObject private var windowCoordinator: WindowCoordinator
    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    @ObservedObject var hotKeyManager: GlobalHotKeyManager

    @State private var searchText = ""
    @State private var selectedCategory: ClipboardCategoryFilter = .all
    /// Filtered once per search, category, or history change instead of on every render.
    @State private var cachedVisibleItems: [ClipboardItem]?
    @State private var selectedItemID: ClipboardItem.ID?
    @State private var lastSelectedIndex: Int?
    @State private var programmaticScrollTarget: ScrollTarget?
    @State private var searchFocusRequestID = UUID()
    @State private var handledPresentationID: UUID?
    @FocusState private var focusedArea: FocusArea?

    private var currentSearchQuery: ClipboardSearchQuery {
        ClipboardSearchQuery(searchText)
    }

    private var isFiltering: Bool {
        !currentSearchQuery.isEmpty || selectedCategory != .all
    }

    private var visibleItems: [ClipboardItem] {
        cachedVisibleItems ?? store.filteredItems(matching: searchText, category: selectedCategory)
    }

    private var selectedItem: ClipboardItem? {
        guard let selectedItemID else {
            return nil
        }
        return visibleItems.first { $0.id == selectedItemID }
    }

    private var availableCategories: [ClipboardCategoryFilter] {
        var categories: [ClipboardCategoryFilter] = [.all]
        if store.items.contains(where: \.isPinned) || selectedCategory == .pinned {
            categories.append(.pinned)
        }
        categories.append(contentsOf: [.text, .images, .files, .links])
        return categories
    }

    var body: some View {
        VStack(spacing: 0) {
            unifiedTopBar

            ClipboardWarningsView(
                hotKeyError: hotKeyManager.errorMessage,
                accessStatus: store.accessStatus,
                storageWarning: store.storageWarning,
                captureWarning: store.captureWarning,
                isCompact: false,
                onRetryHotKey: { hotKeyManager.retry() }
            )

            Divider()

            if visibleItems.isEmpty {
                EmptyStateView(
                    isSearching: isFiltering,
                    isMonitoring: store.isMonitoring,
                    onClearSearch: clearSearchAndFilters,
                    onStartMonitoring: { store.isMonitoring = true }
                )
            } else {
                historyBrowser
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 640, minHeight: 440)
        .background {
            WindowKeyboardBridge(
                onEscape: handleEscape,
                onMoveUp: visibleItems.isEmpty ? nil : selectPreviousItem,
                onMoveDown: visibleItems.isEmpty ? nil : selectNextItem,
                onReturn: selectedItem == nil ? nil : copySelectedItem,
                onCommandNumber: copyItemAtCommandNumber,
                onTogglePin: selectedItem == nil ? nil : togglePinSelectedItem
            )
            .frame(width: 0, height: 0)
        }
        .background {
            if #available(macOS 14.0, *) {
                SettingsOpenerRegistration()
            }
        }
        .confirmationDialog(
            L10n.string("清空所有历史？"),
            isPresented: $store.isClearConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button(clearHistoryButtonTitle, role: .destructive) {
                clearHistory()
            }
            Button(L10n.string("取消"), role: .cancel) {}
        } message: {
            Text(L10n.string("此操作无法撤销，但不会影响当前系统剪贴板。"))
        }
        .onAppear {
            windowCoordinator.registerMainWindowOpener { openWindow(id: "main") }
            store.startMonitoring()
            refreshVisibleItems(from: store.items, preferFirstWhenMissing: true)
            handleWindowPresented()
        }
        .onChange(of: searchText) { _ in
            refreshVisibleItems(from: store.items, preferFirstWhenMissing: true)
        }
        .onChange(of: selectedCategory) { _ in
            refreshVisibleItems(from: store.items, preferFirstWhenMissing: true)
        }
        // `$items` publishes the new value before the property changes.
        .onReceive(store.$items) { items in
            if selectedCategory == .pinned && !items.contains(where: \.isPinned) {
                selectedCategory = .all
            }
            refreshVisibleItems(from: items, preferFirstWhenMissing: false)
        }
        .onDeleteCommand(perform: deleteSelectedItem)
        .onReceive(NotificationCenter.default.publisher(for: .clipDeckMainWindowPresented)) { _ in
            handleWindowPresented()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) {
            notification in
            guard let window = notification.object as? NSWindow,
                  WindowCoordinator.isMainWindow(window) else {
                return
            }
            store.isClearConfirmationPresented = false
            windowCoordinator.forgetPreviousApplication()
        }
    }

    private var clearHistoryButtonTitle: String {
        if store.items.count == 1 {
            return L10n.string("清空 1 条历史")
        }
        return L10n.string("清空 %lld 条历史", Int64(store.items.count))
    }

    private var statusText: String {
        let recordingStatus = store.isMonitoring
            ? L10n.string("正在记录文字、图片与文件")
            : L10n.string("记录已暂停")
        if hotKeyManager.errorMessage != nil {
            return L10n.string("%@ · 全局快捷键不可用", recordingStatus)
        }
        guard let shortcut = hotKeyManager.shortcutDescription else {
            return L10n.string("%@ · 全局快捷键已关闭", recordingStatus)
        }
        return L10n.string("%@ · 全局唤起 %@", recordingStatus, shortcut)
    }

    private var unifiedTopBar: some View {
        VStack(spacing: 0) {
            titleBarStrip

            controlAndSearchBar

            if !store.items.isEmpty || selectedCategory != .all {
                categoryFilterBar
            }
        }
        .background(.bar)
    }

    /// Occupies the 30pt hidden-titlebar band next to the native macOS traffic lights.
    /// Keeping only non-interactive status indicators here preserves native window dragging
    /// across the entire top strip without intercepting control clicks.
    private var titleBarStrip: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(store.isMonitoring ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            Text(L10n.string("剪贴板历史"))
                .font(.subheadline.weight(.semibold))

            Text(AppVersion.current.shortLabel)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .help(AppVersion.current.displayText)

            Spacer(minLength: 12)

            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel(L10n.string("状态：%@", statusText))
        }
        .frame(height: 30)
        .padding(.leading, 78)
        .padding(.trailing, 14)
    }

    private var controlAndSearchBar: some View {
        HStack(spacing: 8) {
            searchField

            historyNavigationButtons

            Button {
                store.isMonitoring.toggle()
            } label: {
                Label(
                    store.isMonitoring
                        ? L10n.string("暂停记录")
                        : L10n.string("开始记录"),
                    systemImage: store.isMonitoring ? "pause.fill" : "play.fill"
                )
            }
            .help(
                store.isMonitoring
                    ? L10n.string("暂停记录新的剪贴板内容")
                    : L10n.string("开始记录新的剪贴板内容")
            )

            AppSettingsButton(
                title: L10n.string("设置"),
                systemImage: "gearshape"
            )
            .labelStyle(.iconOnly)
            .help(L10n.string("打开 ClipDeck 设置"))

            Button {
                store.isClearConfirmationPresented = true
            } label: {
                Label(L10n.string("清空历史"), systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .disabled(store.items.isEmpty)
            .help(L10n.string("清空所有历史"))
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(availableCategories) { category in
                    CategoryFilterChip(
                        category: category,
                        count: itemCount(for: category),
                        isSelected: selectedCategory == category,
                        action: {
                            selectedCategory = category
                        }
                    )
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("分类筛选"))
    }

    private func itemCount(for category: ClipboardCategoryFilter) -> Int {
        if category == .all {
            return store.items.count
        }
        return store.items.reduce(0) { count, item in
            category.matches(item) ? count + 1 : count
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Button {
                focusedArea = .search
            } label: {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)
            .help(L10n.string("搜索历史（⌘F）"))
            .accessibilityLabel(L10n.string("聚焦搜索历史"))

            TextField(L10n.string("搜索历史"), text: $searchText)
                .textFieldStyle(.plain)
                .focused($focusedArea, equals: .search)
                .help(L10n.string("多个关键词用空格分隔，需全部匹配"))
                .accessibilityLabel(L10n.string("搜索剪贴板历史"))
                .accessibilityHint(L10n.string("输入关键词筛选，按上下方向键选择结果"))

            if isFiltering {
                Text(verbatim: "\(visibleItems.count) / \(store.items.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .accessibilityLabel(
                        L10n.string(
                            "匹配 %lld / %lld 条",
                            Int64(visibleItems.count),
                            Int64(store.items.count)
                        )
                    )
            }

            if !searchText.isEmpty {
                Button(action: clearSearchOnly) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.string("清除搜索"))
                .accessibilityLabel(L10n.string("清除搜索"))
            }
        }
        .padding(.horizontal, 9)
        .frame(minWidth: 200, maxWidth: .infinity, minHeight: 30)
        .background(.quaternary.opacity(0.85), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var historyNavigationButtons: some View {
        HStack(spacing: 3) {
            Button(action: selectPreviousItem) {
                Image(systemName: "chevron.up")
            }
            .disabled(!canSelectPreviousItem)
            .help(L10n.string("上一条（↑）"))
            .accessibilityLabel(L10n.string("选择上一条历史"))

            Button(action: selectNextItem) {
                Image(systemName: "chevron.down")
            }
            .disabled(!canSelectNextItem)
            .help(L10n.string("下一条（↓）"))
            .accessibilityLabel(L10n.string("选择下一条历史"))
        }
    }

    private var historyBrowser: some View {
        HSplitView {
            historyList
                .frame(minWidth: 245, idealWidth: 285, maxWidth: 345, maxHeight: .infinity)

            Group {
                if let selectedItem {
                    ClipboardDetailView(
                        item: selectedItem,
                        isCopied: store.lastCopiedItemID == selectedItem.id,
                        searchQuery: currentSearchQuery,
                        onCopy: { copy(selectedItem) },
                        onTogglePin: { togglePin(selectedItem) },
                        onDelete: { delete(selectedItem) },
                        onCopyPlainText: { copy(selectedItem, plainTextOnly: true) }
                    )
                    .id(selectedItem.id)
                } else {
                    ClipboardDetailPlaceholderView()
                }
            }
            .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var historyList: some View {
        let query = currentSearchQuery
        return ScrollViewReader { proxy in
            List(selection: $selectedItemID) {
                ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                    HistoryRow(
                        item: item,
                        index: index,
                        searchQuery: query,
                        isSelected: selectedItemID == item.id,
                        isCopied: store.lastCopiedItemID == item.id,
                        onSelect: { select(item) },
                        onCopy: { copy(item) },
                        onCopyPlainText: { copy(item, plainTextOnly: true) },
                        onTogglePin: { togglePin(item) },
                        onDelete: { delete(item) }
                    )
                    .tag(item.id)
                    .id(item.id)
                }
            }
            .listStyle(.inset)
            .focused($focusedArea, equals: .history)
            .accessibilityLabel(L10n.string("剪贴板历史列表"))
            .onChange(of: programmaticScrollTarget) { target in
                guard let target else {
                    return
                }
                proxy.scrollTo(target.itemID)
            }
            .onChange(of: selectedItemID) { _ in
                lastSelectedIndex = selectedIndex
            }
        }
    }

    private var selectedIndex: Int? {
        guard let selectedItemID else { return nil }
        return visibleItems.firstIndex { $0.id == selectedItemID }
    }

    private var canSelectPreviousItem: Bool {
        guard let index = selectedIndex else {
            return false
        }
        return index > 0
    }

    private var canSelectNextItem: Bool {
        let items = visibleItems
        guard let index = selectedIndex else {
            return !items.isEmpty
        }
        return index < items.count - 1
    }

    private func selectPreviousItem() {
        moveSelection(by: -1)
    }

    private func selectNextItem() {
        moveSelection(by: 1)
    }

    private func moveSelection(by offset: Int) {
        searchFocusRequestID = UUID()
        let items = visibleItems
        guard !items.isEmpty else {
            selectedItemID = nil
            lastSelectedIndex = nil
            return
        }

        guard let currentIndex = selectedIndex else {
            let firstID = items.first?.id
            selectedItemID = firstID
            lastSelectedIndex = 0
            requestProgrammaticScroll(to: firstID)
            focusedArea = .history
            return
        }
        let destination = min(max(0, currentIndex + offset), items.count - 1)
        let targetID = items[destination].id
        selectedItemID = targetID
        lastSelectedIndex = destination
        requestProgrammaticScroll(to: targetID)
        focusedArea = .history
    }

    private func select(_ item: ClipboardItem, scrollToSelection: Bool = false) {
        searchFocusRequestID = UUID()
        selectedItemID = item.id
        lastSelectedIndex = visibleItems.firstIndex { $0.id == item.id }
        if scrollToSelection {
            requestProgrammaticScroll(to: item.id)
        }
        focusedArea = .history
    }

    private func requestProgrammaticScroll(to itemID: ClipboardItem.ID?) {
        guard let itemID else {
            programmaticScrollTarget = nil
            return
        }
        programmaticScrollTarget = ScrollTarget(itemID: itemID)
    }

    private func refreshVisibleItems(
        from items: [ClipboardItem],
        preferFirstWhenMissing: Bool
    ) {
        let categoryMatches = selectedCategory == .all ? items : items.filter(selectedCategory.matches)
        cachedVisibleItems = currentSearchQuery.filter(categoryMatches)
        stabilizeSelection(preferFirstWhenMissing: preferFirstWhenMissing)
    }

    private func stabilizeSelection(preferFirstWhenMissing: Bool) {
        let items = visibleItems
        guard !items.isEmpty else {
            selectedItemID = nil
            lastSelectedIndex = nil
            return
        }

        if let selectedItemID,
           let currentIndex = items.firstIndex(where: { $0.id == selectedItemID }) {
            lastSelectedIndex = currentIndex
            return
        }

        if !preferFirstWhenMissing, let previousIndex = lastSelectedIndex {
            let clampedIndex = min(max(0, previousIndex), items.count - 1)
            selectedItemID = items[clampedIndex].id
            lastSelectedIndex = clampedIndex
            return
        }

        selectedItemID = items.first?.id
        lastSelectedIndex = 0
        if preferFirstWhenMissing {
            requestProgrammaticScroll(to: selectedItemID)
        }
    }

    private func copySelectedItem() {
        guard let item = selectedItem ?? visibleItems.first else {
            return
        }
        copy(item)
    }

    private func copyItemAtCommandNumber(_ number: Int) {
        let index = number - 1
        let items = visibleItems
        guard items.indices.contains(index) else {
            return
        }
        let item = items[index]
        requestProgrammaticScroll(to: item.id)
        copy(item)
    }

    private func togglePinSelectedItem() {
        guard let item = selectedItem else {
            return
        }
        togglePin(item)
    }

    private func togglePin(_ item: ClipboardItem) {
        let targetID = item.id
        let isNowPinned = store.togglePin(item)
        selectedItemID = targetID
        lastSelectedIndex = visibleItems.firstIndex { $0.id == targetID }
        requestProgrammaticScroll(to: targetID)
        announce(isNowPinned ? L10n.string("已置顶") : L10n.string("已取消置顶"))
    }

    private func copy(_ item: ClipboardItem, plainTextOnly: Bool = false) {
        selectedItemID = item.id
        lastSelectedIndex = visibleItems.firstIndex { $0.id == item.id }
        guard store.copy(item, plainTextOnly: plainTextOnly) else {
            announce(L10n.string("复制失败"))
            return
        }
        announce(plainTextOnly ? L10n.string("文字已复制") : item.localizedCopiedAnnouncement)
        windowCoordinator.returnToPreviousApplicationIfNeeded()
    }

    private func deleteSelectedItem() {
        guard focusedArea == .history, let selectedItem else {
            return
        }
        delete(selectedItem)
    }

    private func delete(_ item: ClipboardItem) {
        guard store.index(of: item) != nil else {
            return
        }

        let items = visibleItems
        let visibleIndex = items.firstIndex(where: { $0.id == item.id })
        let nextSelection = visibleIndex.flatMap { index -> ClipboardItem.ID? in
            if index + 1 < items.endIndex {
                return items[index + 1].id
            }
            if index > items.startIndex {
                return items[index - 1].id
            }
            return nil
        }
        let deletingCurrentSelection = selectedItemID == item.id || selectedItemID == nil

        if deletingCurrentSelection {
            selectedItemID = nextSelection
        }
        store.delete(item, undoManager: undoManager)
        if deletingCurrentSelection {
            selectedItemID = nextSelection
            lastSelectedIndex = selectedIndex
        }
        announce(store.lastDeletionCanBeUndone
            ? L10n.string("已删除，可从编辑菜单撤销")
            : L10n.string("已删除"))

        let hasRemainingSelection = selectedItemID != nil
        DispatchQueue.main.async {
            if hasRemainingSelection {
                focusedArea = .history
            } else if !searchText.isEmpty {
                focusedArea = .search
            } else {
                focusedArea = nil
                if WindowCoordinator.isMainWindow(NSApp.keyWindow) {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
            }
        }
    }

    private func clearHistory() {
        store.clearHistory()
        selectedCategory = .all
        selectedItemID = nil
        lastSelectedIndex = nil
        focusedArea = .search
        announce(L10n.string("剪贴板历史已清空"))
    }

    private func clearSearchOnly() {
        searchText = ""
        refreshVisibleItems(from: store.items, preferFirstWhenMissing: true)
        focusedArea = .search
    }

    private func clearSearchAndFilters() {
        searchText = ""
        selectedCategory = .all
        refreshVisibleItems(from: store.items, preferFirstWhenMissing: true)
        focusedArea = .search
    }

    private func closeWindow() {
        windowCoordinator.returnToPreviousApplication(closeKeyWindow: true)
    }

    private func handleEscape() {
        if store.isClearConfirmationPresented {
            store.isClearConfirmationPresented = false
        } else if !searchText.isEmpty || selectedCategory != .all {
            clearSearchAndFilters()
        } else {
            closeWindow()
        }
    }

    private func handleWindowPresented() {
        // A new window can report both onAppear and the presentation notification.
        // Handle that request once so the second callback cannot steal row focus.
        guard handledPresentationID != windowCoordinator.presentationID else { return }
        handledPresentationID = windowCoordinator.presentationID
        let requestedID = windowCoordinator.takeRequestedItemID()
        searchText = ""
        selectedCategory = .all
        refreshVisibleItems(from: store.items, preferFirstWhenMissing: true)

        if let requestedID,
           let item = store.items.first(where: { $0.id == requestedID }) {
            select(item, scrollToSelection: true)
        } else {
            let topID = visibleItems.first?.id
            selectedItemID = topID
            lastSelectedIndex = topID == nil ? nil : 0
            requestProgrammaticScroll(to: topID)
            scheduleSearchFocus()
        }
    }

    private func scheduleSearchFocus() {
        let requestID = UUID()
        searchFocusRequestID = requestID

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard searchFocusRequestID == requestID,
                  WindowCoordinator.isMainWindow(NSApp.keyWindow) else {
                return
            }
            focusedArea = .search
        }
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
}

private struct CategoryFilterChip: View {
    let category: ClipboardCategoryFilter
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: category.systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(chipIconStyle)
                    .accessibilityHidden(true)

                Text(category.localizedTitle)
                    .font(.caption.weight(isSelected ? .semibold : .regular))

                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.86)) : AnyShapeStyle(.tertiary))
                }
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background {
                Capsule()
                    .fill(chipBackgroundStyle)
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var chipIconStyle: AnyShapeStyle {
        if isSelected {
            return AnyShapeStyle(.white)
        }
        if category == .pinned {
            return AnyShapeStyle(.orange)
        }
        return AnyShapeStyle(.secondary)
    }

    private var chipBackgroundStyle: AnyShapeStyle {
        if isSelected {
            return AnyShapeStyle(.tint)
        }
        if isHovered {
            return AnyShapeStyle(.quaternary)
        }
        return AnyShapeStyle(.quaternary.opacity(0.55))
    }
}

/// One history row. Hover state lives here, so moving the pointer across the
/// list redraws a single row instead of the whole window.
private struct HistoryRow: View {
    let item: ClipboardItem
    let index: Int
    let searchQuery: ClipboardSearchQuery
    let isSelected: Bool
    let isCopied: Bool
    let onSelect: () -> Void
    let onCopy: () -> Void
    let onCopyPlainText: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            ClipboardRowView(
                item: item,
                isCopied: isCopied,
                isSelected: isSelected,
                searchQuery: searchQuery
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // Double-click copies; the simultaneous single tap still selects
            // immediately instead of waiting for the double-click timeout.
            .onTapGesture(count: 2, perform: onCopy)
            .simultaneousGesture(TapGesture().onEnded { onSelect() })
            .accessibilityAction(named: Text(L10n.string("复制")), onCopy)

            ZStack(alignment: .trailing) {
                if !isHovered && !isSelected && index < 9 {
                    Text(verbatim: "⌘\(index + 1)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }

                HStack(spacing: 2) {
                    Button(action: onTogglePin) {
                        Image(systemName: item.isPinned ? "pin.slash" : "pin")
                            .font(.system(size: 11))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .help(item.isPinned ? L10n.string("取消置顶（⌘P）") : L10n.string("置顶此条历史（⌘P）"))
                    .accessibilityLabel(item.isPinned ? L10n.string("取消置顶") : L10n.string("置顶"))

                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.string("删除此条历史（可撤销）"))
                    .accessibilityLabel(L10n.string("删除：%@", item.preview))
                    .accessibilityHint(L10n.string("删除后可从编辑菜单撤销"))
                }
                .opacity(isHovered || isSelected ? 0.88 : 0)
                .allowsHitTesting(isHovered || isSelected)
            }
            .frame(width: 40, alignment: .trailing)
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(item.localizedCopyActionTitle, action: onCopy)

            if item.hasRichText {
                Button(L10n.string("复制为纯文本"), action: onCopyPlainText)
            }

            if let url = item.webURL {
                Button(L10n.string("打开链接")) {
                    NSWorkspace.shared.open(url)
                }
            }

            Button(
                item.isPinned ? L10n.string("取消置顶") : L10n.string("置顶"),
                action: onTogglePin
            )

            Divider()

            Button(L10n.string("删除"), role: .destructive, action: onDelete)
        }
    }
}
