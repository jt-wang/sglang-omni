import SwiftUI
import VoxtDesign
import VoxtKit

/// The voice screen: pick a feature, hold nothing, tap to record and tap
/// again to stop; the result comes below, to copy or share.
struct VoiceView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: VoiceSession
    /// The source editor's keyboard: it goes when a session starts, so
    /// that the result below is not hidden behind it.
    @FocusState private var editing: Bool
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        ScrollView {
            VStack(spacing: VoxtSpacing.sp5) {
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
                hint
                if session.feature != .transcribe {
                    sourceEditor
                }
                ResultCard(session: session)
            }
            .padding(.horizontal, VoxtSpacing.gutter)
            .padding(.top, VoxtSpacing.sp4)
            .padding(.bottom, VoxtSpacing.sp6)
        }
        .background(theme.colors.canvas.color.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !editing {
                micDock
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Voxt")
        .inlineTitle()
        .toolbar {
            if session.isBusy {
                Button(L("Cancel"), role: .cancel) { session.cancel() }
            }
        }
    }

    private var micDock: some View {
        VStack(spacing: VoxtSpacing.sp3) {
            status
            VoxtMicOrb(
                state: micOrbState,
                accessibilityLabel: session.state == .recording ? L("Stop recording") : L("Start recording")
            ) {
                editing = false
                Task {
                    if session.state == .recording {
                        session.stop()
                    } else if !session.isBusy {
                        await session.start()
                    }
                }
            }
            .accessibilityIdentifier("voice.record")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, VoxtSpacing.gutter)
        .padding(.top, VoxtSpacing.sp4)
        .padding(.bottom, VoxtSpacing.sp5)
        .background(
            theme.colors.canvas.color
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(theme.colors.divider.color)
                        .frame(height: VoxtBorder.hairline)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var micOrbState: VoxtMicOrbState {
        switch session.state {
        case .recording:
            return .recording(level: session.level)
        case .starting, .recognizing, .composing:
            return .busy
        case .idle, .done, .failed:
            return .idle
        }
    }

    private var hint: some View {
        Group {
            switch session.feature {
            case .transcribe:
                Text(L("Speak, and Voxt writes it down, cleaned up by your language model."))
            case .translate:
                Text(L("Speak, or type below, and Voxt translates it into %@.", model.languageName(model.settings.translate.targetLanguage)))
            case .rewrite:
                Text(session.turns.isEmpty
                     ? L("Paste a text and say what to do with it, or just say what to write.")
                     : L("Say what to change in the answer."))
            }
        }
        .voxtText(.callout)
        .foregroundStyle(theme.colors.textSecondary.color)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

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
                if session.feature == .translate {
                    Button(L("Translate text"), systemImage: "globe") {
                        editing = false
                        session.translateTyped()
                    }
                    .buttonStyle(.voxt(.secondary, size: .compact))
                    .disabled(session.isBusy || session.source.isEmpty)
                    .accessibilityIdentifier("voice.translate")
                }
                Spacer(minLength: 0)
                if session.feature == .rewrite && !session.turns.isEmpty {
                    Button(L("New conversation"), systemImage: "arrow.counterclockwise") { session.clearConversation() }
                        .buttonStyle(.voxt(.subtle, size: .compact))
                        .disabled(session.isBusy)
                }
            }
        }
    }

    private var status: some View {
        Group {
            switch session.state {
            case .idle, .starting, .done:
                EmptyView()
            case .recording:
                Text(L("Listening… tap to stop"))
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .multilineTextAlignment(.center)
            case .recognizing:
                Label(L("Recognising speech…"), systemImage: "waveform")
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .multilineTextAlignment(.center)
            case .composing:
                Label(L("Asking the language model…"), systemImage: "sparkles")
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .multilineTextAlignment(.center)
            case .failed(let problem):
                VoxtNotice(tone: .error, message: problem.message)
            }
        }
        .accessibilityIdentifier("voice.status")
    }
}

/// The session's result: the title of a written answer, the text, and
/// what was recognised.
struct ResultCard: View {
    @ObservedObject var session: VoiceSession
    @Environment(\.locale) private var locale
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        let _ = locale
        if session.state == .done, !session.result.isEmpty {
            VoxtCard(surface: .filled) {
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
                        Button(L("Copy"), systemImage: "doc.on.doc") { Clipboard.copy(session.result) }
                            .buttonStyle(.voxt(.secondary, size: .compact))
                        ShareLink(item: session.result) { Label(L("Share"), systemImage: "square.and.arrow.up") }
                            .buttonStyle(.voxt(.subtle, size: .compact))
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
