import SwiftUI

/// Selectable style for `VoxtWaveform`.
public enum VoxtWaveformVariant: Equatable, Sendable, CaseIterable {
    /// 24-bar bell-curve monochrome live voice waveform (recording capsule).
    case bars
    /// 5-bar compact monochrome equalizer (inline strips and compact status).
    case mini
}

/// High-performance single-pass `Canvas` monochrome audio waveform shared between
/// `VoiceView` and `KeyboardView`.
public struct VoxtWaveform: View {
    public let levels: [Float]
    public var variant: VoxtWaveformVariant
    public var foregroundColor: Color?

    @Environment(\.voxtTheme) private var theme

    private static let barCount24 = 24
    private static let barCount5 = 5
    private static let envelopes24: [CGFloat] = (0..<barCount24).map { index in
        let distance = abs((CGFloat(index) + 0.5) / CGFloat(barCount24) - 0.5) * 2
        return max(0.32, 1 - distance * distance * 0.62)
    }
    private static let envelopes5: [CGFloat] = [0.55, 0.85, 1.0, 0.85, 0.55]

    public init(
        levels: [Float],
        variant: VoxtWaveformVariant = .bars,
        foregroundColor: Color? = nil
    ) {
        self.levels = levels
        self.variant = variant
        self.foregroundColor = foregroundColor
    }

    public var body: some View {
        let count = variant == .bars ? Self.barCount24 : Self.barCount5
        let barWidth: CGFloat = variant == .bars ? 3.2 : 2.5
        let envelopes = variant == .bars ? Self.envelopes24 : Self.envelopes5
        let fillColor = foregroundColor ?? theme.colors.onInk.color

        Canvas { context, size in
            guard count > 0, size.width > 0, size.height > 0 else { return }
            let spacing = count > 1 ? max(1.5, (size.width - CGFloat(count) * barWidth) / CGFloat(count - 1)) : 0
            let totalWidth = CGFloat(count) * barWidth + CGFloat(max(0, count - 1)) * spacing
            let startX = (size.width - totalWidth) / 2
            let minHeight: CGFloat = variant == .bars ? 4.5 : 3.5
            let maxHeight = max(minHeight, size.height)
            let radius = barWidth / 2

            for index in 0..<count {
                let sampleIndex = index - (count - levels.count)
                let raw: CGFloat = sampleIndex >= 0 && sampleIndex < levels.count
                    ? CGFloat(min(max(levels[sampleIndex], 0), 1))
                    : 0
                let boosted = pow(raw, 0.62)
                let shaped = boosted * envelopes[index]
                let barHeight = minHeight + (maxHeight - minHeight) * shaped
                let x = startX + CGFloat(index) * (barWidth + spacing)
                let rect = CGRect(x: x, y: (size.height - barHeight) / 2, width: barWidth, height: barHeight)
                context.opacity = 0.42 + 0.58 * shaped
                context.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(fillColor))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Restrained monochrome breathing dot indicating active capture.
public struct VoxtRecordingDot: View {
    public var diameter: CGFloat

    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    public init(diameter: CGFloat = 7) {
        self.diameter = diameter
    }

    public var body: some View {
        Circle()
            .fill(theme.colors.ink.color)
            .frame(width: diameter, height: diameter)
            .opacity(pulse ? 0.35 : 1.0)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .accessibilityHidden(true)
    }
}

/// Monospaced `m:ss` elapsed recording timer updating once per second.
public struct VoxtElapsedTimer: View {
    public let since: Date?

    @Environment(\.voxtTheme) private var theme

    public init(since: Date?) {
        self.since = since
    }

    public var body: some View {
        TimelineView(.periodic(from: since ?? .now, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(since ?? context.date)))
            Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(theme.colors.textSecondary.color)
        }
    }
}

/// Signature monochrome live-recording / processing capsule shared by `VoiceView` and `KeyboardView`.
///
/// Renders a crisp monochrome ink capsule with a live 24-bar monochrome waveform and subtle
/// audio-reactive halo while listening, or a clean spinner + stage title while processing.
public struct VoxtVoiceCaptureCapsule: View {
    public enum Mode: Equatable, Sendable {
        case recording(levels: [Float], level: Float)
        case processing(label: String)
    }

    public let mode: Mode
    public var width: CGFloat
    public var height: CGFloat
    public var accessibilityLabel: String
    public var action: () -> Void

    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        mode: Mode,
        width: CGFloat = 192,
        height: CGFloat = 72,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) {
        self.mode = mode
        self.width = width
        self.height = height
        self.accessibilityLabel = accessibilityLabel
        self.action = action
    }

    public var body: some View {
        let liveLevel: CGFloat = {
            if case .recording(_, let value) = mode, value.isFinite {
                return CGFloat(min(max(value, 0), 1))
            }
            return 0
        }()

        Button(action: action) {
            ZStack {
                if case .recording = mode {
                    Capsule()
                        .fill(theme.colors.orbHalo.color)
                        .frame(
                            width: width + 14 + (reduceMotion ? 0 : liveLevel * 14),
                            height: height + 14 + (reduceMotion ? 0 : liveLevel * 12)
                        )
                        .animation(VoxtMotion.resolved(VoxtMotion.level, reduceMotion: reduceMotion), value: liveLevel)
                }

                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [theme.colors.orbTop.color, theme.colors.orbBottom.color],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: width, height: height)
                    .overlay(
                        Capsule().strokeBorder(theme.colors.orbRim.color, lineWidth: VoxtBorder.standard)
                    )
                    .shadow(
                        color: Color.black.opacity(theme.isDark ? 0.42 : 0.16),
                        radius: 12,
                        y: 5
                    )

                switch mode {
                case .recording(let levels, _):
                    VoxtWaveform(levels: levels, variant: .bars, foregroundColor: theme.colors.onInk.color)
                        .frame(width: width - 36, height: height * 0.46)
                case .processing(let label):
                    HStack(spacing: VoxtSpacing.sp2) {
                        ProgressView()
                            .tint(theme.colors.onInk.color)
                            .controlSize(.small)
                        Text(label)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.colors.onInk.color)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, VoxtSpacing.sp3)
                }
            }
            .frame(width: width + 24, height: height + 22)
            .contentShape(Capsule())
        }
        .buttonStyle(VoxtTactilePressStyle())
        .accessibilityLabel(accessibilityLabel)
    }
}
