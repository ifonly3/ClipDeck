import SwiftUI

struct ClipboardRowView: View {
    let item: ClipboardItem
    let isCopied: Bool
    var isSelected: Bool = false
    var searchQuery: ClipboardSearchQuery = ClipboardSearchQuery("")

    private var sourceAppInfo: SourceAppInfo? {
        SourceAppMetadataCache.shared.info(for: item.sourceAppBundleIdentifier)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            leadingPreview

            VStack(alignment: .leading, spacing: 3) {
                previewText
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 5) {
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.orange))
                            .accessibilityHidden(true)
                    }

                    if let appInfo = sourceAppInfo {
                        Image(nsImage: appInfo.icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 13, height: 13)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                            .accessibilityHidden(true)

                        Text(appInfo.name)
                            .lineLimit(1)

                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }

                    Text(item.timestampText)
                        .lineLimit(1)

                    if let captureNote = item.captureNote {
                        Image(systemName: "exclamationmark.triangle")
                            .help(captureNote)
                    }

                    if isCopied {
                        Label(L10n.string("已复制"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(L10n.string("选择后按回车，或使用“复制”操作"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var previewText: some View {
        if searchQuery.isEmpty {
            Text(item.preview)
        } else {
            Text(
                ClipboardSearchHighlighter.highlighted(
                    item.preview,
                    query: searchQuery,
                    isSelected: isSelected
                )
            )
        }
    }

    private var accessibilityLabel: String {
        let copyStatus = isCopied ? L10n.string("，已复制") : ""
        let pinStatus = item.isPinned ? L10n.string("，已置顶") : ""
        let label = L10n.string(
            "历史项目：%@，%@，%@%@",
            item.localizedContentType,
            item.preview,
            item.timestampText,
            copyStatus + pinStatus
        )
        return item.captureNote.map { label + "，" + $0 } ?? label
    }

    @ViewBuilder
    private var leadingPreview: some View {
        if let image = item.image {
            ZStack {
                ClipboardCheckerboardBackdrop(squareSize: 5)

                Image(nsImage: image.thumbnail)
                    .resizable()
                    .scaledToFit()
                    .padding(3)
            }
            .frame(width: 44, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
        } else if let files = item.files, let firstFile = files.references.first {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.quaternary)
                        .opacity(0.7)

                    Image(systemName: firstFile.systemImageName)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 44, height: 36)

                if files.references.count > 1 {
                    Text("\(files.references.count)")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(.tint, in: Capsule())
                        .offset(x: 2, y: 2)
                }
            }
            .frame(width: 44, height: 36)
            .accessibilityHidden(true)
        } else if let color = item.detectedColor {
            ZStack {
                if color.hasTransparency {
                    ClipboardCheckerboardBackdrop(squareSize: 5)
                }
                Rectangle()
                    .fill(color.swiftUIColor)
            }
            .frame(width: 44, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
            }
            .accessibilityHidden(true)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.quaternary)
                    .opacity(0.7)

                Image(systemName: item.systemImageName)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(item.webURL != nil && !isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .frame(width: 44, height: 36)
            .accessibilityHidden(true)
        }
    }
}
