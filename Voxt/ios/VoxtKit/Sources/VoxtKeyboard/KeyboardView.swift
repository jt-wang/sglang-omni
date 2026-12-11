import SwiftUI
import VoxtBridge
import VoxtDesign
#if os(iOS)
import UIKit
#endif

/// The Voxt voice-first keyboard: Liquid Glass top mode rail / live status pill,
/// centered monochrome voice stage with live waveform, and native-feeling Liquid Glass
/// utility dock with dynamic return key and long-press globe switcher.
public struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    /// Whether to show the next-keyboard key (`UIInputViewController.needsInputModeSwitchKey`).
    let showsNextKeyboard: Bool
    let nextKeyboard: () -> Void
    /// Optional contextual label for the Return key (e.g. Send, Search, Go, Done, Next).
    let returnKeyTitle: String?
    /// True when the Return key represents a primary submission action (Send/Search/Go).
    let returnKeyProminent: Bool
    #if os(iOS)
    /// Optional native UIButton factory for long-press system keyboard picker (`handleInputModeList`).
    let makeNextKeyboardButton: (() -> UIButton)?
    #endif

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var stageNamespace
    @State private var touching = false
    @State private var inviteBreath = false
    @GestureState private var orbPressing = false
    @State private var dragBase: DictationFeature = .transcribe

    /// How far the finger slides before the side changes.
    static let sideDistance: CGFloat = 36

    private var theme: VoxtTheme {
        VoxtTheme(colorScheme: scheme, contrast: contrast)
    }

    #if os(iOS)
    public init(
        model: KeyboardModel,
        showsNextKeyboard: Bool,
        nextKeyboard: @escaping () -> Void,
        returnKeyTitle: String? = nil,
        returnKeyProminent: Bool = false,
        makeNextKeyboardButton: (() -> UIButton)? = nil
    ) {
        self.model = model
        self.showsNextKeyboard = showsNextKeyboard
        self.nextKeyboard = nextKeyboard
        self.returnKeyTitle = returnKeyTitle
        self.returnKeyProminent = returnKeyProminent
        self.makeNextKeyboardButton = makeNextKeyboardButton
    }
    #else
    public init(
        model: KeyboardModel,
        showsNextKeyboard: Bool,
        nextKeyboard: @escaping () -> Void,
        returnKeyTitle: String? = nil,
        returnKeyProminent: Bool = false
    ) {
        self.model = model
        self.showsNextKeyboard = showsNextKeyboard
        self.nextKeyboard = nextKeyboard
        self.returnKeyTitle = returnKeyTitle
        self.returnKeyProminent = returnKeyProminent
    }
    #endif

    public var body: some View {
        VStack(spacing: 0) {
            topBar
                .frame(height: 38)
                .padding(.top, 8)
                .padding(.horizontal, 10)
            Spacer(minLength: 4)
            centerStage
                .animation(VoxtMotion.resolved(VoxtMotion.stage, reduceMotion: reduceMotion), value: stageKey)
            Spacer(minLength: 4)
            dock
                .padding(.horizontal, 8)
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
        .onChange(of: model.canUndo) { oldValue, newValue in
            if !oldValue && newValue {
                VoxtHaptics.success()
            }
        }
    }

    private var stageKey: Int {
        if model.stage == .listening { return 1 }
        switch model.status {
        case .processing: return 2
        case .off: return 3
        case .needsFullAccess: return 4
        default: return 0
        }
    }

    // MARK: - Top Liquid Glass Bar

    @ViewBuilder
    private var topBar: some View {
        VoxtGlassContainer(spacing: 12) {
            if model.stage == .listening {
                Button {
                    let next: DictationFeature = model.choice == .transcribe ? .translate : .transcribe
                    VoxtHaptics.selection()
                    model.select(next)
                } label: {
                    VoxtStatusPill(
                        model.choice == .translate ? K("Translate") : K("Transcribe"),
                        useGlass: true,
                        leading: { VoxtRecordingDot() },
                        trailing: { VoxtElapsedTimer(since: model.startedAt) }
                    )
                }
                .buttonStyle(.plain)
                .voxtGlassID("kb.top", in: stageNamespace)
            } else {
                switch model.status {
                case .processing(let translating):
                    VoxtStatusPill(
                        translating ? K("Translate") : K("Transcribe"),
                        useGlass: true,
                        leading: {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(theme.colors.textSecondary.color)
                        }
                    )
                    .voxtGlassID("kb.top", in: stageNamespace)

                case .off, .needsFullAccess:
                    VoxtStatusPill("Voxt", useGlass: true)
                        .voxtGlassID("kb.top", in: stageNamespace)

                default:
                    let active = model.stage == .choosing ? model.choice : model.preferredChoice
                    // Whisper-light single glass toggle pill: 1 tap flips Transcribe ↔ Translate
                    // right inside the chat you're typing in, without competing with the mic orb.
                    Button {
                        guard model.stage != .choosing else { return }
                        VoxtHaptics.selection()
                        model.select(active == .transcribe ? .translate : .transcribe)
                    } label: {
                        HStack(spacing: 6) {
                            Text(active == .translate ? K("Translate") : K("Transcribe"))
                                .font(.system(size: 12.5, weight: active == .translate ? .semibold : .medium))
                                .foregroundStyle(active == .translate ? theme.colors.onInk.color : theme.colors.textSecondary.color)
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(active == .translate ? theme.colors.onInk.color.opacity(0.75) : theme.colors.textMuted.color)
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .voxtGlass(
                            .regular,
                            tint: active == .translate ? theme.colors.ink.color : nil,
                            interactive: true,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(model.stage == .choosing)
                    .voxtGlassID("kb.top", in: stageNamespace)
                }
            }
        }
    }

    // MARK: - Center Voice Stage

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

    private var readyStage: some View {
        VStack(spacing: 8) {
            VoxtGlassContainer(spacing: 16) {
                HStack(spacing: 18) {
                    if model.saved != nil {
                        if case .failed = model.status {
                            VoxtIconButton(
                                symbol: "clock",
                                style: .glass,
                                diameter: 46,
                                accessibilityLabel: K("History")
                            ) {
                                VoxtHaptics.lightImpact()
                                model.openHistory()
                            }
                        } else {
                            VoxtIconButton(
                                symbol: "trash",
                                style: .glass,
                                diameter: 46,
                                accessibilityLabel: K("Delete")
                            ) {
                                VoxtHaptics.lightImpact()
                                model.discardSaved()
                            }
                        }
                    }

                    heroOrb

                    if model.saved != nil {
                        // Offer 1-tap retry for both failed AND cancelled saved takes (symmetric stage).
                        VoxtIconButton(
                            symbol: "arrow.clockwise",
                            style: .elevated,
                            diameter: 46,
                            accessibilityLabel: K("Retry")
                        ) {
                            VoxtHaptics.lightImpact()
                            model.retry()
                        }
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
            // Subtle breathing halo gently invites the thumb without visual noise.
            Circle()
                .strokeBorder(theme.colors.orbHalo.color, lineWidth: VoxtBorder.standard)
                .frame(width: 98, height: 98)
                .scaleEffect(activeChoosing ? 1.14 + CGFloat(level) * 0.24 : (inviteBreath && !reduceMotion ? 1.07 : 0.99))
                .opacity(activeChoosing ? 0.9 : (inviteBreath && !reduceMotion ? 0.35 : 0.72))
                .animation(
                    activeChoosing
                        ? VoxtMotion.resolved(VoxtMotion.level, reduceMotion: reduceMotion)
                        : VoxtMotion.resolved(.easeInOut(duration: 2.6).repeatForever(autoreverses: true), reduceMotion: reduceMotion),
                    value: activeChoosing ? Double(level) : (inviteBreath ? 1.0 : 0.0)
                )

            Image(systemName: "mic.fill")
                .font(.system(size: 27, weight: .semibold))
                .foregroundStyle(theme.colors.onInk.color)
                .frame(width: 82, height: 82)
                .voxtGlass(.regular, tint: theme.colors.ink.color, interactive: true, in: Circle())
                .shadow(
                    color: .black.opacity(touching ? (theme.isDark ? 0.24 : 0.12) : (theme.isDark ? 0.38 : 0.16)),
                    radius: touching ? 6 : 12,
                    y: touching ? 2 : 5
                )
        }
        .onAppear {
            guard !reduceMotion else { return }
            inviteBreath = true
        }
        .scaleEffect(touching && !reduceMotion ? 0.93 : 1.0)
        .animation(VoxtMotion.resolved(.spring(response: 0.22, dampingFraction: 0.72), reduceMotion: reduceMotion), value: touching)
        .frame(width: 106, height: 106)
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
                        VoxtHaptics.mediumImpact()
                        model.press()
                    }
                    let choice = Self.choice(for: value.translation, startingFrom: dragBase)
                    if model.stage == .choosing && choice != model.choice {
                        VoxtHaptics.selection()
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
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(minHeight: 26)

        case .warning(let alert, let undo):
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5))
                    Text(withSavedNotice(alert))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(theme.colors.textPrimary.color)
                .padding(.horizontal, VoxtSpacing.sp3)
                .padding(.vertical, 5)
                .background(Capsule().fill(theme.colors.warningSoft.color))
                .frame(minHeight: 26)

                if undo {
                    VoxtKeyPill(K("Undo"), symbol: "arrow.uturn.backward") {
                        model.undo()
                    }
                }
            }

        case .undo:
            VoxtKeyPill(K("Undo"), symbol: "arrow.uturn.backward") {
                model.undo()
            }

        case .speak:
            Text(model.saved != nil && model.status == .ready ? K("Saved in History") : K("Tap to speak"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .frame(minHeight: 26)
        }
    }

    private var listeningStage: some View {
        VStack(spacing: 8) {
            VoxtGlassContainer(spacing: 16) {
                HStack(spacing: 16) {
                    VoxtIconButton(
                        symbol: "xmark",
                        style: .glass,
                        diameter: 48,
                        accessibilityLabel: K("Cancel")
                    ) {
                        VoxtHaptics.lightImpact()
                        model.cancel()
                    }
                    .voxtGlassID("kb.cancel", in: stageNamespace)

                    VoxtVoiceCaptureCapsule(
                        mode: .recording(levels: model.levels, level: level),
                        width: 164,
                        height: 72,
                        accessibilityLabel: K("Finish")
                    ) {
                        VoxtHaptics.mediumImpact()
                        model.finish()
                    }

                    VoxtIconButton(
                        symbol: "checkmark",
                        style: .ink,
                        diameter: 48,
                        accessibilityLabel: K("Done")
                    ) {
                        VoxtHaptics.mediumImpact()
                        model.finish()
                    }
                    .voxtGlassID("kb.done", in: stageNamespace)
                }
            }

            Text(K("Tap to finish"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .frame(minHeight: 26)
        }
        .padding(.horizontal, VoxtSpacing.sp4)
    }

    private func processingStage(translating: Bool) -> some View {
        VStack(spacing: 8) {
            VoxtGlassContainer(spacing: 16) {
                HStack(spacing: 16) {
                    VoxtIconButton(
                        symbol: "xmark",
                        style: .glass,
                        diameter: 48,
                        accessibilityLabel: K("Cancel")
                    ) {
                        VoxtHaptics.lightImpact()
                        model.cancel()
                    }
                    .voxtGlassID("kb.cancel", in: stageNamespace)

                    VoxtVoiceCaptureCapsule(
                        mode: .processing(label: translating ? K("Translating…") : K("Transcribing…")),
                        width: 164,
                        height: 72,
                        accessibilityLabel: K("Tap to cancel")
                    ) {
                        VoxtHaptics.lightImpact()
                        model.cancel()
                    }

                    Color.clear
                        .frame(width: 48, height: 48)
                        .accessibilityHidden(true)
                }
            }

            Text(K("Tap to cancel"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .frame(minHeight: 26)
        }
        .padding(.horizontal, VoxtSpacing.sp4)
    }

    private var offStage: some View {
        VStack(spacing: 10) {
            Button {
                VoxtHaptics.mediumImpact()
                model.activateApp()
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(theme.colors.orbHalo.color, lineWidth: VoxtBorder.standard)
                        .frame(width: 96, height: 96)
                        .opacity(0.65)
                    Image(systemName: "mic.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(theme.colors.onInk.color)
                        .frame(width: 80, height: 80)
                        .voxtGlass(.regular, tint: theme.colors.ink.color, interactive: true, in: Circle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(K("Open Voxt"))

            Text(K("Open Voxt once to keep voice input ready in any app."))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.colors.textSecondary.color)
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, VoxtSpacing.sp5)
        }
    }

    private var fullAccessStage: some View {
        VStack(spacing: VoxtSpacing.sp2) {
            Image(systemName: "lock.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.colors.textPrimary.color)
                .frame(width: 44, height: 44)
                .voxtGlass(.regular, in: Circle())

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

    private func endOrbTouch() {
        guard touching else { return }
        touching = false
        if model.isRecording {
            VoxtHaptics.lightImpact()
        }
        model.release()
    }

    // MARK: - Slide selection

    static func choice(for translation: CGSize) -> DictationFeature {
        choice(for: translation, startingFrom: .transcribe)
    }

    static func choice(for translation: CGSize, startingFrom base: DictationFeature) -> DictationFeature {
        if translation.width > sideDistance { return .translate }
        if translation.width < -sideDistance { return .transcribe }
        return base
    }

    // MARK: - Bottom Liquid Glass Utility Dock

    private var dock: some View {
        let returnLabel = returnKeyTitle ?? K("Return")
        let keyHeight: CGFloat = 42
        return VoxtGlassContainer(spacing: 8) {
            HStack(spacing: 6) {
                if showsNextKeyboard {
                    #if os(iOS)
                    if let makeNextKeyboardButton {
                        NativeNextKeyboardKey(
                            accessibilityLabel: K("Next keyboard"),
                            makeButton: makeNextKeyboardButton
                        )
                        .frame(width: 46, height: keyHeight)
                    } else {
                        VoxtDockKey(style: .standard, width: 46, height: keyHeight, accessibilityLabel: K("Next keyboard"), action: nextKeyboard) {
                            Image(systemName: "globe")
                                .font(.system(size: 16.5, weight: .medium))
                        }
                    }
                    #else
                    VoxtDockKey(style: .standard, width: 46, height: keyHeight, accessibilityLabel: K("Next keyboard"), action: nextKeyboard) {
                        Image(systemName: "globe")
                            .font(.system(size: 16.5, weight: .medium))
                    }
                    #endif
                }

                VoxtDockKey(style: .standard, height: keyHeight, accessibilityLabel: K("space"), action: { model.type(" ") }) {
                    Text(K("space"))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.colors.textSecondary.color)
                }

                VoxtRepeatingDockKey(width: 52, height: keyHeight, accessibilityLabel: K("Delete"), action: model.deleteBackward)

                VoxtDockKey(
                    style: returnKeyProminent ? .ink : .standard,
                    width: 74,
                    height: keyHeight,
                    accessibilityLabel: returnLabel,
                    action: { model.type("\n") }
                ) {
                    Text(returnLabel)
                        .font(.system(size: 14, weight: returnKeyProminent ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .frame(height: keyHeight)
    }

    private var level: Float {
        if case .recording(let level) = model.status { return level }
        return 0
    }

    static func localized(_ key: String, language: String) -> String {
        AppLocalization.string(key, in: Bundle.module, language: language)
    }

    private func K(_ key: String) -> String {
        Self.localized(key, language: model.language)
    }

    private func withSavedNotice(_ alert: String) -> String {
        if case .failed = model.status, model.saved != nil {
            return alert + " " + K("Your recording is saved.")
        }
        return alert
    }
}

#if os(iOS)
/// Hosts a real `UIButton` wired to `UIInputViewController.handleInputModeList(from:with:)`
/// so long-pressing the globe key opens the native iOS keyboard switcher (learned from Voxt 1.x).
private struct NativeNextKeyboardKey: UIViewRepresentable {
    let accessibilityLabel: String
    let makeButton: () -> UIButton
    @Environment(\.voxtTheme) private var theme

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        let button = makeButton()
        button.translatesAutoresizingMaskIntoConstraints = false
        button.accessibilityLabel = accessibilityLabel
        container.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            button.topAnchor.constraint(equalTo: container.topAnchor),
            button.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        applyStyle(to: button)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let button = uiView.subviews.first as? UIButton {
            button.accessibilityLabel = accessibilityLabel
            applyStyle(to: button)
        }
    }

    private func applyStyle(to button: UIButton) {
        let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        button.setImage(UIImage(systemName: "globe", withConfiguration: config), for: .normal)
        button.tintColor = UIColor(theme.colors.textPrimary.color)
        button.backgroundColor = UIColor(theme.colors.keySurface.color)
        button.layer.cornerRadius = VoxtRadius.key
        button.layer.cornerCurve = .continuous
        button.layer.borderWidth = VoxtBorder.hairline
        button.layer.borderColor = UIColor(theme.colors.chromeHairline.color).cgColor
    }
}
#endif
