import SwiftUI

/// Visual state of the shared monochrome Voxt voice orb.
public enum VoxtMicOrbState: Equatable, Sendable {
    case idle
    case recording(level: Float)
    case busy
    case disabled

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    public var isBusy: Bool {
        self == .busy
    }

    public var clampedLevel: CGFloat {
        if case .recording(let level) = self {
            return CGFloat(min(max(level, 0), 1))
        }
        return 0
    }
}

/// The signature monochrome Voxt voice control, unifying the main Voice screen
/// and the Voxt keyboard into one unmistakable physical instrument.
///
/// - Idle: high-contrast monochrome ink disc (`orbTop` -> `orbBottom`) framed by a hairline halo.
/// - Recording: red-orange (`record`) disc with a live audio-level pulse ring and crisp stop mark.
/// - Busy: calm monochrome ink disc with an `onInk` activity indicator.
public struct VoxtMicOrb: View {
    public var state: VoxtMicOrbState
    public var diameter: CGFloat
    public var accessibilityLabel: String
    public var action: () -> Void

    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        state: VoxtMicOrbState,
        diameter: CGFloat = 88,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) {
        self.state = state
        self.diameter = diameter
        self.accessibilityLabel = accessibilityLabel
        self.action = action
    }

    private var haloDiameter: CGFloat { diameter + 22 }
    private var frameDiameter: CGFloat { diameter + 40 }

    public var body: some View {
        Button(action: action) {
            ZStack {
                // Live level pulse ring (recording only)
                Circle()
                    .fill(theme.colors.recordSoft.color)
                    .frame(width: haloDiameter, height: haloDiameter)
                    .scaleEffect(state.isRecording ? 1.0 + (reduceMotion ? 0.08 : state.clampedLevel * 0.30) : 0.88)
                    .opacity(state.isRecording ? 1.0 : 0.0)
                    .animation(VoxtMotion.resolved(VoxtMotion.level, reduceMotion: reduceMotion), value: state.clampedLevel)

                // Crisp architectural outer hairline ring (idle / busy)
                Circle()
                    .strokeBorder(
                        state.isRecording ? theme.colors.record.opacity(0.28).color : theme.colors.orbHalo.color,
                        lineWidth: VoxtBorder.standard
                    )
                    .frame(width: haloDiameter, height: haloDiameter)

                // Core orb disc
                Circle()
                    .fill(discFill)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                state.isRecording ? Color.white.opacity(0.16) : theme.colors.orbRim.color,
                                lineWidth: 0.75
                            )
                    )
                    .shadow(
                        color: .black.opacity(theme.isDark ? 0.42 : 0.18),
                        radius: state.isRecording ? 10 : 14,
                        x: 0,
                        y: state.isRecording ? 4 : 6
                    )
                    .frame(width: diameter, height: diameter)

                // Center glyph
                glyph
            }
            .frame(width: frameDiameter, height: frameDiameter)
            .contentShape(Circle())
            .opacity(state == .disabled ? 0.42 : 1.0)
        }
        .buttonStyle(VoxtTactilePressStyle())
        .disabled(state.isBusy || state == .disabled)
        .animation(VoxtMotion.resolved(VoxtMotion.stage, reduceMotion: reduceMotion), value: state.isRecording)
        .accessibilityLabel(accessibilityLabel)
    }

    private var discFill: AnyShapeStyle {
        if state.isRecording {
            return AnyShapeStyle(theme.colors.record.color)
        }
        return AnyShapeStyle(
            LinearGradient(
                colors: [theme.colors.orbTop.color, theme.colors.orbBottom.color],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    @ViewBuilder
    private var glyph: some View {
        if state.isBusy {
            ProgressView()
                .tint(theme.colors.onInk.color)
        } else if state.isRecording {
            Image(systemName: "stop.fill")
                .font(.system(size: diameter * 0.30, weight: .semibold))
                .foregroundStyle(theme.colors.onRecord.color)
        } else {
            Image(systemName: "mic.fill")
                .font(.system(size: diameter * 0.34, weight: .medium))
                .foregroundStyle(theme.colors.onInk.color)
        }
    }
}
