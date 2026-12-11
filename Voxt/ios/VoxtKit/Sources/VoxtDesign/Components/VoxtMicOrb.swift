import SwiftUI

/// Visual state of `VoxtMicOrb`.
public enum VoxtMicOrbState: Equatable, Sendable {
    /// Ready to start a recording (monochrome ink disc).
    case idle
    /// Actively capturing voice; `level` is normalized `0...1`.
    case recording(level: Float)
    /// Starting audio or running speech recognition / LLM composition.
    case busy

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    public var isBusy: Bool {
        self == .busy
    }

    public var clampedLevel: CGFloat {
        guard case .recording(let raw) = self, raw.isFinite else { return 0 }
        return CGFloat(min(max(raw, 0), 1))
    }
}

/// Selectable visual treatment for `VoxtMicOrb`.
public enum VoxtMicOrbStyle: Equatable, Sendable, CaseIterable {
    /// Pure monochrome ink disc with crisp subtle concentric ring.
    case monochrome
    /// Monochrome ink core framed inside a floating iOS 26/27 Liquid Glass lens ring.
    case glassRing
    /// Compact 48pt monochrome orb for tight inline bars (e.g. above software keyboard).
    case compact
}

/// The primary voice trigger shared between the iOS app (`VoiceView`) and keyboard (`KeyboardView`).
///
/// Strictly pure black / white / grey: never fills with orange-red or default iOS blue.
public struct VoxtMicOrb: View {
    public var state: VoxtMicOrbState
    public var style: VoxtMicOrbStyle
    public var diameter: CGFloat
    public var accessibilityLabel: String
    public var action: () -> Void

    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        state: VoxtMicOrbState,
        style: VoxtMicOrbStyle = .glassRing,
        diameter: CGFloat = 84,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) {
        self.state = state
        self.style = style
        self.diameter = style == .compact ? min(diameter, 48) : diameter
        self.accessibilityLabel = accessibilityLabel
        self.action = action
    }

    public var body: some View {
        let level = state.clampedLevel
        let haloDiameter = diameter + (style == .compact ? 10 : 20) + (reduceMotion ? 0 : level * 18)

        Button(action: action) {
            ZStack {
                if style == .glassRing {
                    Circle()
                        .fill(Color.clear)
                        .frame(width: diameter + 18, height: diameter + 18)
                        .voxtGlass(.regular, interactive: true, in: Circle())
                }

                // Audio-reactive monochrome halo (only expands while recording).
                Circle()
                    .fill(theme.colors.orbHalo.color)
                    .frame(width: haloDiameter, height: haloDiameter)
                    .opacity(state.isRecording ? (0.45 + 0.55 * level) : (style == .glassRing ? 0 : 0.7))
                    .animation(VoxtMotion.resolved(VoxtMotion.level, reduceMotion: reduceMotion), value: level)

                // Crisp monochrome core disc.
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [theme.colors.orbTop.color, theme.colors.orbBottom.color],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: diameter, height: diameter)
                    .overlay(
                        Circle().strokeBorder(theme.colors.orbRim.color, lineWidth: VoxtBorder.standard)
                    )
                    .shadow(
                        color: Color.black.opacity(theme.isDark ? 0.42 : 0.16),
                        radius: style == .compact ? 6 : 12,
                        y: style == .compact ? 2 : 5
                    )

                glyph
            }
            .frame(width: diameter + (style == .compact ? 12 : 28), height: diameter + (style == .compact ? 12 : 28))
            .contentShape(Circle())
        }
        .buttonStyle(VoxtTactilePressStyle())
        .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private var glyph: some View {
        switch state {
        case .idle:
            Image(systemName: "mic.fill")
                .font(.system(size: diameter * 0.34, weight: .semibold))
                .foregroundStyle(theme.colors.onInk.color)
        case .recording:
            Image(systemName: "stop.fill")
                .font(.system(size: diameter * 0.28, weight: .bold))
                .foregroundStyle(theme.colors.onInk.color)
        case .busy:
            ProgressView()
                .tint(theme.colors.onInk.color)
                .controlSize(style == .compact ? .small : .regular)
        }
    }
}
