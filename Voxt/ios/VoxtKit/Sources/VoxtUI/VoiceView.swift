import SwiftUI
import VoxtDesign
import VoxtKit
#if os(iOS)
import UIKit
#endif

/// The companion app's home screen: fastest path to the keyboard Wow Moment,
/// plus effortless in-app voice notes once you're up and running.
///
/// Reduction principles:
/// - No 3-tab wall at the top: `Translate` and `Rewrite` live quietly in the
///   top-right mode menu (and as post-result handoffs), keeping launch calm.
/// - No API-key nag before the first Wow Moment: on-device Apple speech works
///   out of the box immediately; AI cleanup & models wait in Settings.
/// - First run focuses on ONE clear job: enable the Voxt keyboard, then try it
///   right here in the live scratchpad (or tap the floating mic orb directly).
/// - Once the keyboard is active, the setup card disappears and leaves a pure,
///   airy voice-note workspace + live keyboard status.
struct VoiceView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: VoiceSession
    var onOpenHistory: () -> Void = {}
    var onOpenSettings: () -> Void = {}

    @FocusState private var editing: Bool
    @FocusState private var tryingKeyboard: Bool
    @State private var scratchpad = ""
    @State private var invitePulse = false
    @Namespace private var stageNamespace
    @Environment(\.voxtTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(spacing: VoxtSpacing.sp5) {
                    if session.feature != .transcribe {
                        composerSection
                    }

                    if session.feature == .rewrite && !session.turns.isEmpty {
                        turnsStrip
                    }

                    ResultCard(
                        session: session,
                        onHandoff: { targetFeature in
                            let output = session.result
                            session.feature = targetFeature
                            model.settings.lastFeature = targetFeature
                            session.clearConversation()
                            session.source = output
                        }
                    )

                    if case .failed(let problem) = session.state {
                        VoxtNotice(tone: .error, message: problem.message, messageIdentifier: "voice.status")
                    }

                    if shouldShowHomeStage {
                        homeStage
                    }
                }
                .padding(.horizontal, VoxtSpacing.gutter)
                .padding(.top, VoxtSpacing.sp3)
                .padding(.bottom, tryingKeyboard ? VoxtSpacing.sp6 : 168)
            }
            .scrollDismissesKeyboard(.interactively)

            if !tryingKeyboard || session.isBusy {
                floatingVoiceStage
            }
        }
        .background(theme.colors.canvas.color.ignoresSafeArea())
        .navigationTitle("Voxt")
        .inlineTitle()
        .toolbar {
            if session.isBusy {
                Button(L("Cancel"), role: .cancel) { session.cancel() }
            } else if tryingKeyboard {
                Button(L("Done")) { tryingKeyboard = false }
            } else {
                Menu {
                    ForEach(Feature.allCases) { item in
                        Button {
                            VoxtHaptics.selection()
                            session.feature = item
                            model.settings.lastFeature = item
                            session.clearConversation()
                        } label: {
                            if session.feature == item {
                                Label(item.label, systemImage: "checkmark")
                            } else {
                                Text(item.label)
                            }
                        }
                    }
                } label: {
                    VoxtActionChip(
                        session.feature.label,
                        trailingSymbol: "chevron.down",
                        style: .glass
                    )
                }
                .accessibilityIdentifier("voice.feature")
            }
        }
        .onAppear {
            model.refreshKeyboardInstallation()
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) {
                invitePulse = true
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.refreshKeyboardInstallation()
            }
        }
    }

    // MARK: - Companion Home Stage (Default Transcribe)

    private var shouldShowHomeStage: Bool {
        session.feature == .transcribe && session.state == .idle && session.result.isEmpty
    }

    private var homeStage: some View {
        VStack(alignment: .leading, spacing: VoxtSpacing.sp5) {
            if !model.keyboardActive {
                keyboardOnboardingCard
            } else {
                keyboardReadyHeader
            }

            keyboardPlaygroundCard

            if let latest = model.history.first, scratchpad.isEmpty {
                latestTranscriptCard(latest)
            }
        }
        .padding(.top, VoxtSpacing.sp2)
    }

    /// First-run focus: one obvious next step to get the Voxt keyboard working in any app.
    private var keyboardOnboardingCard: some View {
        VStack(alignment: .leading, spacing: VoxtSpacing.sp4) {
            Text(L("Speak in any app"))
                .font(.system(size: 26, weight: .semibold))
                .tracking(-0.45)
                .foregroundStyle(theme.colors.textPrimary.color)

            VoxtCard(surface: .filled, padding: VoxtSpacing.sp4) {
                VStack(alignment: .leading, spacing: VoxtSpacing.sp3) {
                    if model.isKeyboardAddedInSystem {
                        VStack(alignment: .leading, spacing: VoxtSpacing.sp1) {
                            Text(L("Voxt keyboard"))
                                .voxtText(.cardTitle)
                                .foregroundStyle(theme.colors.textPrimary.color)
                            Text(L("Keeps voice input ready in every app."))
                                .voxtText(.footnote)
                                .foregroundStyle(theme.colors.textSecondary.color)
                        }

                        Button {
                            VoxtHaptics.mediumImpact()
                            Task { await model.activateKeyboardNow() }
                        } label: {
                            Text(L("Activate keyboard"))
                        }
                        .buttonStyle(.voxt(.primary, size: .regular, fullWidth: true))
                    } else {
                        VStack(alignment: .leading, spacing: VoxtSpacing.sp1) {
                            Text(L("Enable Voxt keyboard"))
                                .voxtText(.cardTitle)
                                .foregroundStyle(theme.colors.textPrimary.color)
                            Text(L("Add Voxt in Keyboards and allow Full Access."))
                                .voxtText(.footnote)
                                .foregroundStyle(theme.colors.textSecondary.color)
                        }

                        #if os(iOS)
                        Button {
                            VoxtHaptics.lightImpact()
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack(spacing: VoxtSpacing.sp2) {
                                Text(L("Open Settings"))
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                        }
                        .buttonStyle(.voxt(.primary, size: .regular, fullWidth: true))
                        #endif

                        NavigationLink {
                            KeyboardSettings(model: model)
                        } label: {
                            HStack(spacing: 4) {
                                Text(L("How it works"))
                                    .voxtText(.footnote)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(theme.colors.textSecondary.color)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Daily state once the keyboard is active: whisper-light one-line status.
    private var keyboardReadyHeader: some View {
        NavigationLink {
            KeyboardSettings(model: model)
        } label: {
            HStack(spacing: VoxtSpacing.sp2) {
                VoxtStatusDot(active: true)
                Text(L("Voxt keyboard is ready"))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textPrimary.color)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.colors.textMuted.color)
            }
            .padding(.horizontal, VoxtSpacing.sp4)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: VoxtRadius.card, style: .continuous)
                    .fill(theme.colors.elevatedCard.color)
            )
            .overlay(
                RoundedRectangle(cornerRadius: VoxtRadius.card, style: .continuous)
                    .strokeBorder(theme.colors.divider.color, lineWidth: VoxtBorder.hairline)
            )
        }
        .buttonStyle(.plain)
    }

    /// Live scratchpad so users can switch to Voxt keyboard and hit the Wow Moment right here.
    private var keyboardPlaygroundCard: some View {
        VStack(alignment: .leading, spacing: VoxtSpacing.sp2) {
            VoxtTextArea(
                text: $scratchpad,
                placeholder: L("Tap here to try Voxt keyboard…"),
                isFocused: tryingKeyboard,
                minHeight: tryingKeyboard ? 124 : 96
            )
            .focused($tryingKeyboard)

            if !scratchpad.isEmpty {
                HStack(spacing: VoxtSpacing.sp2) {
                    VoxtCopyButton(title: L("Copy"), copiedTitle: L("Copied")) {
                        Clipboard.copy(scratchpad)
                    }
                    Button(L("Clear")) {
                        scratchpad = ""
                    }
                    .buttonStyle(.voxt(.ghost, size: .compact))
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func latestTranscriptCard(_ latest: HistoryEntry) -> some View {
        VoxtCard(surface: .outlined, padding: VoxtSpacing.sp4) {
            VStack(alignment: .leading, spacing: VoxtSpacing.sp3) {
                HStack {
                    Text(L("Latest"))
                        .voxtText(.caption)
                        .foregroundStyle(theme.colors.textSecondary.color)
                    Spacer()
                    Text(latest.date, style: .relative)
                        .voxtText(.caption)
                        .foregroundStyle(theme.colors.textMuted.color)
                }
                Text(latest.title.isEmpty ? latest.result : latest.title)
                    .voxtText(.body)
                    .foregroundStyle(theme.colors.textPrimary.color)
                    .lineLimit(3)
                HStack(spacing: VoxtSpacing.sp2) {
                    VoxtCopyButton(title: L("Copy"), copiedTitle: L("Copied")) {
                        Clipboard.copy(latest.result)
                    }
                    Spacer()
                    Button(action: onOpenHistory) {
                        HStack(spacing: 4) {
                            Text(L("History"))
                                .voxtText(.caption)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(theme.colors.textSecondary.color)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Translate / Rewrite Composer (On-Demand)

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: VoxtSpacing.sp3) {
            HStack(spacing: VoxtSpacing.sp2) {
                if session.feature == .translate {
                    Text(L("Speak, or type below, and Voxt translates it into %@.", model.languageName(model.settings.translate.targetLanguage)))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !model.languages.isEmpty {
                        Menu {
                            ForEach(model.languages) { language in
                                Button {
                                    model.settings.translate.targetLanguage = language.code
                                } label: {
                                    if language.code == model.settings.translate.targetLanguage {
                                        Label(language.displayName(chinese: showsChinese), systemImage: "checkmark")
                                    } else {
                                        Text(language.displayName(chinese: showsChinese))
                                    }
                                }
                            }
                        } label: {
                            VoxtActionChip(
                                model.languageName(model.settings.translate.targetLanguage),
                                trailingSymbol: "chevron.down",
                                style: .outlined
                            )
                        }
                        .disabled(session.isBusy)
                    }
                } else {
                    Text(session.turns.isEmpty
                         ? L("Paste a text and say what to do with it, or just say what to write.")
                         : L("Say what to change in the answer."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if session.feature == .translate || session.turns.isEmpty {
                VoxtTextArea(
                    text: $session.source,
                    placeholder: session.feature == .translate ? L("Text to translate (optional)") : L("Text to rewrite (optional)"),
                    isFocused: editing
                )
                .disabled(session.isBusy)
                .focused($editing)
                .accessibilityIdentifier("voice.source")
            }

            HStack(spacing: VoxtSpacing.sp2) {
                if session.feature == .translate || session.turns.isEmpty {
                    Button(L("Paste")) {
                        session.source = Clipboard.text ?? session.source
                    }
                    .buttonStyle(.voxt(.subtle, size: .compact))
                    .disabled(session.isBusy)
                }
                if !session.source.isEmpty && (session.feature == .translate || session.turns.isEmpty) {
                    Button(L("Clear")) {
                        session.source = ""
                    }
                    .buttonStyle(.voxt(.ghost, size: .compact))
                    .disabled(session.isBusy)
                }
                if session.feature == .translate {
                    Button(L("Translate text")) {
                        editing = false
                        session.translateTyped()
                    }
                    .buttonStyle(.voxt(session.source.isEmpty ? .secondary : .primary, size: .compact))
                    .disabled(session.isBusy || session.source.isEmpty)
                    .accessibilityIdentifier("voice.translate")
                }
                Spacer(minLength: 0)
                if session.feature == .rewrite && !session.turns.isEmpty {
                    Button(L("New conversation")) {
                        session.clearConversation()
                    }
                    .buttonStyle(.voxt(.subtle, size: .compact))
                    .disabled(session.isBusy)
                }
            }
        }
    }

    private var turnsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: VoxtSpacing.sp2) {
                ForEach(Array(session.turns.enumerated()), id: \.offset) { index, turn in
                    VoxtBadge("\(index + 1). \(turn.instruction)")
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - Floating Liquid Glass Voice Note Stage

    @ViewBuilder
    private var floatingVoiceStage: some View {
        Group {
            if editing && !session.isBusy {
                // Keep `voice.record` reachable right above the software keyboard.
                VoxtGlassContainer(spacing: 12) {
                    HStack(spacing: VoxtSpacing.sp3) {
                        Button(L("Done")) {
                            editing = false
                        }
                        .buttonStyle(.voxt(.glass, size: .compact))

                        Spacer(minLength: VoxtSpacing.sp2)

                        VoxtMicOrb(
                            state: .idle,
                            style: .compact,
                            accessibilityLabel: L("Start recording")
                        ) {
                            editing = false
                            Task { await session.start() }
                        }
                        .accessibilityIdentifier("voice.record")
                    }
                }
                .padding(.horizontal, VoxtSpacing.gutter)
                .padding(.vertical, VoxtSpacing.sp2)
            } else {
                VStack(spacing: VoxtSpacing.sp2) {
                    activeStatusPill

                    VoxtGlassContainer(spacing: 18) {
                        switch session.state {
                        case .recording:
                            HStack(spacing: VoxtSpacing.sp4) {
                                VoxtIconButton(
                                    symbol: "xmark",
                                    style: .glass,
                                    diameter: 48,
                                    accessibilityLabel: L("Cancel")
                                ) {
                                    VoxtHaptics.lightImpact()
                                    session.cancel()
                                }
                                .voxtGlassID("voice.stage.cancel", in: stageNamespace)

                                VoxtVoiceCaptureCapsule(
                                    mode: .recording(levels: session.levels, level: session.level),
                                    width: 196,
                                    height: 74,
                                    accessibilityLabel: L("Stop recording")
                                ) {
                                    VoxtHaptics.mediumImpact()
                                    session.stop()
                                }
                                .accessibilityIdentifier("voice.record")

                                Color.clear.frame(width: 48, height: 48)
                            }

                        case .starting, .recognizing, .composing:
                            HStack(spacing: VoxtSpacing.sp4) {
                                VoxtIconButton(
                                    symbol: "xmark",
                                    style: .glass,
                                    diameter: 48,
                                    accessibilityLabel: L("Cancel")
                                ) {
                                    VoxtHaptics.lightImpact()
                                    session.cancel()
                                }
                                .voxtGlassID("voice.stage.cancel", in: stageNamespace)

                                VoxtVoiceCaptureCapsule(
                                    mode: .processing(label: processingShortLabel),
                                    width: 196,
                                    height: 74,
                                    accessibilityLabel: L("Cancel")
                                ) {
                                    session.cancel()
                                }
                                .accessibilityIdentifier("voice.record")

                                Color.clear.frame(width: 48, height: 48)
                            }

                        case .idle, .done, .failed:
                            ZStack {
                                if !reduceMotion {
                                    Circle()
                                        .stroke(theme.colors.ink.color.opacity(invitePulse ? 0.04 : 0.14), lineWidth: 1)
                                        .frame(width: invitePulse ? 104 : 90, height: invitePulse ? 104 : 90)
                                        .allowsHitTesting(false)
                                }
                                VoxtMicOrb(
                                    state: .idle,
                                    style: .glassRing,
                                    diameter: 82,
                                    accessibilityLabel: L("Start recording")
                                ) {
                                    editing = false
                                    tryingKeyboard = false
                                    VoxtHaptics.mediumImpact()
                                    Task { await session.start() }
                                }
                                .accessibilityIdentifier("voice.record")
                            }
                            .frame(width: 108, height: 108)
                        }
                    }
                    .animation(VoxtMotion.resolved(VoxtMotion.stage, reduceMotion: reduceMotion), value: session.state)

                    if !session.isBusy {
                        Text(session.feature == .transcribe ? L("Quick voice note") : L("Tap to speak"))
                            .voxtText(.caption)
                            .foregroundStyle(theme.colors.textSecondary.color)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, VoxtSpacing.gutter)
                .padding(.top, VoxtSpacing.sp2)
                .padding(.bottom, VoxtSpacing.sp3)
            }
        }
    }

    @ViewBuilder
    private var activeStatusPill: some View {
        switch session.state {
        case .recording:
            VoxtStatusPill(
                L("Listening… tap to stop"),
                textIdentifier: "voice.status",
                useGlass: true,
                leading: { VoxtRecordingDot() },
                trailing: { VoxtElapsedTimer(since: session.startedAt) }
            )
        case .recognizing:
            VoxtStatusPill(
                L("Recognising speech…"),
                textIdentifier: "voice.status",
                useGlass: true,
                leading: {
                    Image(systemName: "waveform")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(theme.colors.textSecondary.color)
                }
            )
        case .composing:
            VoxtStatusPill(
                L("Asking the language model…"),
                textIdentifier: "voice.status",
                useGlass: true,
                leading: {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(theme.colors.textSecondary.color)
                }
            )
        case .idle, .starting, .done, .failed:
            EmptyView()
        }
    }

    private var processingShortLabel: String {
        switch session.state {
        case .composing: return L("Asking the language model…")
        default: return L("Recognising speech…")
        }
    }
}

/// The session's result: elevated monochrome card with copy confirmation,
/// share, workflow handoffs, and collapsible raw recognition text.
struct ResultCard: View {
    @ObservedObject var session: VoiceSession
    var onHandoff: (Feature) -> Void = { _ in }
    @Environment(\.locale) private var locale
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        let _ = locale
        if session.state == .done, !session.result.isEmpty {
            VoxtCard(surface: .elevated) {
                VStack(alignment: .leading, spacing: VoxtSpacing.sp3) {
                    if !session.title.isEmpty {
                        Text(session.title)
                            .voxtText(.cardTitle)
                            .foregroundStyle(theme.colors.textPrimary.color)
                    }
                    Text(session.result)
                        .voxtText(.body)
                        .foregroundStyle(theme.colors.textPrimary.color)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("voice.result")
                    if let problem = session.warningProblem {
                        VoxtNotice(tone: .warning, message: L("Kept as recognised: %@", problem.message))
                    }
                    HStack(spacing: VoxtSpacing.sp2) {
                        VoxtCopyButton(title: L("Copy"), copiedTitle: L("Copied")) {
                            Clipboard.copy(session.result)
                        }
                        ShareLink(item: session.result) { Label(L("Share"), systemImage: "square.and.arrow.up") }
                            .buttonStyle(.voxt(.subtle, size: .compact))
                        Spacer(minLength: 0)
                        if session.feature == .transcribe {
                            Button(L("Translate")) {
                                onHandoff(.translate)
                            }
                            .buttonStyle(.voxt(.ghost, size: .compact))

                            Button(L("Rewrite")) {
                                onHandoff(.rewrite)
                            }
                            .buttonStyle(.voxt(.ghost, size: .compact))
                        }
                    }
                    if !session.speech.isEmpty && session.speech != session.result {
                        DisclosureGroup(L("What was recognised")) {
                            Text(session.speech)
                                .voxtText(.callout)
                                .foregroundStyle(theme.colors.textSecondary.color)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, VoxtSpacing.sp1)
                        }
                        .voxtText(.callout)
                        .foregroundStyle(theme.colors.textSecondary.color)
                    }
                }
            }
        }
    }
}
