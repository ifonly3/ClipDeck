import AppKit
import SwiftUI

struct ClipboardDetailView: View {
    let item: ClipboardItem
    let isCopied: Bool
    let searchQuery: ClipboardSearchQuery
    let onCopy: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void
    var onCopyPlainText: (() -> Void)? = nil

    private let textStats: ClipboardTextStats?
    @State private var usesMonospacedFont: Bool

    init(
        item: ClipboardItem,
        isCopied: Bool,
        searchQuery: ClipboardSearchQuery = ClipboardSearchQuery(""),
        onCopy: @escaping () -> Void,
        onTogglePin: @escaping () -> Void = {},
        onDelete: @escaping () -> Void,
        onCopyPlainText: (() -> Void)? = nil
    ) {
        self.item = item
        self.isCopied = isCopied
        self.searchQuery = searchQuery
        self.onCopy = onCopy
        self.onTogglePin = onTogglePin
        self.onDelete = onDelete
        self.onCopyPlainText = onCopyPlainText

        let hasTextPart = item.parts.contains {
            if case .text = $0 { return true }
            return false
        }
        if hasTextPart, let plainText = item.plainText {
            let stats = ClipboardTextStats(text: plainText)
            self.textStats = stats
            self._usesMonospacedFont = State(initialValue: stats.looksLikeCode)
        } else {
            self.textStats = nil
            self._usesMonospacedFont = State(initialValue: false)
        }
    }

    private var sourceAppInfo: SourceAppInfo? {
        SourceAppMetadataCache.shared.info(for: item.sourceAppBundleIdentifier)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            Divider()

            metadataBar

            if let captureNote = item.captureNote {
                Label(captureNote, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
            }

            if item.hasRichText {
                HStack(spacing: 8) {
                    Image(systemName: "textformat")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Text(L10n.string("已保留格式；下方显示文字预览。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    if let onCopyPlainText {
                        Button(L10n.string("复制为纯文本"), action: onCopyPlainText)
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            preview
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            keyboardHint
        }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Label(
                        item.localizedContentType,
                        systemImage: item.systemImageName
                    )
                    .font(.headline)

                    if item.isPinned {
                        Label(L10n.string("已置顶"), systemImage: "pin.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.orange.opacity(0.14), in: Capsule())
                    }
                }

                HStack(spacing: 5) {
                    if let appInfo = sourceAppInfo {
                        Image(nsImage: appInfo.icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 14, height: 14)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                            .accessibilityHidden(true)

                        Text(appInfo.name)
                            .lineLimit(1)

                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }

                    Text(item.timestampText)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if isCopied {
                Label(L10n.string("已复制"), systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.tint)
                    .accessibilityLabel(L10n.string("状态：已复制"))
            }

            if let url = item.webURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label(L10n.string("打开链接"), systemImage: "safari")
                }
                .help(url.absoluteString)
            } else if let files = item.files {
                Button {
                    revealInFinder(files.urls)
                } label: {
                    Label(L10n.string("在访达中显示"), systemImage: "folder")
                }
                .help(L10n.string("在访达中显示"))
            }

            Button(action: onTogglePin) {
                Image(systemName: item.isPinned ? "pin.slash" : "pin")
            }
            .help(item.isPinned ? L10n.string("取消置顶（⌘P）") : L10n.string("置顶此条历史（⌘P）"))
            .accessibilityLabel(item.isPinned ? L10n.string("取消置顶") : L10n.string("置顶"))

            Button(role: .destructive, action: onDelete) {
                Label(L10n.string("删除"), systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .help(L10n.string("删除此条历史（Delete，可撤销）"))
            .accessibilityHint(L10n.string("删除后可从编辑菜单撤销"))

            Button(action: onCopy) {
                Label(
                    isCopied ? L10n.string("再次复制") : L10n.string("复制"),
                    systemImage: "doc.on.doc"
                )
            }
            .buttonStyle(.borderedProminent)
            .help(L10n.string("复制到系统剪贴板（Return）"))
            .accessibilityHint(L10n.string("将内容复制到系统剪贴板"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var metadataBar: some View {
        HStack(spacing: 8) {
            if let textStats {
                Text(L10n.string("%lld 字符", Int64(textStats.characterCount)))
                Text(verbatim: "·").accessibilityHidden(true)
                Text(L10n.string("%lld 行", Int64(textStats.lineCount)))
                Text(verbatim: "·").accessibilityHidden(true)
                Text(textStats.formattedByteSize)
            } else if let image = item.image {
                Text(image.dimensionsText)
                Text(verbatim: "·").accessibilityHidden(true)
                Text(image.formatBadgeText)
                Text(verbatim: "·").accessibilityHidden(true)
                Text(image.formattedDataSize)
            } else if let files = item.files {
                Text(L10n.string("文件列表，共 %lld 项", Int64(files.references.count)))
            } else if item.isMultiPart {
                Text(L10n.string("一次复制 · %lld 项", Int64(item.parts.count)))
            }

            Spacer(minLength: 8)

            if textStats != nil {
                Toggle(isOn: $usesMonospacedFont) {
                    Label(
                        L10n.string("等宽字体"),
                        systemImage: "chevron.left.forwardslash.chevron.right"
                    )
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .help(L10n.string("切换等宽代码字体显示"))
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.28))
    }

    @ViewBuilder
    private var preview: some View {
        if item.isMultiPart {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Text(L10n.string("一次复制 · %lld 项", Int64(item.parts.count)))
                        .font(.headline)
                    ForEach(Array(item.parts.enumerated()), id: \.offset) { index, part in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L10n.string("第 %lld 项", Int64(index + 1)))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ClipboardPartPreview(
                                content: part,
                                searchQuery: searchQuery,
                                usesMonospacedFont: usesMonospacedFont
                            )
                        }
                        if index < item.parts.count - 1 { Divider() }
                    }
                }
                .padding(18)
            }
        } else {
            ScrollView {
                ClipboardPartPreview(
                    content: item.content,
                    searchQuery: searchQuery,
                    usesMonospacedFont: usesMonospacedFont
                )
                .padding(18)
            }
        }
    }

    private var keyboardHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "keyboard")
                .accessibilityHidden(true)
            Text(
                L10n.string("单击选择 · 双击复制 · ↑↓ 切换 · Return 复制 · Delete 删除 · Esc 关闭")
            )
            Text(verbatim: "· ⌘P")
                .accessibilityHidden(true)
            Text(L10n.string("置顶"))
                .accessibilityHidden(true)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            L10n.string(
                "操作：单击选择，双击复制，上下方向键切换，回车复制，删除键删除，Escape 关闭窗口"
            )
        )
    }

    private func revealInFinder(_ urls: [URL]) {
        let check = FileAvailability.check(urls)
        let available = urls.enumerated().compactMap { index, url in
            check.unavailableIndexes.contains(index) ? nil : url
        }
        guard !check.timedOut, !available.isEmpty else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(available)
    }
}

struct ClipboardDetailPlaceholderView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(L10n.string("选择一条历史以预览"))
                .font(.headline)

            Text(L10n.string("使用 ↑↓ 选择，按 Return 复制。"))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .accessibilityElement(children: .combine)
    }
}
