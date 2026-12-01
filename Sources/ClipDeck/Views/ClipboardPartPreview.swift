import AppKit
import SwiftUI

/// Subtle adaptive checkerboard backdrop so white, black, or translucent
/// assets remain legible in both Light and Dark Mode.
struct ClipboardCheckerboardBackdrop: View {
    var squareSize: CGFloat = 8

    var body: some View {
        Canvas { context, size in
            let step = max(4, squareSize)
            let baseRect = CGRect(origin: .zero, size: size)
            context.fill(Path(baseRect), with: .color(Color(nsColor: .controlBackgroundColor)))

            var tintPath = Path()
            let columns = Int(ceil(size.width / step))
            let rows = Int(ceil(size.height / step))
            for row in 0..<rows {
                for column in 0..<columns where (row + column).isMultiple(of: 2) {
                    let rect = CGRect(
                        x: CGFloat(column) * step,
                        y: CGFloat(row) * step,
                        width: min(step, size.width - CGFloat(column) * step),
                        height: min(step, size.height - CGFloat(row) * step)
                    )
                    tintPath.addRect(rect)
                }
            }
            context.fill(tintPath, with: .color(Color.primary.opacity(0.055)))
        }
        .accessibilityHidden(true)
    }
}

/// Displays a saved part without deciding which clipboard formats to preserve.
struct ClipboardPartPreview: View {
    private static let maximumRenderedCharacters = 8_000

    let content: ClipboardItem.Content
    var searchQuery: ClipboardSearchQuery = ClipboardSearchQuery("")
    var usesMonospacedFont: Bool = false

    @ViewBuilder
    var body: some View {
        switch content {
        case .text(let text):
            VStack(alignment: .leading, spacing: 12) {
                if let detectedColor = DetectedClipboardColor.detect(in: text) {
                    colorSwatchCard(for: detectedColor)
                }

                if text.allSatisfy(\.isWhitespace) {
                    Text(L10n.string("空白文本 · %lld 个字符", Int64(text.count)))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    textBody(for: text)
                }
            }
        case .image(let image):
            VStack(spacing: 12) {
                ZStack {
                    ClipboardCheckerboardBackdrop(squareSize: 9)

                    Image(nsImage: image.preview)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .padding(12)
                }
                .frame(maxWidth: 520, maxHeight: 380)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.quaternary, lineWidth: 1)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.string("图片预览，%@", image.dimensionsText))

                Text(verbatim: "\(image.dimensionsText) · \(image.formatBadgeText) · \(image.formattedDataSize)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        case .files(let files):
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(files.references, id: \.url) { file in
                    HStack(spacing: 12) {
                        Image(systemName: file.systemImageName)
                            .font(.system(size: 26))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(file.displayName)
                                .fontWeight(.medium)
                                .textSelection(.enabled)
                            Text(file.url.deletingLastPathComponent().path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }

                        Spacer(minLength: 8)

                        Button {
                            revealFileInFinder(file.url)
                        } label: {
                            Image(systemName: "arrow.right.circle")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(L10n.string("在访达中显示"))
                        .accessibilityLabel(L10n.string("在访达中显示"))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .accessibilityLabel(L10n.string("文件列表，共 %lld 项", Int64(files.references.count)))
        }
    }

    @ViewBuilder
    private func textBody(for text: String) -> some View {
        let rendered = Self.renderedPreviewText(for: text)
        let highlighted = ClipboardSearchHighlighter.highlighted(rendered, query: searchQuery)

        if usesMonospacedFont {
            Text(highlighted)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(12)
                .background(
                    .quaternary.opacity(0.45),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.quaternary, lineWidth: 1)
                }
                .accessibilityLabel(L10n.string("文字内容"))
        } else {
            Text(highlighted)
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .accessibilityLabel(L10n.string("文字内容"))
        }
    }

    private func colorSwatchCard(for color: DetectedClipboardColor) -> some View {
        HStack(spacing: 12) {
            ZStack {
                if color.hasTransparency {
                    ClipboardCheckerboardBackdrop(squareSize: 6)
                }
                Rectangle()
                    .fill(color.swiftUIColor)
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(color.hexString)
                    .font(.subheadline.monospaced().weight(.semibold))
                    .textSelection(.enabled)
                Text(color.rgbString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func revealFileInFinder(_ url: URL) {
        let check = FileAvailability.check([url])
        guard check.unavailableIndexes.isEmpty, !check.timedOut else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static func renderedPreviewText(for text: String) -> String {
        guard text.utf8.count > maximumRenderedCharacters,
              let cutoff = text.index(
                  text.startIndex,
                  offsetBy: maximumRenderedCharacters,
                  limitedBy: text.endIndex
              ),
              cutoff < text.endIndex else {
            return text
        }
        return String(text[..<cutoff]) + "\n…"
    }
}
