import SwiftUI
import VoxtBridge
import VoxtDesign
#if os(iOS)
import UIKit
#endif

/// The Voxt voice-first keyboard: a top mode switcher or live status pill,
/// a centered monochrome voice control with live waveform, and a minimal
/// utility dock for space, delete, and return.
public struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    /// Whether to show the next-keyboard key (UIInputViewController's
    /// needsInputModeSwitchKey).
    let showsNextKeyboard: Bool
    let nextKeyboard: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var modePill
    /// A finger is on the hero button (one press per touch).
    @State private var touching = false
    /// Gesture-tracked press state, automatically reset by SwiftUI on system cancellation.
    @GestureState private var orbPressing = false
    /// The mode active when the current press began, so a tap without
    /// sliding keeps the selected mode while a horizontal slide switches it.
    @State private var dragBase: DictationFeature = .transcribe

    /// How far the finger slides before the side changes.
    static let sideDistance: CGFloat = 36

    private var theme: VoxtTheme {
        VoxtTheme(colorScheme: scheme, contrast: contrast)
    }

    public init(model: KeyboardModel, showsNextKeyboard: Bool, nextKeyboard: @escaping () -> Void) {
        self.model = model
        self.showsNextKeyboard = showsNextKeyboard
        self.nextKeyboard = nextKeyboard
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBar
                .frame(height: 36)
                .padding(.top, 10)
            Spacer(minLength: 6)
            centerStage
                .animation(VoxtMotion.resolved(VoxtMotion.stage, reduceMotion: reduceMotion), value: stageKey)
            Spacer(minLength: 6)
            dock
                .padding(.horizontal, 10)
                .padding(.bottom, VoxtSpacing.sp2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.voxtTheme, theme)
        .tint(theme.colors.ink.color)
        .environment(\.locale, AppLocalization.locale(for: model.language))
        .onAppear(perform: model.appear)
        .onDisappear {
            touching = false
            model.disappear()
        }
    }

    /// Coarse visual state key for smooth transitions between stages.
    private var stageKey: Int {
        if model.stage == .listening { return 1 }
        switch model.status {
        case .processing: return 2
        case .off: return 3
        case .needsFullAccess: return 4
        default: return 0
        }
    }

    // MARK: Top bar

    @ViewBuilder
    private var topBar: some View {
        if model.stage == .listening {
            listeningPill
        } else {
            switch model.status {
            case .processing(let translating):
                processingPill(translating: translating)
            case .off, .needsFullAccess:
                Text("Voxt")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .padding(.horizontal, VoxtSpacing.sp3)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(pillTrackFill))
            default:
                modeSwitcher
            }
        }
    }

    private var modeSwitcher: some View {
        let active = model.stage == .choosing ? model.choice : model.preferredChoice
        return HStack(spacing: 2) {
            modeSegment(.transcribe, title: K("Transcribe"), symbol: "waveform", selected: active == .transcribe)
            modeSegment(.translate, title: K("Translate"), symbol: "character.bubble", selected: active == .translate)
        }
        .padding(3)
        .background(
            Capsule()
                .fill(pillTrackFill)
                .overlay(Capsule().stroke(hairlineColor, lineWidth: VoxtBorder.hairline))
        )
        .animation(VoxtMotion.resolved(VoxtMotion.snappy, reduceMotion: reduceMotion), value: active)
    }

    private func modeSegment(_ feature: DictationFeature, title: String, symbol: String, selected: Bool) -> some View {
        Button {
            guard model.stage != .choosing else { return }
            if model.preferredChoice != feature {
                Haptics.select()
                model.select(feature)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? theme.colors.textPrimary.color : theme.colors.textSecondary.color)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background {
                if selected {
                    Capsule()
                        .fill(pillThumbFill)
                        .shadow(color: .black.opacity(theme.isDark ? 0.32 : 0.09), radius: 3, x: 0, y: 1)
                        .matchedGeometryEffect(id: "modeThumb", in: modePill)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var listeningPill: some View {
        Button {
            let next: DictationFeature = model.choice == .transcribe ? .translate : .transcribe
            Haptics.select()
            model.select(next)
        } label: {
            HStack(spacing: VoxtSpacing.sp2) {
                RecordingDot()
                Text(model.choice == .translate ? K("Translate") : K("Transcribe"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.colors.textPrimary.color)
                Circle()
                    .fill(theme.colors.textSecondary.opacity(0.45).color)
                    .frame(width: 3, height: 3)
                Elapsed(since: model.startedAt)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(pillTrackFill)
                    .overlay(Capsule().stroke(hairlineColor, lineWidth: VoxtBorder.hairline))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func processingPill(translating: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.colors.textSecondary.color)
            Text(translating ? K("Translate") : K("Transcribe"))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(pillTrackFill)
                .overlay(Capsule().stroke(hairlineColor, lineWidth: VoxtBorder.hairline))
        )
    }

    // MARK: Center stage

    @ViewBuilder
    private var centerStage: some View {
        if model.stage == .listening {
            listeningStage
        } else {
            switch model.status {
            case .processing(let translating):
                processingStage(translating: translating)
            case .off:
                offStage
            case .needsFullAccess:
                fullAccessStage
            default:
                readyStage
            }
        }
    }

    /// Idle and press-to-choose: large centered monochrome hero orb and caption.
    private var readyStage: some View {
        VStack(spacing: 10) {
            HStack(spacing: 18) {
                if model.saved != nil {
                    if case .failed = model.status {
                        roundControl(symbol: "clock", prominent: false, label: K("History")) {
                            Haptics.key()
                            model.openHistory()
                        }
                    } else {
                        roundControl(symbol: "trash", prominent: false, label: K("Delete")) {
                            Haptics.key()
                            model.discardSaved()
                        }
                    }
                }
                heroOrb
                if model.saved != nil {
                    if case .failed = model.status {
                        roundControl(symbol: "arrow.clockwise", prominent: true, label: K("Retry")) {
                            Haptics.key()
                            model.retry()
                        }
                    } else {
                        Color.clear.frame(width: 48, height: 48).accessibilityHidden(true)
                    }
                }
            }
            captionArea
        }
        .padding(.horizontal, VoxtSpacing.sp4)
    }

    private var heroOrb: some View {
        let activeChoosing = model.stage == .choosing
        return ZStack {
            Circle()
                .stroke(theme.colors.orbHalo.color, lineWidth: VoxtBorder.standard)
                .frame(width: 102, height: 102)
            Circle()
                .fill(theme.colors.ink.opacity(theme.isDark ? 0.16 : 0.10).color)
                .frame(width: 88, height: 88)
                .scaleEffect(activeChoosing ? 1.12 + CGFloat(level) * 0.24 : 1)
                .opacity(activeChoosing ? 1 : 0)
                .animation(VoxtMotion.resolved(VoxtMotion.level, reduceMotion: reduceMotion), value: level)
            Circle()
                .fill(heroGradient)
                .overlay(
                    Circle()
                        .stroke(heroRimStroke, lineWidth: 0.75)
                )
                .shadow(
                    color: .black.opacity(touching ? (theme.isDark ? 0.28 : 0.14) : (theme.isDark ? 0.48 : 0.24)),
                    radius: touching ? 6 : 14,
                    x: 0,
                    y: touching ? 2 : 6
                )
                .frame(width: 86, height: 86)
            Image(systemName: "mic.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(heroForeground)
        }
        .scaleEffect(touching && !reduceMotion ? 0.93 : 1.0)
        .animation(VoxtMotion.resolved(.spring(response: 0.22, dampingFraction: 0.72), reduceMotion: reduceMotion), value: touching)
        .frame(width: 108, height: 108)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($orbPressing) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    if !touching {
                        touching = true
                        dragBase = model.preferredChoice
                        Haptics.press()
                        model.press()
                    }
                    let choice = Self.choice(for: value.translation, startingFrom: dragBase)
                    if model.stage == .choosing && choice != model.choice {
                        Haptics.select()
                        model.choice = choice
                    }
                }
                .onEnded { _ in
                    endOrbTouch()
                }
        )
        .onChange(of: orbPressing) { _, active in
            if !active {
                endOrbTouch()
            }
        }
        .onDisappear {
            touching = false
        }
        .accessibilityElement()
        .accessibilityLabel(K("Speak"))
        .accessibilityHint(K("Slide left to transcribe, right to translate."))
        .accessibilityAction {
            model.press()
            model.release()
        }
    }

    @ViewBuilder
    private var captionArea: some View {
        switch model.caption {
        case .choosing(let choice):
            Text(choice == .translate
                 ? K("Release to translate · slide left to transcribe")
                 : K("Release to transcribe · slide right to translate"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(minHeight: 24)
        case .warning(let alert, let undo):
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                    Text(withSavedNotice(alert))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(theme.colors.warning.color)
                .padding(.horizontal, VoxtSpacing.sp3)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(theme.colors.warningSoft.color)
                )
                .frame(minHeight: 24)
                if undo {
                    undoPill
                }
            }
        case .undo:
            undoPill
        case .speak:
            Text(model.saved != nil && model.status == .ready ? K("Saved in History") : K("Tap to speak"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .frame(minHeight: 24)
        }
    }

    /// The pill that takes back the last answer, alone or beside a warning.
    private var undoPill: some View {
        Button {
            Haptics.key()
            model.undo()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 12, weight: .semibold))
                Text(K("Undo"))
                    .font(.system(size: 12.5, weight: .medium))
            }
            .foregroundStyle(theme.colors.textPrimary.color)
            .padding(.horizontal, VoxtSpacing.sp3)
            .padding(.vertical, 5)
            .background(Capsule().fill(pillTrackFill).overlay(Capsule().stroke(hairlineColor, lineWidth: VoxtBorder.hairline)))
            .frame(minHeight: 24)
        }
        .buttonStyle(.plain)
    }

    /// Recording hands-free: symmetric cancel, dead-center waveform pill, finish.
    private var listeningStage: some View {
        VStack(spacing: 14) {
            HStack(spacing: 18) {
                roundControl(symbol: "xmark", prominent: false, label: K("Cancel")) {
                    Haptics.key()
                    model.cancel()
                }
                Button {
                    Haptics.release()
                    model.finish()
                } label: {
                    ZStack {
                        Capsule()
                            .fill(theme.colors.ink.opacity(theme.isDark ? 0.12 : 0.08).color)
                            .frame(width: 174, height: 82)
                            .scaleEffect(1 + (reduceMotion ? 0 : CGFloat(level) * 0.08))
                            .animation(VoxtMotion.resolved(VoxtMotion.level, reduceMotion: reduceMotion), value: level)
                        monochromeCapsule(shadowRadius: 14, shadowY: 6, shadowOpacity: theme.isDark ? 0.45 : 0.22)
                        Waveform(levels: model.levels)
                            .foregroundStyle(heroForeground)
                            .frame(width: 124, height: 34)
                    }
                    .frame(width: 174, height: 82)
                }
                .buttonStyle(VoxtTactilePressStyle())
                .accessibilityLabel(K("Finish"))
                roundControl(symbol: "checkmark", prominent: true, label: K("Finish")) {
                    Haptics.release()
                    model.finish()
                }
            }
            Text(K("Tap to finish"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .frame(minHeight: 20)
        }
        .padding(.horizontal, VoxtSpacing.sp4)
    }

    /// Processing: keeps the exact capsule geometry as recording so it never jumps.
    private func processingStage(translating: Bool) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 18) {
                roundControl(symbol: "xmark", prominent: false, label: K("Cancel")) {
                    Haptics.key()
                    model.cancelProcessing()
                }
                Button {
                    Haptics.key()
                    model.cancelProcessing()
                } label: {
                    ZStack {
                        monochromeCapsule(shadowRadius: 12, shadowY: 5, shadowOpacity: theme.isDark ? 0.40 : 0.18)
                        HStack(spacing: 10) {
                            ProgressView()
                                .tint(heroForeground)
                            Text(translating ? K("Translating…") : K("Transcribing…"))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(heroForeground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .padding(.horizontal, 18)
                        .frame(width: 164, height: 74)
                    }
                    .frame(width: 174, height: 82)
                }
                .buttonStyle(VoxtTactilePressStyle())
                .accessibilityLabel(K("Cancel"))
                Color.clear
                    .frame(width: 48, height: 48)
                    .accessibilityHidden(true)
            }
            Text(K("Tap to cancel"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .frame(minHeight: 20)
        }
        .padding(.horizontal, VoxtSpacing.sp4)
    }

    private func monochromeCapsule(shadowRadius: CGFloat, shadowY: CGFloat, shadowOpacity: Double) -> some View {
        Capsule()
            .fill(heroGradient)
            .overlay(Capsule().stroke(heroRimStroke, lineWidth: 0.75))
            .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, x: 0, y: shadowY)
            .frame(width: 164, height: 74)
    }

    private func endOrbTouch() {
        guard touching else { return }
        touching = false
        if model.isRecording {
            Haptics.release()
        }
        model.release()
    }

    private var offStage: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(pillTrackFill)
                    .overlay(Circle().stroke(hairlineColor, lineWidth: VoxtBorder.hairline))
                    .frame(width: 46, height: 46)
                Image(systemName: "mic")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(theme.colors.textSecondary.color)
            }
            Text(K("Open Voxt once to keep voice input ready in any app."))
                .font(.system(size: 13))
                .foregroundStyle(theme.colors.textSecondary.color)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, VoxtSpacing.sp6)
            Button {
                Haptics.press()
                model.activateApp()
            } label: {
                HStack(spacing: 6) {
                    Text(K("Open Voxt"))
                        .font(.system(size: 15, weight: .semibold))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundStyle(heroForeground)
                .padding(.horizontal, 22)
                .frame(height: 42)
                .background(
                    Capsule()
                        .fill(heroGradient)
                        .overlay(Capsule().stroke(heroRimStroke, lineWidth: 0.75))
                        .shadow(color: .black.opacity(theme.isDark ? 0.35 : 0.16), radius: 8, x: 0, y: 3)
                )
            }
            .buttonStyle(VoxtTactilePressStyle())
        }
    }

    private var fullAccessStage: some View {
        VStack(spacing: VoxtSpacing.sp2) {
            ZStack {
                Circle()
                    .fill(theme.colors.warningSoft.color)
                    .frame(width: 46, height: 46)
                Image(systemName: "lock.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(theme.colors.warning.color)
            }
            Text(K("Allow Full Access"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.colors.textPrimary.color)
            Text(K("Settings → General → Keyboard → Keyboards → Voxt"))
                .font(.system(size: 12.5))
                .foregroundStyle(theme.colors.textSecondary.color)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, VoxtSpacing.sp6)
        }
    }

    private func roundControl(symbol: String, prominent: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 17 : 15, weight: .semibold))
                .foregroundStyle(prominent ? theme.colors.textPrimary.color : theme.colors.textSecondary.color)
                .frame(width: 48, height: 48)
                .background(
                    Circle()
                        .fill(prominent ? elevatedControlFill : softControlFill)
                        .overlay(Circle().stroke(hairlineColor, lineWidth: VoxtBorder.hairline))
                        .shadow(
                            color: .black.opacity(prominent ? (theme.isDark ? 0.32 : 0.11) : 0),
                            radius: 5,
                            x: 0,
                            y: 2
                        )
                )
                .contentShape(Circle())
        }
        .buttonStyle(VoxtTactilePressStyle())
        .accessibilityLabel(label)
    }

    // MARK: Slide selection

    /// The side a finger at translation chooses when starting from transcribe: right translates.
    static func choice(for translation: CGSize) -> DictationFeature {
        choice(for: translation, startingFrom: .transcribe)
    }

    /// Keeps base unless the finger slides past sideDistance left (transcribe) or right (translate).
    static func choice(for translation: CGSize, startingFrom base: DictationFeature) -> DictationFeature {
        if translation.width > sideDistance { return .translate }
        if translation.width < -sideDistance { return .transcribe }
        return base
    }

    // MARK: Bottom utility dock

    private var dock: some View {
        HStack(spacing: VoxtSpacing.sp2) {
            if showsNextKeyboard {
                DockKey(prominent: false, action: nextKeyboard) {
                    Image(systemName: "globe")
                        .font(.system(size: 17, weight: .medium))
                }
                .frame(width: 46)
                .accessibilityLabel(K("Next keyboard"))
            }
            DockKey(prominent: true, action: { model.type(" ") }) {
                Text(K("space"))
                    .font(.system(size: 15, weight: .medium))
            }
            RepeatingDockKey(action: model.deleteBackward) {
                Image(systemName: "delete.left")
                    .font(.system(size: 17, weight: .medium))
            }
            .frame(width: 54)
            .accessibilityLabel(K("Delete"))
            DockKey(prominent: false, action: { model.type("\n") }) {
                Text(K("Return"))
                    .font(.system(size: 15, weight: .medium))
            }
            .frame(width: 74)
        }
        .frame(height: VoxtSpacing.touchTarget)
    }

    // MARK: Styling tokens (backed by VoxtDesign)

    private var heroGradient: LinearGradient {
        LinearGradient(
            colors: [theme.colors.orbTop.color, theme.colors.orbBottom.color],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var heroForeground: Color {
        theme.colors.onInk.color
    }

    private var heroRimStroke: Color {
        theme.colors.orbRim.color
    }

    private var pillTrackFill: Color {
        theme.colors.pillTrack.color
    }

    private var pillThumbFill: Color {
        theme.colors.pillThumb.color
    }

    private var softControlFill: Color {
        theme.colors.keySurface.color
    }

    private var elevatedControlFill: Color {
        theme.colors.keyProminent.color
    }

    private var hairlineColor: Color {
        theme.colors.chromeHairline.color
    }

    private var level: Float {
        if case .recording(let level) = model.status { return level }
        return 0
    }

    /// Resolves a keyboard string for an explicit or system UI language tag.
    static func localized(_ key: String, language: String) -> String {
        AppLocalization.string(key, in: Bundle.module, language: language)
    }

    /// A keyboard string resolved for the app's chosen UI language.
    private func K(_ key: String) -> String {
        Self.localized(key, language: model.language)
    }

    /// A failure that kept its take says so beside the app's words: the
    /// recording is in History, ready to retry.
    private func withSavedNotice(_ alert: String) -> String {
        if case .failed = model.status, model.saved != nil {
            return alert + " " + K("Your recording is saved.")
        }
        return alert
    }
}

/// Subtle breathing live recording indicator dot.
private struct RecordingDot: View {
    @State private var pulsing = false
    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(theme.colors.record.color)
            .frame(width: 7, height: 7)
            .opacity(pulsing && !reduceMotion ? 0.35 : 1)
            .animation(
                VoxtMotion.resolved(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), reduceMotion: reduceMotion),
                value: pulsing
            )
            .onAppear { pulsing = true }
    }
}

/// Centered, perceptually boosted live waveform with a gentle bell-curve taper.
struct Waveform: View {
    var levels: [Float]

    var body: some View {
        GeometryReader { geometry in
            let count = KeyboardModel.levelCount
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<count, id: \.self) { i in
                    let index = levels.count - count + i
                    let raw = index >= 0 ? Double(max(0, min(1, levels[index]))) : 0
                    let shaped = raw > 0.005 ? pow(raw, 0.62) : 0
                    let position = count > 1 ? Double(i) / Double(count - 1) : 0.5
                    let envelope = 0.42 + 0.58 * sin(.pi * position)
                    let barHeight = max(4, geometry.size.height * CGFloat(shaped * envelope))
                    Capsule()
                        .frame(width: 2.5, height: barHeight)
                        .opacity(0.45 + 0.55 * shaped)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .animation(VoxtMotion.level, value: levels)
    }
}

/// The time since a date, as m:ss, every second.
struct Elapsed: View {
    var since: Date?
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(since ?? context.date)))
            Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(theme.colors.textSecondary.color)
        }
    }
}

/// A soft rounded dock key.
struct DockKey<Label: View>: View {
    var prominent: Bool
    var action: () -> Void
    @ViewBuilder var label: () -> Label
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Button {
            Haptics.key()
            action()
        } label: {
            label()
                .foregroundStyle(theme.colors.textPrimary.color)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DockKeySurface(prominent: prominent))
        }
        .buttonStyle(VoxtTactilePressStyle())
    }
}

/// The delete key: once on touch, then repeating while held.
struct RepeatingDockKey<Label: View>: View {
    var action: () -> Void
    @ViewBuilder var label: () -> Label
    @State private var repeating: Task<Void, Never>?
    @GestureState private var pressing = false
    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pressed = repeating != nil
        label()
            .foregroundStyle(theme.colors.textPrimary.color)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DockKeySurface(prominent: false, pressed: pressed))
            .scaleEffect(pressed && !reduceMotion ? 0.96 : 1)
            .animation(VoxtMotion.resolved(VoxtMotion.press, reduceMotion: reduceMotion), value: pressed)
            .contentShape(RoundedRectangle(cornerRadius: VoxtRadius.key, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, state, _ in
                        state = true
                    }
                    .onChanged { _ in
                        guard repeating == nil else { return }
                        Haptics.key()
                        action()
                        repeating = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(450))
                            while !Task.isCancelled {
                                action()
                                try? await Task.sleep(for: .milliseconds(90))
                            }
                        }
                    }
                    .onEnded { _ in
                        stopRepeating()
                    }
            )
            .onChange(of: pressing) { _, active in
                if !active {
                    stopRepeating()
                }
            }
            .onDisappear {
                stopRepeating()
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }

    private func stopRepeating() {
        repeating?.cancel()
        repeating = nil
    }
}

struct DockKeySurface: View {
    var prominent: Bool
    var pressed = false
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        RoundedRectangle(cornerRadius: VoxtRadius.key, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: VoxtRadius.key, style: .continuous)
                    .stroke(theme.colors.chromeHairline.color, lineWidth: VoxtBorder.hairline)
            )
            .shadow(
                color: .black.opacity(prominent ? (theme.isDark ? 0.28 : 0.08) : 0),
                radius: 2,
                x: 0,
                y: 1
            )
    }

    private var fill: Color {
        if !pressed {
            return prominent ? theme.colors.keyProminent.color : theme.colors.keySurface.color
        }
        if theme.isDark {
            return prominent ? Color.white.opacity(0.26) : Color.white.opacity(0.19)
        }
        return prominent ? theme.colors.keyProminent.opacity(0.74).color : theme.colors.controlPressed.color
    }
}

/// The keyboard's taps (it has full access, which haptics need).
@MainActor
enum Haptics {
    static func press() { impact(.medium) }
    static func release() { impact(.light) }
    static func key() { impact(.light) }

    static func select() {
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    #if os(iOS)
    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
    #else
    private enum Style { case light, medium }
    private static func impact(_ style: Style) {}
    #endif
}
