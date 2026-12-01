import SwiftUI

struct ClipboardWarningsView: View {
    let hotKeyError: String?
    let accessStatus: String?
    let storageWarning: String?
    let captureWarning: String?
    let isCompact: Bool
    let onRetryHotKey: () -> Void
    /// Lets a menu-bar popover close itself before Settings opens.
    var beforeOpeningSettings: () -> Void = {}

    var body: some View {
        if hasWarnings {
            VStack(spacing: isCompact ? 6 : 8) {
                if let hotKeyError {
                    WarningBanner(
                        message: hotKeyError,
                        systemImage: "keyboard.badge.exclamationmark",
                        isCompact: isCompact,
                        actionTitle: L10n.string("重试"),
                        actionHint: L10n.string("再次尝试启用全局快捷键"),
                        action: onRetryHotKey,
                        showsShortcutSettings: true,
                        beforeOpeningSettings: beforeOpeningSettings
                    )
                }

                if let accessStatus {
                    WarningBanner(
                        message: accessStatus,
                        systemImage: "lock.trianglebadge.exclamationmark",
                        isCompact: isCompact,
                        actionTitle: L10n.string("打开系统设置"),
                        action: { PasteboardAccess.openSettings() }
                    )
                }

                if let storageWarning {
                    WarningBanner(
                        message: storageWarning,
                        systemImage: "externaldrive.badge.exclamationmark",
                        isCompact: isCompact
                    )
                }

                if let captureWarning {
                    WarningBanner(
                        message: captureWarning,
                        systemImage: "photo.badge.exclamationmark",
                        isCompact: isCompact
                    )
                }
            }
            .padding(.horizontal, isCompact ? 0 : 14)
            .padding(.bottom, isCompact ? 0 : 10)
        }
    }

    private var hasWarnings: Bool {
        hotKeyError != nil
            || accessStatus != nil
            || storageWarning != nil
            || captureWarning != nil
    }
}

private struct WarningBanner: View {
    let message: String
    let systemImage: String
    let isCompact: Bool
    var actionTitle: String?
    var actionHint: String?
    var action: (() -> Void)?
    var showsShortcutSettings = false
    var beforeOpeningSettings: () -> Void = {}

    private var hasActions: Bool {
        (actionTitle != nil && action != nil) || showsShortcutSettings
    }

    var body: some View {
        Group {
            if isCompact && hasActions {
                VStack(alignment: .leading, spacing: 6) {
                    messageHeader

                    HStack(spacing: 8) {
                        actionButtons
                    }
                    .padding(.leading, 22)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    messageHeader
                    actionButtons
                }
            }
        }
        .padding(.horizontal, isCompact ? 8 : 10)
        .padding(.vertical, isCompact ? 6 : 8)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(.orange.opacity(0.22), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var messageHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if let actionTitle, let action {
            if let actionHint {
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .accessibilityHint(actionHint)
            } else {
                Button(actionTitle, action: action)
                    .controlSize(.small)
            }
        }
        if showsShortcutSettings {
            AppSettingsButton(
                title: L10n.string("更换快捷键…"),
                systemImage: nil,
                beforeOpen: beforeOpeningSettings
            )
            .controlSize(.small)
        }
    }
}
