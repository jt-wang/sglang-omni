import SwiftUI
import VoxtDesign
import VoxtKit

/// The voice screen: a single-hand monochrome + Liquid Glass voice instrument.
///
/// Top: mode picker + contextual pipeline / target-language controls.
/// Middle: source composer (Translate/Rewrite), live result card with quick handoffs,
/// or a calm latest-transcript card at rest.
/// Bottom: floating Liquid Glass voice stage that morphs cleanly between idle orb,
/// compact keyboard-open bar, live waveform capsule with thumb Cancel, and processing state.
struct VoiceView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: VoiceSession
    var onOpenHistory: () -> Void = {}
    var onOpenSettings: () -> Void = {}

    @FocusState private var editing: Bool
    @Namespace private var stageNamespace
    @Environment(\.voxtTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: VoxtSpacing.sp4) {
                Picker(L("Feature"), selection: $session.feature) {
                    ForEach(Feature.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("voice.feature")
                .disabled(session.isBusy)
                .onChange(of: session.feature) { _, feature in
                    model.settings.lastFeature = feature
                    session.clearConversation()
                }

                contextStrip

                if session.feature != .transcribe {
                    sourceEditor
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

                if shouldShowIdleOverview {
                    idleOverview
                }
            }
            .padding(.horizontal, VoxtSpacing.gutter)
            .padding(.top, VoxtSpacing.sp3)
            .padding(.bottom, VoxtSpacing.sp6)
        }
        .background(theme.colors.canvas.color.ignoresSafeArea())
        .voxtScrollEdgeSoft(.bottom)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            floatingVoiceStage
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Voxt")
        .inlineTitle()
        .toolbar {
            if session.isBusy {
                Button(L("Cancel"), role: .cancel) { session.cancel() }
            } else {
                Button(action: onOpenSettings) {
                    VoxtActionChip(
                        model.llmReady ? model.llmDisplayName : L("Setup model"),
                        style: .glass,
                        statusActive: model.llmReady
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Context Strip

    @ViewBuilder
    private var contextStrip: some View {
        HStack(spacing: VoxtSpacing.sp2) {
            switch session.feature {
            case .transcribe:
                Text(L("Speak, and Voxt writes it down, cleaned up by your language model."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading)

            case .translate:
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
                            symbol: "globe",
                            trailingSymbol: "chevron.down",
                            style: .outlined
                        )
                    }
                    .disabled(session.isBusy)
                }

            case .rewrite:
                Text(session.turns.isEmpty
                     ? L("Paste a text and say what to do with it, or just say what to write.")
                     : L("Say what to change in the answer."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Idle Overview (replaces the empty void on launch)

    private var shouldShowIdleOverview: Bool {
        session.feature == .transcribe && session.state == .idle && session.result.isEmpty
    }

    @ViewBuilder
    private var idleOverview: some View {
        VStack(spacing: VoxtSpacing.sp4) {
            if !model.llmReady {
                Button(action: onOpenSettings) {
                    VoxtCard(surface: .outlined, padding: VoxtSpacing.sp3) {
                        HStack(spacing: VoxtSpacing.sp3) {
                            VoxtIconBadge("key")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Add the API key in Settings → Language models."))
                                    .voxtText(.footnote)
                                    .foregroundStyle(theme.colors.textPrimary.color)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: VoxtSpacing.sp2)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.colors.textMuted.color)
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            if let latest = model.history.first {
                VoxtCard(surface: .filled, padding: VoxtSpacing.sp4) {
                    VStack(alignment: .leading, spacing: VoxtSpacing.sp3) {
                        HStack {
                            VoxtBadge(L("Latest"), symbol: latest.feature.symbol)
                            Spacer()
                            Text(latest.date, style: .relative)
                                .voxtText(.caption)
                                .foregroundStyle(theme.colors.textSecondary.color)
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
            } else {
                VStack(spacing: VoxtSpacing.sp2) {
                    HStack(spacing: VoxtSpacing.sp2) {
                        VoxtActionChip(model.speechDisplayName, symbol: "waveform", style: .subtle)
                        VoxtActionChip(model.llmDisplayName, symbol: "sparkles", style: .subtle)
                    }
                }
                .padding(.top, VoxtSpacing.sp6)
            }
        }
    }

    // MARK: - Source Editor & Rewrite Turns

    private var sourceEditor: some View {
        VStack(alignment: .leading, spacing: VoxtSpacing.sp2) {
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
                    Button(L("Paste"), systemImage: "doc.on.clipboard") {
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
                    Button(L("Translate text"), systemImage: "globe") {
                        editing = false
                        session.translateTyped()
                    }
                    .buttonStyle(.voxt(session.source.isEmpty ? .secondary : .primary, size: .compact))
                    .disabled(session.isBusy || session.source.isEmpty)
                    .accessibilityIdentifier("voice.translate")
                }
                Spacer(minLength: 0)
                if session.feature == .rewrite && !session.turns.isEmpty {
                    Button(L("New conversation"), systemImage: "arrow.counterclockwise") {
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
                    VoxtBadge("\(index + 1). \(turn.instruction)", symbol: "quote.bubble")
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - Floating Liquid Glass Single-Hand Voice Stage

    @ViewBuilder
    private var floatingVoiceStage: some View {
        Group {
            if editing && !session.isBusy {
                // Keep `voice.record` reachable right above the software keyboard!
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
                        .voxtGlassID("voice.stage.orb", in: stageNamespace)
                    }
                }
                .padding(.horizontal, VoxtSpacing.gutter)
                .padding(.vertical, VoxtSpacing.sp2)
            } else {
                VStack(spacing: VoxtSpacing.sp3) {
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
                                .voxtGlassID("voice.stage.orb", in: stageNamespace)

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
                                .voxtGlassID("voice.stage.orb", in: stageNamespace)

                                Color.clear.frame(width: 48, height: 48)
                            }

                        case .idle, .done, .failed:
                            VoxtMicOrb(
                                state: .idle,
                                style: .glassRing,
                                diameter: 82,
                                accessibilityLabel: L("Start recording")
                            ) {
                                editing = false
                                VoxtHaptics.mediumImpact()
                                Task { await session.start() }
                            }
                            .accessibilityIdentifier("voice.record")
                            .voxtGlassID("voice.stage.orb", in: stageNamespace)
                        }
                    }
                    .animation(VoxtMotion.resolved(VoxtMotion.stage, reduceMotion: reduceMotion), value: session.state)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, VoxtSpacing.gutter)
                .padding(.top, VoxtSpacing.sp3)
                .padding(.bottom, VoxtSpacing.sp4)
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
                            Button {
                                onHandoff(.translate)
                            } label: {
                                Image(systemName: "globe")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .buttonStyle(.voxt(.ghost, size: .compact))
                            .accessibilityLabel(L("Translate"))

                            Button {
                                onHandoff(.rewrite)
                            } label: {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .buttonStyle(.voxt(.ghost, size: .compact))
                            .accessibilityLabel(L("Rewrite"))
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
