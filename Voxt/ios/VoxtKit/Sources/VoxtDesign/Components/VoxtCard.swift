import SwiftUI

/// Surface treatment for `VoxtCard`.
///
/// Mirrors desktop `Voxt/ui_tokens.go`: cards have a subtle fill OR a hairline border, never both.
public enum VoxtCardSurface: Equatable, Sendable {
    /// Quiet filled surface (`card` / `gray1`) with no outer stroke.
    case filled
    /// Transparent/canvas surface framed by a crisp hairline (`border`).
    case outlined
}

/// Quiet monochrome container for results, history cards, and grouped content.
public struct VoxtCard<Content: View>: View {
    public var surface: VoxtCardSurface
    public var padding: CGFloat
    public var radius: CGFloat
    @ViewBuilder public var content: () -> Content

    @Environment(\.voxtTheme) private var theme

    public init(
        surface: VoxtCardSurface = .filled,
        padding: CGFloat = VoxtSpacing.sp4,
        radius: CGFloat = VoxtRadius.card,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.surface = surface
        self.padding = padding
        self.radius = radius
        self.content = content
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if surface == .filled {
                    shape.fill(theme.colors.card.color)
                }
            }
            .overlay {
                if surface == .outlined {
                    shape.strokeBorder(theme.colors.border.color, lineWidth: VoxtBorder.standard)
                }
            }
    }
}

/// Quiet, restrained section header (`sectionHeader` typography, secondary tone).
public struct VoxtSectionHeader: View {
    public let title: String

    @Environment(\.voxtTheme) private var theme

    public init(_ title: String) {
        self.title = title
    }

    public var body: some View {
        Text(title)
            .voxtText(.sectionHeader)
            .foregroundStyle(theme.colors.textSecondary.color)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Compact monochrome pill badge for feature names, counts, or status labels.
public struct VoxtBadge: View {
    public let text: String
    public var symbol: String?

    @Environment(\.voxtTheme) private var theme

    public init(_ text: String, symbol: String? = nil) {
        self.text = text
        self.symbol = symbol
    }

    public var body: some View {
        HStack(spacing: VoxtSpacing.sp1) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            Text(text)
                .voxtText(.caption)
        }
        .foregroundStyle(theme.colors.textSecondary.color)
        .padding(.horizontal, VoxtSpacing.sp2)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: VoxtRadius.micro, style: .continuous)
                .fill(theme.colors.control.color)
        )
    }
}

/// Restrained empty state: one glyph, one short line, optional single action.
public struct VoxtEmptyState<Action: View>: View {
    public let symbol: String
    public let title: String
    public let message: String?
    @ViewBuilder public var action: () -> Action

    @Environment(\.voxtTheme) private var theme

    public init(
        symbol: String,
        title: String,
        message: String? = nil,
        @ViewBuilder action: @escaping () -> Action = { EmptyView() }
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.action = action
    }

    public var body: some View {
        VStack(spacing: VoxtSpacing.sp3) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(theme.colors.textMuted.color)
                .accessibilityHidden(true)
            Text(title)
                .voxtText(.cardTitle)
                .foregroundStyle(theme.colors.textPrimary.color)
                .multilineTextAlignment(.center)
            if let message, !message.isEmpty {
                Text(message)
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            action()
                .padding(.top, VoxtSpacing.sp1)
        }
        .padding(.horizontal, VoxtSpacing.sp6)
        .padding(.vertical, VoxtSpacing.sp8)
        .frame(maxWidth: .infinity)
    }
}
