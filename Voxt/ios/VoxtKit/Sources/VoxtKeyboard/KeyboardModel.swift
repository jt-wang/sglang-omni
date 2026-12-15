import Foundation
import VoxtBridge

/// What the keyboard types into: the other app's text field (the
/// extension's UITextDocumentProxy).
@MainActor
public protocol TextInput: AnyObject {
    var isReadyForInput: Bool { get }
    var documentIdentifier: UUID? { get }
    var documentContextBeforeInput: String? { get }
    var documentContextAfterInput: String? { get }
    var selectedText: String? { get }
    func insertText(_ text: String)
    func deleteBackward()
}

public extension TextInput {
    var isReadyForInput: Bool { true }
}

/// Safely reads Objective-C `UITextDocumentProxy.documentIdentifier` without crashing when
/// `_UITextDocumentInterface` returns `nil` at runtime despite UIKit's `nonnull NSUUID *` header
/// (which otherwise traps in `UUID._unconditionallyBridgeFromObjectiveC(nil)` during `viewWillAppear`).
public enum SafeDocumentIdentifier {
    private static let selector = Selector(("documentIdentifier"))

    public static func read(from proxy: AnyObject?) -> UUID? {
        guard let proxy,
              proxy.responds(to: selector),
              let unmanaged = proxy.perform(selector) else {
            return nil
        }
        return (unmanaged.takeUnretainedValue() as? NSUUID) as UUID?
    }
}

/// The keyboard's side of the dictation: it asks the app (VoxtKit's
/// DictationHost) through the channel, shows the app's state and types
/// each answer once.
///
/// Pressing the button starts recording at once for the selected mode
/// (defaulting to transcribe); while the finger is down it can also slide
/// left to transcribe or right to translate. Recording continues after the
/// finger lifts until the user finishes or cancels. Without a live session
/// in the app, a press opens the app, which turns one on.
@MainActor
public final class KeyboardModel: ObservableObject {
    public enum Status: Equatable {
        /// The keyboard has no full access, so no shared container.
        case needsFullAccess
        /// No session in the app: a press opens it.
        case off
        case ready
        case recording(Float)
        case processing(translating: Bool)
        case failed(String)
    }

    /// Where a recording for this keyboard is.
    public enum Stage: Equatable {
        /// The finger is on the button choosing the feature.
        case choosing
        /// The finger lifted; a tap finishes.
        case listening
    }

    /// What the caption under the hero shows. A warning keeps the Undo
    /// pill beside it: an answer the app had to warn about is one the
    /// user is likelier to take back.
    public enum Caption: Equatable {
        /// What releasing the button will do.
        case choosing(DictationFeature)
        /// The app's words, with the Undo pill when the last answer can
        /// still be taken back.
        case warning(String, undo: Bool)
        /// The pill that takes back the last answer.
        case undo
        /// The idle hint.
        case speak
    }

    private struct Field: Equatable {
        let id: UUID?
        let before: String?
        let after: String?
        let selected: String?

        @MainActor init(_ input: TextInput) {
            id = input.documentIdentifier
            before = input.documentContextBeforeInput
            after = input.documentContextAfterInput
            selected = input.selectedText
        }
    }

    private struct Insertion {
        let text: String
        let replaced: String?
        let after: Field
    }

    private var insertion: Insertion? {
        didSet { canUndo = insertion != nil }
    }
    @Published public private(set) var canUndo = false
    @Published public private(set) var status: Status = .off
    /// A warning beside the last answer typed (the app's words).
    @Published public private(set) var note = ""
    /// A completed transcript that arrived after the user moved to a different text field,
    /// offered as a one-tap Copy pill so it is never lost or typed into the wrong app.
    @Published public private(set) var recoveryText: String?
    /// The take saved for this failure, or for a cancel just now.
    @Published public private(set) var saved: UUID?
    /// Recording for this keyboard, nil when not.
    @Published public private(set) var stage: Stage?
    /// The feature the recording is for (the view sets it as the finger slides).
    @Published public var choice = DictationFeature.transcribe
    /// The default feature selected in the mode pill before recording starts.
    @Published public private(set) var preferredChoice = DictationFeature.transcribe
    /// The UI language preference synced from the app ("", "en", "zh-Hans").
    @Published public private(set) var language = ""
    /// The recent levels, oldest first, for the waveform.
    @Published public private(set) var levels: [Float] = []
    /// When the recording started, for its timer.
    @Published public private(set) var startedAt: Date?
    /// Live streaming partial transcript mirrored from the host while recording.
    @Published public private(set) var liveTranscript = ""
    /// Active microphone display label while recording (e.g. "AirPods Pro" or "iPhone Microphone").
    @Published public private(set) var activeInputDevice: String?
    /// True only if in-keyboard mic startup takes > 150 ms (cold start / Bluetooth handoff) so
    /// users know not to speak into an unready mic; stays false on warm ~50 ms starts.
    @Published public private(set) var isConnectingMic = false
    /// True after an in-keyboard dictation failure so the user can jump to native 48 kHz HD mic
    /// (Route A) in one tap during noisy environments like buses or subways.
    @Published public private(set) var canSwitchToHDMic = false
    /// Suggested dictionary term detected when the user edits freshly inserted text.
    @Published public private(set) var dictionarySuggestion: DictionarySuggestion?
    /// Brief confirmation showing the term just added to the dictionary.
    @Published public private(set) var learnedDictionaryTerm: String?

    public var isRecording: Bool { stage != nil }

    /// The caption under the hero, as the view shows it: a warning does
    /// not hide the Undo pill.
    public var caption: Caption {
        if stage == .choosing { return .choosing(choice) }
        if let alert = alertMessage { return .warning(alert, undo: canUndo) }
        return canUndo ? .undo : .speak
    }

    /// The app's words for the caption: the failure it just reported, or
    /// the warning that came with the last answer.
    private var alertMessage: String? {
        switch status {
        case .failed(let message):
            return message.isEmpty ? nil : message
        case .ready:
            return note.isEmpty ? nil : note
        default:
            return nil
        }
    }

    static let levelCount = 24
    /// How long a saved take is shown after a cancel.
    var keptNotice: TimeInterval = 4
    private var cancelled: (command: Int, at: Date)?

    private let channel: DictationChannel?
    private let input: TextInput
    private let openApp: (URL) -> Void
    /// Optional decoupled in-keyboard capture backend (default nil = 100% Route A).
    private let inKeyboardBackend: InKeyboardVoiceBackend?
    /// True while the current recording/processing is handled by `inKeyboardBackend`.
    private var usingInKeyboardBackend = false
    private var inKeyboardProcessing = false
    /// Result completed while the keyboard was temporarily dismissed during in-keyboard processing.
    private var pendingInKeyboardResult: (text: String, documentID: UUID?)?
    /// Sticky error from the most recent failed in-keyboard dictation so the 1s poll never wipes it.
    private var inKeyboardError: String?
    /// Prevents repeated failed attempts if the experimental backend errored in this session.
    private var inKeyboardDisabledUntilRefresh = false
    /// When the user explicitly tapped "Use HD Mic" for a noisy environment, stay on Route A
    /// while the container host remains alive (avoiding CoreAudio/WebKit contention), then
    /// automatically return to fast in-keyboard capture once the host expires.
    private var preferRouteAWhileHostAlive = false
    var connectingHintDelay: Duration = .milliseconds(150)
    private var connectingHintTask: Task<Void, Never>?
    /// How often the keyboard reads the state when no notification comes
    /// (the app's heartbeat running out, a missed notification).
    var poll: Duration = .seconds(1)
    private var lastTyped: Int
    /// The start sent for this recording: the app's state after it tells
    /// whether the recording ended on the app's side.
    private var started = 0
    /// The stop sent, until the app has handled it: the keyboard shows the
    /// answer being written meanwhile.
    private var awaitingStop: Int?
    private var observation: DarwinObservation?
    private var polling: Task<Void, Never>?
    var insertionVerifyDelay: Duration = .milliseconds(120)
    private var verifyInsertionTask: Task<Void, Never>?
    var learnedNoticeDuration: Duration = .milliseconds(2500)
    private var learnedNoticeTask: Task<Void, Never>?
    private var localTrackedInsertion: TrackedInsertion?
    /// Between appear and disappear: a notification that comes later
    /// types nothing.
    private var onScreen = false
    private var pendingReturnCheck = false
    /// Document identifier where the current or most recent dictation started,
    /// so returning to the same field after a brief dismiss auto-inserts at the caret.
    private var recordingDocumentID: UUID?
    /// Avoids re-reading language.json on 100 ms recording level ticks.
    private static let languageRefreshInterval: TimeInterval = 5
    private var lastPhase: DictationState.Phase?
    private var lastLanguageCheck = Date.distantPast

    public init(
        channel: DictationChannel?,
        input: TextInput,
        openApp: @escaping (URL) -> Void,
        inKeyboardBackend: InKeyboardVoiceBackend? = nil
    ) {
        self.channel = channel
        self.input = input
        self.openApp = openApp
        self.inKeyboardBackend = inKeyboardBackend
        // A keyboard recreated after an extension reload does not blindly auto-type
        // into an unknown field, but surfaces any fresh unacknowledged answer for
        // 1-tap Insert/Copy so dictated text is never silently lost.
        if let state = channel?.state() {
            lastTyped = state.resultID
            if state.resultID > (channel?.acknowledgedResultID() ?? 0),
               !state.result.isEmpty,
               state.isAlive(at: Date()) {
                recoveryText = state.result
            }
        } else {
            lastTyped = 0
        }
        inKeyboardBackend?.setAvailabilityChangeHandler { [weak self] in
            guard let self else { return }
            self.follow()
            self.prewarmInKeyboardIfNeeded()
        }
        refresh(checkLanguage: true)
    }

    deinit {
        polling?.cancel()
        verifyInsertionTask?.cancel()
        learnedNoticeTask?.cancel()
        connectingHintTask?.cancel()
    }

    /// The keyboard is on screen: follows the app's state, re-attaches to any
    /// ongoing host recording/processing, and inserts an answer that finished
    /// while briefly dismissed if the user returned to the same text field.
    public func appear() {
        onScreen = true
        let now = Date()
        if usingInKeyboardBackend && inKeyboardProcessing {
            show(.processing(translating: choice == .translate))
        } else if input.isReadyForInput, let pending = consumePendingInKeyboardResult() {
            let sameField = pending.documentID != nil && input.documentIdentifier?.uuidString == pending.documentID
            if sameField {
                insert(pending.text, at: Field(input))
            } else {
                recoveryText = pending.text
            }
            show(.ready)
        }
        if stage == nil && !inKeyboardProcessing && input.isReadyForInput,
           let interrupted = channel?.consumeInterruptedInKeyboardRecording(now: now),
           let backend = inKeyboardBackend,
           backend.isAvailable {
            backend.prependPrefixPCM(interrupted.pcm16)
            backend.prependPrefixTranscript(interrupted.recording.liveTranscript)
            preferredChoice = interrupted.recording.feature
            choice = interrupted.recording.feature
            if startInKeyboardCapture(using: backend, resumedFrom: interrupted.recording) {
                channel?.appendKeyboardDiagnostic(
                    event: "kb.webkit.auto_resumed",
                    detail: "prefixBytes=\(interrupted.pcm16.count) prefixChars=\(interrupted.recording.liveTranscript.count)"
                )
            } else {
                backend.prependPrefixPCM(Data())
                backend.prependPrefixTranscript("")
            }
        }
        if let state = channel?.state() {
            let alive = state.isAlive(at: now)
            if alive && state.phase == .recording {
                if stage == nil {
                    stage = .listening
                    choice = state.feature
                    if startedAt == nil { startedAt = now }
                }
            } else if pendingReturnCheck && state.resultID > lastTyped && !state.result.isEmpty {
                if !input.isReadyForInput {
                    // Wait for viewDidAppear / live textDocumentProxy before consuming.
                } else {
                    pendingReturnCheck = false
                    let sameField = recordingDocumentID != nil && input.documentIdentifier == recordingDocumentID
                    if sameField {
                        // Let refresh() insert the answer at the caret immediately.
                    } else {
                        if recordingDocumentID != nil || awaitingStop != nil {
                            recoveryText = state.result
                        }
                        lastTyped = max(lastTyped, state.resultID)
                        try? channel?.acknowledge(state.resultID)
                        recordingDocumentID = nil
                    }
                }
            } else if pendingReturnCheck && state.resultID > lastTyped {
                pendingReturnCheck = false
                lastTyped = max(lastTyped, state.resultID)
                if !state.result.isEmpty {
                    try? channel?.acknowledge(state.resultID)
                }
            } else if input.isReadyForInput {
                pendingReturnCheck = false
            }
            if !alive || state.phase != .processing {
                awaitingStop = nil
            }
        } else {
            awaitingStop = nil
        }
        refresh(checkLanguage: true)
        checkForDictionaryCorrection()
        maybeAutoStartAfterWake(now: now)
        guard let channel, observation == nil else { return }
        observation = channel.observe(.state) { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        let poll = self.poll
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: poll)
                guard let self, !Task.isCancelled else { return }
                self.follow()
            }
        }
    }

    /// The keyboard left the screen: pause local observers and polling while
    /// letting any active host recording continue uninterrupted (just like
    /// screen-lock background recording), so returning to the keyboard resumes seamlessly.
    public func disappear() {
        onScreen = false
        pendingReturnCheck = true
        observation = nil
        polling?.cancel()
        polling = nil
        verifyInsertionTask?.cancel()
        verifyInsertionTask = nil
        insertion = nil
        if usingInKeyboardBackend {
            if inKeyboardProcessing {
                // Mic is already released; keep in-flight ASR/LLM processing alive across
                // keyboard dismiss/reopen just like Route A!
                return
            }
            // Extension-hosted WebKit mic capture is suspended by iOS once the keyboard
            // leaves the screen. Persist the captured PCM16 prefix + active session to App
            // Group so reopening the keyboard immediately auto-resumes recording with zero
            // lost audio.
            if stage != nil {
                let capturedSoFar = inKeyboardBackend?.snapshotCapturedPCM() ?? Data()
                let record = InterruptedInKeyboardRecording(
                    feature: choice,
                    documentID: recordingDocumentID?.uuidString,
                    startedAt: startedAt ?? Date(),
                    interruptedAt: Date(),
                    liveTranscript: liveTranscript
                )
                channel?.saveInterruptedInKeyboardRecording(record, pcm16: capturedSoFar)
                channel?.appendKeyboardDiagnostic(
                    event: "kb.webkit.paused_on_dismiss",
                    detail: "prefixBytes=\(capturedSoFar.count)"
                )
            }
            inKeyboardBackend?.cancel()
            inKeyboardBackend?.onKeyboardDismiss()
            connectingHintTask?.cancel()
            connectingHintTask = nil
            isConnectingMic = false
            usingInKeyboardBackend = false
            inKeyboardProcessing = false
            stage = nil
            liveTranscript = ""
            activeInputDevice = nil
            startedAt = nil
            levels = []
            return
        }
        // Close any idle reused WebKit AudioContext on dismiss so iOS backgrounding
        // never leaves a stale 'interrupted' context across keyboard hide/show cycles.
        inKeyboardBackend?.onKeyboardDismiss()
        if stage == .choosing {
            // Finger lifted or keyboard closed while choosing: keep listening in host.
            stage = .listening
        }
    }

    /// Releases any idle in-keyboard WebKit resources when iOS signals memory pressure.
    public func handleMemoryWarning() {
        channel?.appendKeyboardDiagnostic(event: "kb.lifecycle", detail: "memory_warning active=\(usingInKeyboardBackend)")
        if !usingInKeyboardBackend {
            inKeyboardBackend?.teardown()
        }
    }

    /// Pre-warms the in-keyboard WebKit backend once the keyboard is visible with a valid
    /// window and frame (called asynchronously after `viewDidAppear`, never in `viewDidLoad`).
    public func prewarmInKeyboardIfNeeded() {
        guard onScreen, !usingInKeyboardBackend, let backend = inKeyboardBackend, backend.isAvailable else {
            return
        }
        backend.prewarmIfNeeded()
    }

    /// A finger on the button: starts recording, cancels an answer being
    /// written, or opens the app without a session. While listening, the
    /// touch is the tap that finishes (on release).
    public func press() {
        guard let channel else {
            show(.needsFullAccess)
            return
        }
        guard stage == nil else { return }
        if inKeyboardProcessing {
            inKeyboardBackend?.cancel()
            usingInKeyboardBackend = false
            inKeyboardProcessing = false
            inKeyboardError = nil
            refresh()
            return
        }
        inKeyboardError = nil
        canSwitchToHDMic = false
        pendingInKeyboardResult = nil
        channel.clearPendingInKeyboardResult()
        channel.clearInterruptedInKeyboardRecording()
        // Prefer experimental in-keyboard capture ONLY when explicitly enabled & available
        // AND no container-app recording/processing is already active; otherwise Route A.
        let hostState = channel.state()
        let hostAlive = hostState?.isAlive(at: Date()) == true
        if !hostAlive {
            preferRouteAWhileHostAlive = false
        }
        let hostBusy = hostAlive && (hostState?.phase == .recording || hostState?.phase == .processing)
        if !hostBusy, !preferRouteAWhileHostAlive, !inKeyboardDisabledUntilRefresh, let backend = inKeyboardBackend, backend.isAvailable {
            if startInKeyboardCapture(using: backend) {
                return
            }
            channel.appendKeyboardDiagnostic(event: "kb.webkit.start_refused")
            // Start refused: fall through immediately to Route A below.
        }
        guard let state = hostState, hostAlive else {
            channel.setPendingAutoRecord(PendingAutoRecord(feature: preferredChoice))
            openApp(DictationChannel.startURL)
            return
        }
        if awaitingStop != nil {
            awaitingStop = nil
            send(.cancel)
            show(.ready)
            return
        }
        switch state.phase {
        case .processing:
            send(.cancel)
        case .recording:
            // Re-attach to an already-active host recording (e.g. after keyboard
            // extension reload while recording continued in the background).
            stage = .listening
            choice = state.feature
            if startedAt == nil { startedAt = Date() }
            if recordingDocumentID == nil { recordingDocumentID = input.documentIdentifier }
            show(.recording(state.level))
        default:
            guard let id = send(.start) else { return }
            insertion = nil
            recoveryText = nil
            clearDictionaryLearningState(clearTracked: true)
            saved = nil
            cancelled = nil
            recordingDocumentID = input.documentIdentifier
            started = id
            stage = .choosing
            choice = preferredChoice
            note = ""
            liveTranscript = ""
            levels = []
            startedAt = Date()
            show(.recording(0))
        }
    }

    /// Selects the active feature from the mode switcher, applying immediately
    /// when idle or while listening.
    public func select(_ feature: DictationFeature) {
        preferredChoice = feature
        if stage != .choosing {
            choice = feature
        }
    }

    /// The finger lifted: after choosing, recording goes on for choice;
    /// after the tap while listening, the recording finishes.
    public func release() {
        switch stage {
        case .choosing: stage = .listening
        case .listening: finish()
        case nil: break
        }
    }

    /// Stops recording and has the app run the chosen feature.
    public func finish() {
        guard stage != nil else { return }
        stage = nil
        liveTranscript = ""
        activeInputDevice = nil
        connectingHintTask?.cancel()
        connectingHintTask = nil
        isConnectingMic = false
        if usingInKeyboardBackend, let backend = inKeyboardBackend {
            inKeyboardProcessing = true
            let selected = choice
            show(.processing(translating: selected == .translate))
            backend.finish(feature: selected) { [weak self] outcome in
                guard let self, self.usingInKeyboardBackend else { return }
                self.usingInKeyboardBackend = false
                self.inKeyboardProcessing = false
                switch outcome {
                case .success(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        self.channel?.appendKeyboardDiagnostic(event: "kb.webkit.empty")
                        self.inKeyboardError = "No speech was heard."
                        self.canSwitchToHDMic = true
                        self.show(.failed("No speech was heard."))
                    } else if self.onScreen && self.input.isReadyForInput {
                        self.channel?.appendKeyboardDiagnostic(event: "kb.webkit.delivered", detail: "chars=\(trimmed.count)")
                        self.inKeyboardError = nil
                        self.canSwitchToHDMic = false
                        self.insert(trimmed, at: Field(self.input))
                        self.show(.ready)
                    } else {
                        self.channel?.appendKeyboardDiagnostic(event: "kb.webkit.recovery", detail: "chars=\(trimmed.count)")
                        self.inKeyboardError = nil
                        self.canSwitchToHDMic = false
                        self.pendingInKeyboardResult = (text: trimmed, documentID: self.recordingDocumentID)
                        self.channel?.savePendingInKeyboardResult(
                            PendingInKeyboardResult(text: trimmed, documentID: self.recordingDocumentID?.uuidString)
                        )
                        self.recoveryText = trimmed
                        self.show(.ready)
                    }
                case .failure(let error):
                    let message = error.localizedDescription.isEmpty ? "Transcription failed." : error.localizedDescription
                    self.channel?.appendKeyboardDiagnostic(event: "kb.webkit.finish_error", detail: message)
                    self.inKeyboardError = message
                    self.canSwitchToHDMic = true
                    self.show(.failed(message))
                }
            }
            return
        }
        show(.processing(translating: choice == .translate))
        liveTranscript = ""
        awaitingStop = send(.stop, feature: choice)
    }

    /// Cancels an active recording with its chosen feature.
    public func cancel() {
        guard stage != nil else { return }
        stage = nil
        liveTranscript = ""
        activeInputDevice = nil
        connectingHintTask?.cancel()
        connectingHintTask = nil
        isConnectingMic = false
        recordingDocumentID = nil
        channel?.clearInterruptedInKeyboardRecording()
        if usingInKeyboardBackend {
            inKeyboardBackend?.cancel()
            usingInKeyboardBackend = false
            inKeyboardProcessing = false
            refresh()
            return
        }
        cancelled = send(.cancel, feature: choice).map { ($0, Date()) }
        show(.ready)
    }

    /// Clears the recovery banner after the user copies or dismisses it.
    public func dismissRecovery() {
        recoveryText = nil
        if lastTyped > 0 {
            try? channel?.acknowledge(lastTyped)
        }
    }

    /// Inserts the recovered transcript at the current caret and clears the banner.
    public func insertRecovery() {
        guard let text = recoveryText, !text.isEmpty, input.isReadyForInput else { return }
        recoveryText = nil
        insert(text, at: Field(input), allowRetryAndRecovery: false)
        if lastTyped > 0 {
            try? channel?.acknowledge(lastTyped)
        }
    }

    /// Asks the app to run the saved take again.
    public func retry() {
        guard let take = saved else { return }
        saved = nil
        show(.processing(translating: false))
        awaitingStop = send(.retry, take: take)
    }

    /// Asks the app to delete the saved take.
    public func discardSaved() {
        guard let take = saved else { return }
        saved = nil
        cancelled = nil
        send(.discard, take: take)
    }

    /// Opens the main Voxt app directly (from the top-left shortcut button).
    public func openMainApp() {
        openApp(DictationChannel.appURL)
    }

    /// Opens History in the app.
    public func openHistory() { openApp(DictationChannel.historyURL) }

    /// One-tap escape hatch from in-keyboard WebKit mic to the container app's native
    /// 48 kHz AirPods Pro / hardware VoiceProcessingIO session (Route A) for noisy environments.
    public func switchToHDMic() {
        guard let channel else {
            show(.needsFullAccess)
            return
        }
        inKeyboardError = nil
        canSwitchToHDMic = false
        preferRouteAWhileHostAlive = true
        inKeyboardBackend?.cancel()
        inKeyboardBackend?.onKeyboardDismiss()
        usingInKeyboardBackend = false
        inKeyboardProcessing = false
        connectingHintTask?.cancel()
        connectingHintTask = nil
        isConnectingMic = false
        channel.clearInterruptedInKeyboardRecording()
        channel.appendKeyboardDiagnostic(event: "kb.webkit.switch_hd_mic")

        if let state = channel.state(), state.isAlive(at: Date()) {
            if let id = send(.start) {
                insertion = nil
                recoveryText = nil
                clearDictionaryLearningState(clearTracked: true)
                saved = nil
                cancelled = nil
                recordingDocumentID = input.documentIdentifier
                started = id
                stage = .listening
                choice = preferredChoice
                note = ""
                liveTranscript = ""
                activeInputDevice = nil
                levels = []
                startedAt = Date()
                show(.recording(0))
            } else {
                refresh()
            }
        } else {
            channel.setPendingAutoRecord(PendingAutoRecord(feature: preferredChoice))
            openApp(DictationChannel.startURL)
        }
    }

    /// Cancels an in-flight stop or processing request without ever starting a
    /// new recording or opening the app if processing already finished.
    public func cancelProcessing() {
        if usingInKeyboardBackend || inKeyboardProcessing {
            inKeyboardBackend?.cancel()
            usingInKeyboardBackend = false
            inKeyboardProcessing = false
            stage = nil
            liveTranscript = ""
            refresh()
            return
        }
        if awaitingStop != nil {
            awaitingStop = nil
            send(.cancel)
            show(.ready)
            return
        }
        guard let channel, let state = channel.state(), state.isAlive(at: Date()) else {
            refresh()
            return
        }
        if state.phase == .processing {
            send(.cancel)
        } else {
            refresh()
        }
    }

    /// Opens the Voxt app when no session is alive; otherwise refreshes state
    /// without starting an orphaned recording.
    public func activateApp() {
        guard let channel else {
            show(.needsFullAccess)
            return
        }
        if let backend = inKeyboardBackend, backend.isAvailable {
            refresh()
            return
        }
        if let state = channel.state(), state.isAlive(at: Date()) {
            refresh()
            return
        }
        channel.setPendingAutoRecord(PendingAutoRecord(feature: preferredChoice))
        openApp(DictationChannel.startURL)
    }

    /// Starts recording immediately when the user returns to the keyboard after
    /// tapping Speak while offline, eliminating the redundant second tap.
    private func maybeAutoStartAfterWake(now: Date) {
        guard onScreen,
              input.isReadyForInput,
              stage == nil,
              !inKeyboardProcessing,
              awaitingStop == nil,
              let channel,
              let state = channel.state(),
              state.isAlive(at: now),
              state.phase == .ready || state.phase == .done || state.phase == .failed,
              let pending = channel.consumePendingAutoRecord(now: now) else {
            return
        }
        guard let id = send(.start) else { return }
        insertion = nil
        recoveryText = nil
        clearDictionaryLearningState(clearTracked: true)
        saved = nil
        cancelled = nil
        preferredChoice = pending.feature
        choice = pending.feature
        recordingDocumentID = input.documentIdentifier
        started = id
        stage = .listening
        note = ""
        liveTranscript = ""
        levels = []
        startedAt = now
        show(.recording(0))
    }

    /// Consumes a pending in-keyboard result from memory or persisted App Group storage.
    private func consumePendingInKeyboardResult() -> PendingInKeyboardResult? {
        if let mem = pendingInKeyboardResult {
            pendingInKeyboardResult = nil
            channel?.clearPendingInKeyboardResult()
            return PendingInKeyboardResult(text: mem.text, documentID: mem.documentID?.uuidString)
        }
        return channel?.consumePendingInKeyboardResult()
    }

    /// Starts an experimental in-keyboard recording session with automatic fallback to Route A.
    private func startInKeyboardCapture(
        using backend: InKeyboardVoiceBackend,
        resumedFrom interrupted: InterruptedInKeyboardRecording? = nil
    ) -> Bool {
        insertion = nil
        recoveryText = nil
        clearDictionaryLearningState(clearTracked: true)
        channel?.clearPendingInKeyboardResult()
        saved = nil
        cancelled = nil
        note = ""
        liveTranscript = interrupted?.liveTranscript ?? ""
        activeInputDevice = nil
        canSwitchToHDMic = false
        isConnectingMic = false
        connectingHintTask?.cancel()
        let hintDelay = connectingHintDelay
        connectingHintTask = Task { [weak self] in
            try? await Task.sleep(for: hintDelay)
            guard let self, !Task.isCancelled, self.usingInKeyboardBackend, self.stage != nil else { return }
            self.isConnectingMic = true
        }
        levels = []
        startedAt = interrupted?.startedAt ?? Date()
        recordingDocumentID = input.documentIdentifier ?? interrupted?.documentID.flatMap(UUID.init(uuidString:))
        choice = interrupted?.feature ?? preferredChoice
        stage = interrupted != nil ? .listening : .choosing
        usingInKeyboardBackend = true
        inKeyboardProcessing = false
        show(.recording(0))

        channel?.appendKeyboardDiagnostic(event: "kb.webkit.start")
        backend.setStartedHandler { [weak self] in
            guard let self, self.usingInKeyboardBackend else { return }
            self.connectingHintTask?.cancel()
            self.connectingHintTask = nil
            if self.isConnectingMic {
                self.isConnectingMic = false
            }
        }
        backend.setPartialHandler { [weak self] partial in
            guard let self, self.usingInKeyboardBackend, self.stage != nil else { return }
            let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
            if self.liveTranscript != trimmed {
                self.liveTranscript = trimmed
            }
        }
        backend.setInputDeviceHandler { [weak self] device in
            guard let self, self.usingInKeyboardBackend, self.stage != nil else { return }
            let trimmed = device?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = (trimmed?.isEmpty == false) ? trimmed : nil
            if self.activeInputDevice != resolved {
                self.activeInputDevice = resolved
            }
        }
        let startedOK = backend.start(
            onLevel: { [weak self] level in
                guard let self, self.usingInKeyboardBackend, self.stage != nil else { return }
                self.connectingHintTask?.cancel()
                self.connectingHintTask = nil
                if self.isConnectingMic {
                    self.isConnectingMic = false
                }
                if self.levels.count >= Self.levelCount {
                    self.levels.removeFirst(self.levels.count - Self.levelCount + 1)
                }
                self.levels.append(level)
                self.show(.recording(level))
            },
            onFailure: { [weak self] reason in
                guard let self, self.usingInKeyboardBackend else { return }
                self.connectingHintTask?.cancel()
                self.connectingHintTask = nil
                self.isConnectingMic = false
                self.usingInKeyboardBackend = false
                self.inKeyboardProcessing = false
                self.inKeyboardDisabledUntilRefresh = true
                self.stage = nil
                self.liveTranscript = ""
                self.activeInputDevice = nil
                self.note = reason
                self.channel?.appendKeyboardDiagnostic(event: "kb.webkit.error", detail: reason)
                // Automatic fallback to Route A: if the container app is alive, start
                // normal recording immediately; otherwise open Voxt to activate Route A cleanly.
                if let state = self.channel?.state(), state.isAlive(at: Date()) {
                    self.channel?.appendKeyboardDiagnostic(event: "kb.webkit.fallback_route_a", detail: "host_alive")
                    if let id = self.send(.start) {
                        self.recordingDocumentID = self.input.documentIdentifier
                        self.started = id
                        self.stage = .listening
                        self.choice = self.preferredChoice
                        self.levels = []
                        self.startedAt = Date()
                        self.show(.recording(0))
                    } else {
                        self.refresh()
                    }
                } else {
                    self.channel?.appendKeyboardDiagnostic(event: "kb.webkit.fallback_route_a", detail: "open_app")
                    self.show(.off)
                    self.openApp(DictationChannel.startURL)
                }
            }
        )
        if !startedOK {
            usingInKeyboardBackend = false
            stage = nil
            return false
        }
        return true
    }

    public func type(_ text: String) {
        verifyInsertionTask?.cancel()
        verifyInsertionTask = nil
        insertion = nil
        input.insertText(text)
    }

    public func deleteBackward() {
        verifyInsertionTask?.cancel()
        verifyInsertionTask = nil
        insertion = nil
        input.deleteBackward()
    }

    /// The host can report our own insertion as a change.
    public func fieldChanged() {
        if let insertion, Field(input) != insertion.after {
            self.insertion = nil
        }
        checkForDictionaryCorrection()
    }

    /// Saves the currently suggested edit-to-dictionary correction and queues it
    /// to the container app so the very next dictation uses the learned term.
    public func acceptDictionarySuggestion() {
        guard let suggestion = dictionarySuggestion else { return }
        channel?.appendLearnedTerm(suggestion)
        channel?.clearDeferredCorrection(term: suggestion.term)
        dictionarySuggestion = nil
        clearTrackedInsertion()
        learnedNoticeTask?.cancel()
        learnedDictionaryTerm = suggestion.term
        let duration = learnedNoticeDuration
        learnedNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled else { return }
            if self.learnedDictionaryTerm == suggestion.term {
                self.learnedDictionaryTerm = nil
            }
        }
    }

    /// Dismisses the current dictionary suggestion without adding it.
    public func dismissDictionarySuggestion() {
        if let suggestion = dictionarySuggestion {
            channel?.clearDeferredCorrection(term: suggestion.term)
        }
        dictionarySuggestion = nil
        clearTrackedInsertion()
    }

    /// Inspects the current text field against the most recent tracked insertion
    /// using the 3-tier dictionary filter (proper nouns/OOV immediately, CJK homophones
    /// immediately, ordinary words only after repeated corrections).
    public func checkForDictionaryCorrection(now: Date = Date()) {
        guard stage == nil, !inKeyboardProcessing, input.isReadyForInput else { return }
        guard let tracked = channel?.trackedInsertion() ?? localTrackedInsertion else { return }
        if now.timeIntervalSince(tracked.insertedAt) > 300 {
            clearTrackedInsertion()
            if dictionarySuggestion != nil { dictionarySuggestion = nil }
            return
        }
        let currentDocID = input.documentIdentifier?.uuidString
        let decision = DictionaryLearner.evaluateCorrectionInField(
            tracked: tracked,
            beforeCaret: input.documentContextBeforeInput,
            afterCaret: input.documentContextAfterInput,
            currentDocumentID: currentDocID,
            now: now,
            knownTerms: channel?.knownTerms() ?? [],
            priorRepeatCount: { [weak self] key in
                self?.channel?.correctionCount(for: key, now: now) ?? 0
            }
        )
        switch decision {
        case .suggest(let suggestion):
            if dictionarySuggestion != suggestion {
                learnedNoticeTask?.cancel()
                learnedDictionaryTerm = nil
                dictionarySuggestion = suggestion
            }
        case .deferUntilRepeated(let suggestion):
            // Record silently once and clear tracked insertion so cursor moves
            // in the same dictation never double-count the same edit.
            channel?.recordDeferredCorrection(term: suggestion.term, now: now)
            clearTrackedInsertion()
        case .ignore:
            break
        }
    }

    private func recordTrackedInsertion(text: String, beforeInsertion: String?, documentID: UUID?) {
        let tracked = TrackedInsertion(
            text: text,
            prefixAnchor: DictionaryLearner.makePrefixAnchor(from: beforeInsertion),
            documentID: documentID?.uuidString
        )
        localTrackedInsertion = tracked
        channel?.saveTrackedInsertion(tracked)
        dictionarySuggestion = nil
    }

    private func clearTrackedInsertion() {
        localTrackedInsertion = nil
        channel?.clearTrackedInsertion()
    }

    private func clearDictionaryLearningState(clearTracked: Bool) {
        dictionarySuggestion = nil
        learnedNoticeTask?.cancel()
        learnedDictionaryTerm = nil
        if clearTracked {
            clearTrackedInsertion()
        }
    }

    /// Rechecks the caret because the host may not report a change.
    /// Restores replaced text, but the keyboard cannot reselect it.
    public func undo() {
        guard let insertion else { return }
        self.insertion = nil
        clearDictionaryLearningState(clearTracked: true)
        let field = Field(input)
        guard field.id == insertion.after.id, Self.answerAtCaret(readBack: field.before, answer: insertion.text),
              field.selected?.isEmpty != false else { return }
        for _ in 0..<insertion.text.count { input.deleteBackward() }
        if let replaced = insertion.replaced { input.insertText(replaced) }
    }

    private func insert(_ text: String, at now: Field, allowRetryAndRecovery: Bool = true) {
        verifyInsertionTask?.cancel()
        verifyInsertionTask = nil
        input.insertText(text)
        // Always record tracked insertion immediately so edit-to-dictionary works even
        // when the host app updates `documentContextBeforeInput` asynchronously (or when
        // starting from an empty field where `now.before == nil`).
        recordTrackedInsertion(text: text, beforeInsertion: now.before, documentID: now.id)
        let post = Field(input)
        if post.id == now.id, Self.answerAtCaret(readBack: post.before, answer: text), post.selected?.isEmpty != false {
            insertion = Insertion(text: text, replaced: now.selected?.isEmpty == false ? now.selected : nil, after: post)
            return
        }
        insertion = nil
        let hostUnchanged = (post == now) && !Self.answerAtCaret(readBack: post.before, answer: text)
        guard allowRetryAndRecovery, hostUnchanged else {
            return
        }
        let delay = insertionVerifyDelay
        verifyInsertionTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            let settled = Field(self.input)
            if settled.id == now.id, Self.answerAtCaret(readBack: settled.before, answer: text), settled.selected?.isEmpty != false {
                self.insertion = Insertion(text: text, replaced: now.selected?.isEmpty == false ? now.selected : nil, after: settled)
                return
            }
            // Only retry/recover when the host reported a readable non-nil context that
            // stayed identical (hosts with nil context can still accept text without read-back).
            guard now.before != nil, settled.before != nil else { return }
            if settled == now, self.onScreen, self.input.isReadyForInput {
                self.input.insertText(text)
                let retried = Field(self.input)
                if retried.id == now.id, Self.answerAtCaret(readBack: retried.before, answer: text), retried.selected?.isEmpty != false {
                    self.insertion = Insertion(text: text, replaced: now.selected?.isEmpty == false ? now.selected : nil, after: retried)
                    return
                }
                if retried == now {
                    self.clearTrackedInsertion()
                    self.channel?.appendKeyboardDiagnostic(event: "kb.insert.recovery", detail: "host_rejected_after_retry")
                    self.recoveryText = text
                }
            } else if settled == now {
                self.clearTrackedInsertion()
                self.channel?.appendKeyboardDiagnostic(event: "kb.insert.recovery", detail: "not_on_screen_or_not_ready")
                self.recoveryText = text
            }
        }
    }

    /// True when the read-back puts the answer immediately before the
    /// caret. A host often reports only the text after the last sentence
    /// end or line break, so the read-back can be shorter than the
    /// answer: the shorter of the two strings must be a suffix of the
    /// longer one. A nil or empty read-back proves nothing and offers no
    /// Undo.
    static func answerAtCaret(readBack: String?, answer: String) -> Bool {
        guard let readBack, !readBack.isEmpty else { return false }
        if readBack.count >= answer.count {
            return readBack.hasSuffix(answer)
        }
        return answer.hasSuffix(readBack)
    }

    @discardableResult
    private func send(_ action: DictationCommand.Action, feature: DictationFeature? = nil, take: UUID? = nil) -> Int? {
        guard let channel else { return nil }
        let id = max(channel.command()?.id ?? 0, channel.state()?.command ?? 0) + 1
        guard (try? channel.send(DictationCommand(id: id, action: action, feature: feature, take: take))) != nil else { return nil }
        return id
    }

    private func follow() {
        if onScreen {
            refresh(checkLanguage: false)
        }
    }

    /// Publishes a status only when it changes: the view is not redrawn
    /// on every poll.
    private func show(_ new: Status) {
        if status != new {
            status = new
        }
    }

    /// Reads the app's state: types a new answer, then shows the state.
    func refresh(checkLanguage: Bool = true) {
        guard let channel else {
            show(.needsFullAccess)
            return
        }
        let now = Date()
        if usingInKeyboardBackend {
            return
        }
        if let err = inKeyboardError {
            show(.failed(err))
            return
        }
        if let backend = inKeyboardBackend, !backend.isAvailable {
            backend.teardown()
            inKeyboardDisabledUntilRefresh = false
        }
        let state = channel.state()
        let phase = state?.phase
        let phaseChanged = phase != lastPhase
        lastPhase = phase
        if checkLanguage || phaseChanged || now.timeIntervalSince(lastLanguageCheck) >= Self.languageRefreshInterval {
            lastLanguageCheck = now
            let preferredLanguage = channel.language()
            if language != preferredLanguage {
                language = preferredLanguage
            }
        }
        guard let state else {
            if saved != nil { saved = nil }
            show(inKeyboardBackend?.isAvailable == true ? .ready : .off)
            return
        }
        if state.resultID < lastTyped {
            lastTyped = state.resultID // the app's state started over
        }
        if state.resultID > lastTyped {
            if !state.result.isEmpty && !input.isReadyForInput {
                // Defer consumption until textDocumentProxy is attached (e.g. viewDidAppear).
            } else {
                lastTyped = state.resultID
                if !state.result.isEmpty {
                    let field = Field(input)
                    insert(state.result, at: field)
                    try? channel.acknowledge(state.resultID)
                }
                recordingDocumentID = nil
                recoveryText = nil
                note = state.message
            }
        }
        guard state.isAlive(at: now) else {
            if saved != nil { saved = nil }
            stage = nil
            liveTranscript = ""
            activeInputDevice = nil
            awaitingStop = nil
            recordingDocumentID = nil
            if inKeyboardBackend?.isAvailable == true {
                show(.ready)
                return
            }
            show(state.phase == .off && !state.message.isEmpty ? .failed(state.message) : .off)
            return
        }
        if stage == nil && awaitingStop == nil && state.phase == .recording {
            // Re-attach seamlessly if the host is actively recording (e.g. after a
            // temporary keyboard dismissal or extension process restart).
            stage = .listening
            choice = state.feature
            if startedAt == nil { startedAt = now }
            if recordingDocumentID == nil { recordingDocumentID = input.documentIdentifier }
            started = state.command
        }
        if stage != nil {
            let ended = state.command >= started && [.processing, .done, .failed].contains(state.phase)
            if !ended {
                // The app may not have started yet: the recording shows from the press.
                if state.phase == .recording {
                    if levels.count >= Self.levelCount {
                        levels.removeFirst(levels.count - Self.levelCount + 1)
                    }
                    levels.append(state.level)
                    let nextPartial = state.partial ?? ""
                    if liveTranscript != nextPartial {
                        liveTranscript = nextPartial
                    }
                    let nextDevice = state.inputDevice?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedDevice = (nextDevice?.isEmpty == false) ? nextDevice : nil
                    if activeInputDevice != resolvedDevice {
                        activeInputDevice = resolvedDevice
                    }
                    show(.recording(state.level))
                } else {
                    if !liveTranscript.isEmpty { liveTranscript = "" }
                    if activeInputDevice != nil { activeInputDevice = nil }
                    show(.recording(0))
                }
                return
            }
            stage = nil // the app ended it (an interruption, a failure): show what it says
            if !liveTranscript.isEmpty { liveTranscript = "" }
            if activeInputDevice != nil { activeInputDevice = nil }
        }
        if let id = awaitingStop {
            if state.command < id {
                return // the app has not handled the stop: still shown as written
            }
            awaitingStop = nil
        }
        let showTake = state.phase == .failed || (state.phase == .ready && cancelled.map {
            state.command >= $0.command && now.timeIntervalSince($0.at) < keptNotice
        } == true)
        let take = showTake ? state.take : nil
        if saved != take { saved = take }
        switch state.phase {
        case .off: show(inKeyboardBackend?.isAvailable == true ? .ready : .off)
        case .ready, .done: show(.ready)
        case .recording: show(.recording(state.level))
        case .processing: show(.processing(translating: state.feature == .translate))
        case .failed: show(.failed(state.message))
        }
    }
}
