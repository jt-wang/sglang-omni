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

/// Silky 60/120 fps Siri-style monochrome silver-pearl fluid harmonic wave driven by
/// `TimelineView(.animation)` and single-pass `Canvas` (zero SwiftUI layout thrashing).
public struct VoxtSiriWave: View {
    public let level: Float
    public var foregroundColor: Color?

    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var smoother = LevelSmoother()

    public init(level: Float, foregroundColor: Color? = nil) {
        self.level = level
        self.foregroundColor = foregroundColor
    }

    public var body: some View {
        let baseColor = foregroundColor ?? theme.colors.onInk.color
        let target = level.isFinite ? Double(min(max(level, 0), 1)) : 0

        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            let smooth = smoother.advance(target: target, time: t)

            Canvas { context, size in
                guard size.width > 4, size.height > 4 else { return }
                let midY = size.height / 2
                let maxAmp = size.height * 0.44
                let active = pow(smooth, 0.58)
                // Keep a gentle living breath even during brief pauses between words.
                let baseAmp = maxAmp * (0.14 + 0.86 * active)
                let steps = 48

                struct Ribbon {
                    let freq: Double
                    let speed: Double
                    let phase: Double
                    let scale: Double
                    let opacity: Double
                    let lineWidth: CGFloat
                    let fill: Bool
                }

                // 4 layered silver-pearl harmonic ribbons (pure monochrome glass depth).
                let ribbons: [Ribbon] = [
                    Ribbon(freq: 1.85, speed: 3.1, phase: 0.0, scale: 0.72, opacity: 0.22, lineWidth: 1.5, fill: true),
                    Ribbon(freq: 2.60, speed: -4.2, phase: 1.3, scale: 0.88, opacity: 0.36, lineWidth: 1.8, fill: true),
                    Ribbon(freq: 3.35, speed: 5.4, phase: 2.5, scale: 1.00, opacity: 0.62, lineWidth: 2.2, fill: false),
                    Ribbon(freq: 2.15, speed: 4.0, phase: 4.1, scale: 0.94, opacity: 0.94, lineWidth: 2.4, fill: false),
                ]

                for ribbon in ribbons {
                    var path = Path()
                    if ribbon.fill {
                        // Symmetrical closed fluid ribbon (upper + mirrored lower envelope).
                        var upperPoints: [CGPoint] = []
                        var lowerPoints: [CGPoint] = []
                        upperPoints.reserveCapacity(steps + 1)
                        lowerPoints.reserveCapacity(steps + 1)
                        for i in 0...steps {
                            let u = Double(i) / Double(steps)
                            let x = CGFloat(u) * size.width
                            // Smooth raised-cosine taper to zero at both capsule ends.
                            let envelope: Double = pow(sin(u * Double.pi), 1.65)
                            let twoPi: Double = Double.pi * 2.0
                            let harmonicArg: Double = u * twoPi * ribbon.freq + t * ribbon.speed + ribbon.phase
                            let harmonic: Double = sin(harmonicArg)
                            let rippleArg: Double = u * twoPi * ribbon.freq * 0.65 - t * ribbon.speed * 0.7 + ribbon.phase
                            let ripple: Double = 0.5 + 0.5 * sin(rippleArg)
                            let ampMod: Double = 0.35 + 0.65 * abs(harmonic) * (0.65 + 0.35 * ripple)
                            let yOffset = CGFloat(envelope * baseAmp * ribbon.scale * ampMod)
                            upperPoints.append(CGPoint(x: x, y: midY - yOffset))
                            lowerPoints.append(CGPoint(x: x, y: midY + yOffset))
                        }
                        if let first = upperPoints.first {
                            path.move(to: first)
                            for pt in upperPoints.dropFirst() { path.addLine(to: pt) }
                            for pt in lowerPoints.reversed() { path.addLine(to: pt) }
                            path.closeSubpath()
                        }
                        let gradient = Gradient(colors: [
                            baseColor.opacity(0.05),
                            baseColor.opacity(ribbon.opacity),
                            baseColor.opacity(0.05),
                        ])
                        context.fill(
                            path,
                            with: .linearGradient(
                                gradient,
                                startPoint: CGPoint(x: 0, y: midY),
                                endPoint: CGPoint(x: size.width, y: midY)
                            )
                        )
                    } else {
                        for i in 0...steps {
                            let u = Double(i) / Double(steps)
                            let x = CGFloat(u) * size.width
                            let envelope: Double = pow(sin(u * Double.pi), 1.5)
                            let twoPi: Double = Double.pi * 2.0
                            let primaryArg: Double = u * twoPi * ribbon.freq + t * ribbon.speed + ribbon.phase
                            let primary: Double = sin(primaryArg)
                            let secondaryArg: Double = u * twoPi * ribbon.freq * 1.6 - t * ribbon.speed * 0.85 + ribbon.phase * 1.7
                            let secondary: Double = 0.35 * sin(secondaryArg)
                            let waveVal: Double = envelope * baseAmp * ribbon.scale * (primary + secondary) * 0.78
                            let y = midY + CGFloat(waveVal)
                            if i == 0 {
                                path.move(to: CGPoint(x: x, y: y))
                            } else {
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                        let gradient = Gradient(colors: [
                            baseColor.opacity(0.10),
                            baseColor.opacity(ribbon.opacity),
                            baseColor.opacity(min(1.0, ribbon.opacity + 0.12)),
                            baseColor.opacity(ribbon.opacity),
                            baseColor.opacity(0.10),
                        ])
                        context.stroke(
                            path,
                            with: .linearGradient(
                                gradient,
                                startPoint: CGPoint(x: 0, y: midY),
                                endPoint: CGPoint(x: size.width, y: midY)
                            ),
                            style: StrokeStyle(lineWidth: ribbon.lineWidth, lineCap: .round, lineJoin: .round)
                        )
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private final class LevelSmoother {
        private var current: Double = 0
        private var lastTime: Double = 0

        func advance(target: Double, time: Double) -> Double {
            guard time > 0 else {
                current = target
                return current
            }
            let dt = lastTime == 0 ? 1.0 / 60.0 : min(max(time - lastTime, 0.001), 0.08)
            lastTime = time
            // Fast attack on voice onset, silky exponential decay between syllables.
            let rate = target > current ? 18.0 : 8.5
            let alpha = 1.0 - exp(-rate * dt)
            current += (target - current) * alpha
            return current
        }
    }
}

/// Signature monochrome live-recording / processing capsule shared by `VoiceView` and `KeyboardView`.
///
/// Renders a crisp monochrome pearl-glass ink capsule with a 60/120 fps Siri-style fluid
/// silver-pearl wave and GPU-scaled breathing halo (zero SwiftUI layout thrashing).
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
        let liveLevel: Float = {
            if case .recording(_, let value) = mode, value.isFinite {
                return min(max(value, 0), 1)
            }
            return 0
        }()
        let haloScaleX: CGFloat = reduceMotion ? 1.0 : 1.0 + CGFloat(liveLevel) * 0.075
        let haloScaleY: CGFloat = reduceMotion ? 1.0 : 1.0 + CGFloat(liveLevel) * 0.14

        Button(action: action) {
            ZStack {
                if case .recording = mode {
                    // Fixed-frame pearl-glass outer aura scaled purely on GPU (zero layout re-measure).
                    Capsule()
                        .fill(
                            RadialGradient(
                                colors: [
                                    theme.colors.ink.color.opacity(theme.isDark ? 0.24 : 0.13),
                                    theme.colors.orbHalo.color.opacity(0.04),
                                ],
                                center: .center,
                                startRadius: height * 0.35,
                                endRadius: width * 0.62
                            )
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(theme.isDark ? 0.24 : 0.65),
                                        Color.white.opacity(0.04),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                        )
                        .frame(width: width + 14, height: height + 14)
                        .scaleEffect(x: haloScaleX, y: haloScaleY)
                        .animation(.interactiveSpring(response: 0.22, dampingFraction: 0.82), value: liveLevel)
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
                        // Subtle top pearl-glass rim highlight.
                        Capsule().strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(theme.isDark ? 0.30 : 0.24),
                                    theme.colors.orbRim.color,
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: VoxtBorder.standard
                        )
                    )
                    .shadow(
                        color: Color.black.opacity(theme.isDark ? 0.42 : 0.16),
                        radius: 12,
                        y: 5
                    )

                switch mode {
                case .recording:
                    VoxtSiriWave(level: liveLevel, foregroundColor: theme.colors.onInk.color)
                        .frame(width: width - 28, height: height * 0.62)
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
