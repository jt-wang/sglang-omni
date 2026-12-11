import SwiftUI

/// Visual hierarchy for buttons in Voxt mobile.
///
/// Rule 1 of the Voxt design system: each screen has at most one `.primary` (ink) button
/// for its single most important action; every other action steps down to `.secondary`,
/// `.subtle`, or `.ghost`. `.destructive` is reserved for irreversible delete / stop-recording actions.
public enum VoxtButtonRole: Equatable, Sendable {
    /// Filled monochrome ink pill (`#111111` light / `#f2f2f2` dark). One per screen.
    case primary
    /// Transparent fill with crisp hairline outline (`border`).
    case secondary
    /// Quiet filled neutral surface (`control`), no border.
    case subtle
    /// Plain text/icon control with no chrome until pressed.
    case ghost
    /// Red-orange (`record`) filled pill for destructive or stop-recording actions.
    case destructive
}

public enum VoxtButtonSize: Equatable, Sendable {
    /// Compact inline pill (34 pt min height) for secondary toolbars and banners.
    case compact
    /// Standard interactive pill (44 pt min height, Apple HIG touch target).
    case regular
    /// Full-width primary action pill (50 pt min height).
    case large

    var minHeight: CGFloat {
        switch self {
        case .compact: return 34
        case .regular: return VoxtSpacing.touchTarget
        case .large: return 50
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .compact: return VoxtSpacing.sp3
        case .regular: return VoxtSpacing.sp4
        case .large: return VoxtSpacing.sp5
        }
    }

    var font: Font {
        switch self {
        case .compact: return .system(.footnote, design: .default).weight(.medium)
        case .regular: return .system(.callout, design: .default).weight(.semibold)
        case .large: return .system(.body, design: .default).weight(.semibold)
        }
    }
}

/// Monochrome pill button style backed by `VoxtTheme`.
public struct VoxtButtonStyle: ButtonStyle {
    public var role: VoxtButtonRole
    public var size: VoxtButtonSize
    public var fullWidth: Bool

    @Environment(\.voxtTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        _ role: VoxtButtonRole = .secondary,
        size: VoxtButtonSize = .regular,
        fullWidth: Bool = false
    ) {
        self.role = role
        self.size = size
        self.fullWidth = fullWidth
    }

    public func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(size.font)
            .foregroundStyle(foreground(pressed: pressed))
            .padding(.horizontal, size.horizontalPadding)
            .frame(minHeight: size.minHeight)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(background(pressed: pressed))
            .overlay(border)
            .contentShape(Capsule())
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1.0)
            .animation(VoxtMotion.resolved(VoxtMotion.press, reduceMotion: reduceMotion), value: pressed)
    }

    private func foreground(pressed: Bool) -> Color {
        switch role {
        case .primary:
            return theme.colors.onInk.color
        case .secondary, .subtle, .ghost:
            return theme.colors.textPrimary.color
        case .destructive:
            return theme.colors.onRecord.color
        }
    }

    @ViewBuilder
    private func background(pressed: Bool) -> some View {
        switch role {
        case .primary:
            Capsule().fill(pressed ? theme.colors.inkPressed.color : theme.colors.ink.color)
        case .secondary:
            Capsule().fill(pressed ? theme.colors.control.color : Color.clear)
        case .subtle:
            Capsule().fill(pressed ? theme.colors.controlPressed.color : theme.colors.control.color)
        case .ghost:
            Capsule().fill(pressed ? theme.colors.control.color : Color.clear)
        case .destructive:
            Capsule().fill(pressed ? theme.colors.record.opacity(0.84).color : theme.colors.record.color)
        }
    }

    @ViewBuilder
    private var border: some View {
        if role == .secondary {
            Capsule().strokeBorder(theme.colors.border.color, lineWidth: VoxtBorder.standard)
        }
    }
}

/// Subtle tactile press feedback shared by dock keys and icon buttons.
public struct VoxtTactilePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(VoxtMotion.resolved(VoxtMotion.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

public extension ButtonStyle where Self == VoxtButtonStyle {
    static func voxt(
        _ role: VoxtButtonRole = .secondary,
        size: VoxtButtonSize = .regular,
        fullWidth: Bool = false
    ) -> VoxtButtonStyle {
        VoxtButtonStyle(role, size: size, fullWidth: fullWidth)
    }
}
