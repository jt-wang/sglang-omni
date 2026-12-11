import SwiftUI

/// Compact single-line status strip used above the tabs while the Voxt keyboard
/// session is active in the background.
///
/// Replaces multi-line system-blue banners with a quiet monochrome bar:
/// a small semantic dot (`live`), concise status label, and a compact action pill.
public struct VoxtLiveStrip: View {
    public let label: String
    public let actionTitle: String
    public let actionIdentifier: String?
    public let onAction: () -> Void

    @Environment(\.voxtTheme) private var theme

    public init(
        label: String,
        actionTitle: String,
        actionIdentifier: String? = nil,
        onAction: @escaping () -> Void
    ) {
        self.label = label
        self.actionTitle = actionTitle
        self.actionIdentifier = actionIdentifier
        self.onAction = onAction
    }

    public var body: some View {
        HStack(spacing: VoxtSpacing.sp2) {
            Circle()
                .fill(theme.colors.live.color)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            Text(label)
                .voxtText(.footnote)
                .foregroundStyle(theme.colors.textSecondary.color)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: VoxtSpacing.sp2)

            actionButton
        }
        .padding(.horizontal, VoxtSpacing.gutter)
        .padding(.vertical, VoxtSpacing.sp2)
        .background(theme.colors.card.color)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.colors.divider.color)
                .frame(height: VoxtBorder.hairline)
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        let button = Button(actionTitle, action: onAction)
            .buttonStyle(.voxt(.secondary, size: .compact))
        if let actionIdentifier {
            button.accessibilityIdentifier(actionIdentifier)
        } else {
            button
        }
    }
}

/// Semantic tone for inline notices.
public enum VoxtNoticeTone: Equatable, Sendable {
    case neutral
    case warning
    case error
}

/// Inline status, warning, or error notice.
///
/// Follows Voxt design rule #3: lead with plain user-actionable text,
/// and fold raw technical error details behind a quiet `info.circle` disclosure
/// rendered in monospaced text.
public struct VoxtNotice: View {
    public let tone: VoxtNoticeTone
    public let message: String
    public let detail: String?
    public let detailsAccessibilityLabel: String

    @State private var showDetail = false
    @Environment(\.voxtTheme) private var theme

    public init(
        tone: VoxtNoticeTone = .neutral,
        message: String,
        detail: String? = nil,
        detailsAccessibilityLabel: String = "Details"
    ) {
        self.tone = tone
        self.message = message
        self.detail = detail
        self.detailsAccessibilityLabel = detailsAccessibilityLabel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: VoxtSpacing.sp2) {
            HStack(alignment: .top, spacing: VoxtSpacing.sp2) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                Text(message)
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textPrimary.color)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                if let detail, !detail.isEmpty {
                    Button {
                        showDetail.toggle()
                    } label: {
                        Image(systemName: showDetail ? "info.circle.fill" : "info.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(theme.colors.textSecondary.color)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(detailsAccessibilityLabel)
                }
            }

            if showDetail, let detail, !detail.isEmpty {
                Text(detail)
                    .voxtText(.mono)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, VoxtSpacing.sp1)
            }
        }
        .padding(VoxtSpacing.sp3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: VoxtRadius.control, style: .continuous)
                .fill(backgroundFill)
        )
    }

    private var symbol: String {
        switch tone {
        case .neutral: return "info.circle"
        case .warning: return "exclamationmark.triangle"
        case .error: return "exclamationmark.circle"
        }
    }

    private var iconColor: Color {
        switch tone {
        case .neutral: return theme.colors.textSecondary.color
        case .warning: return theme.colors.warning.color
        case .error: return theme.colors.record.color
        }
    }

    private var backgroundFill: Color {
        switch tone {
        case .neutral: return theme.colors.card.color
        case .warning: return theme.colors.warningSoft.color
        case .error: return theme.colors.recordSoft.color
        }
    }
}
