import Combine
import Foundation

/// Why a session ended without a result.
public enum SessionProblem: Codable, Equatable, Sendable {
    case microphoneDenied
    case microphoneBusy
    case speechNotAuthorized
    case noSpeech
    /// The device cannot recognise this language offline (its locale).
    case notOffline(String)
    case speech(String)
    case languageModel(String)
    /// The language model's settings to check (the core's message).
    case config(String)
    /// What the language model's setup lacks (CoreError.field).
    case missing(String)
    /// The speech service's settings to check.
    case speechConfig(String)
    case notTranslated
    case truncated
    case emptyAnswer
    case noSource
    case other(String)
}

/// A session's state, as the voice screen shows it.
public enum SessionState: Equatable, Sendable {
    case idle
    case starting
    case recording
    case recognizing
    case composing
    case done
    case failed(SessionProblem)
}

/// What a session needs from the app: the core, the microphone, the
/// speech engine the settings choose, the keys and the history.
public struct SessionEnvironment: Sendable {
    public var core: CoreService
    public var recorder: AudioRecorder
    public var keys: KeyStore
    public var history: HistoryStore
    public var speech: @Sendable (AppSettings, KeyStore) -> SpeechEngine
    public var microphoneAllowed: @Sendable () async -> Bool
    /// The shortest recording that is speech.
    public var minimumSeconds: Double = 0.3
    /// Where takes are kept until their text is delivered; nil keeps nothing.
    public var takes: TakeStore?
    /// When true, successful recordings are archived in `takes` and linked to their
    /// `HistoryEntry.audioID` so users can replay or re-transcribe them with another model.
    public var archiveDeliveredAudio: Bool = false
    /// How often a recording is appended to its take: at most this much is lost when the app is killed.
    public var flushInterval: Duration = .seconds(2)
    /// Streams audio to the ASR engine while speaking when the engine supports live streaming.
    public var enableLiveStreaming: Bool = true
    /// How often live PCM chunks are forwarded to the active streaming ASR session.
    public var streamInterval: Duration = .milliseconds(200)
    /// Silence pause before launching a speculative background cleanup on the current partial transcript.
    public var headStartPauseDuration: Duration = .milliseconds(350)
    /// Privacy-tiered diagnostics logger (no-op when disabled).
    public var diagnostics: DiagnosticsLog = .shared

    public init(core: CoreService, recorder: AudioRecorder, keys: KeyStore, history: HistoryStore,
                speech: @escaping @Sendable (AppSettings, KeyStore) -> SpeechEngine,
                microphoneAllowed: @escaping @Sendable () async -> Bool) {
        self.core = core
        self.recorder = recorder
        self.keys = keys
        self.history = history
        self.speech = speech
        self.microphoneAllowed = microphoneAllowed
    }

    /// The engine the settings choose: Apple's on the device, or the
    /// remote service with its key.
    public static func speechEngine(core: CoreService, scratch: URL) -> @Sendable (AppSettings, KeyStore) -> SpeechEngine {
        { settings, keys in
            switch settings.speech.engine {
            case .onDevice:
                return AppleSpeechEngine(requireOffline: settings.speech.requireOffline, scratch: scratch)
            case .remote:
                return RemoteSpeechEngine(core: core, preset: settings.speech.preset, endpoint: settings.speech.endpoint,
                                          model: settings.speech.model, key: keys.key(KeyAccount.speech(settings.speech.preset)),
                                          appID: settings.speech.appID, scratch: scratch)
            }
        }
    }
}

/// One voice session at a time, the iOS counterpart of internal/session:
/// record → recognise → the feature's language-model step (the Go core)
/// → the result, kept in the history. A Rewrite answer can be followed
/// up: the next instruction carries the turns before it.
@MainActor
public final class VoiceSession: ObservableObject {
    @Published public private(set) var state = SessionState.idle
    /// The take kept for the last failure or cancel, if it was written.
    @Published public private(set) var kept: UUID?
    @Published public private(set) var level: Float = 0
    @Published public private(set) var levels: [Float] = []
    @Published public private(set) var startedAt: Date?
    @Published public private(set) var activeInputDevice: String?
    @Published public private(set) var liveTranscript = ""
    @Published public private(set) var speech = ""
    @Published public private(set) var result = ""
    @Published public private(set) var title = ""
    @Published public private(set) var warning = ""
    @Published public private(set) var warningField = ""
    @Published public private(set) var turns: [CoreTurn] = []
    @Published public var feature: Feature
    /// The text Translate or Rewrite works on when it is typed or pasted.
    @Published public var source = ""

    /// The settings a session starts with (read when it starts its steps).
    public var settings: () -> AppSettings
    /// Optional peer check when two sessions share one microphone.
    public var microphoneBusy: (@MainActor () -> Bool)?
    /// Called on the main actor after a new entry is written to the history store.
    public var onHistoryChange: (() -> Void)?

    /// Replaces the displayed result after inline user editing (e.g. fixing a term spelling).
    public func updateResult(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != result else { return }
        result = trimmed
    }
    private let env: SessionEnvironment
    private var work: Task<Void, Never>?
    private var take: UUID?
    private var newTake = false
    private var written = 0
    private var takeWritten = false
    private var flushing: Task<Void, Never>?
    private var warmupTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?
    private var liveStream: (any StreamingSpeechSession)?
    private var liveStreamFailed = false
    private var streamSent = 0
    private var speculative: SpeculativeCleaner?
    private var latestNoiseFloorDB: Double?
    private var latestSpeechLevelDB: Double?
    private var headStartTask: Task<Void, Never>?
    private var latestPartial = ""
    private var loggedFirstPartial = false
    private var started = Date()
    /// Set from a tap on record until the recording runs: the microphone's
    /// prompt and opening the audio take a while.
    private var starting: UUID?
    /// stop() came while starting: the recording stops as soon as it runs.
    private var stopRequested = false
    /// The start attempt that currently owns (or is opening) the shared recorder.
    private var recorderOwner: UUID?

    public init(environment: SessionEnvironment, feature: Feature = .transcribe, settings: @escaping () -> AppSettings) {
        env = environment
        self.feature = feature
        self.settings = settings
    }

    public var isBusy: Bool {
        switch state {
        case .starting, .recording, .recognizing, .composing: return true
        default: return false
        }
    }

    public var isUsingMicrophone: Bool {
        state == .starting || state == .recording || recorderOwner != nil
    }

    /// Starts recording, after the microphone permission.
    public func start() async {
        guard !isBusy, starting == nil else { return }
        kept = nil
        if microphoneBusy?() == true {
            state = .failed(.microphoneBusy)
            return
        }
        let attempt = UUID()
        starting = attempt
        defer {
            if starting == attempt {
                starting = nil
            }
        }
        reset(keepTurns: feature == .rewrite)
        state = .starting
        guard await env.microphoneAllowed() else {
            if starting == attempt {
                state = .failed(.microphoneDenied)
            }
            return
        }
        guard starting == attempt else { return }
        recorderOwner = attempt
        do {
            try await env.recorder.start(onLevel: { [weak self] value in
                Task { @MainActor in
                    guard let self, self.state == .starting || self.state == .recording else { return }
                    self.level = value
                    if self.levels.count >= 24 {
                        self.levels.removeFirst(self.levels.count - 23)
                    }
                    self.levels.append(value)
                }
            }, onInterrupted: { [weak self] in
                Task { @MainActor in
                    guard let self, self.state == .starting || self.state == .recording else { return }
                    self.stop()
                }
            })
            guard starting == attempt else {
                // Release the recorder unless a newer attempt is already actively recording.
                if recorderOwner == attempt {
                    recorderOwner = nil
                }
                if state != .recording {
                    env.recorder.cancel()
                }
                return
            }
            let now = Date()
            started = now
            startedAt = now
            levels = []
            if let takes = env.takes {
                take = try? takes.begin(feature: feature, source: takeSource, turns: turns).id
                newTake = take != nil
                written = 0
                takeWritten = take != nil
            }
            activeInputDevice = env.recorder.activeInputDeviceName
            state = .recording
            env.diagnostics.record(.session, "session.start", fields: [
                "feature": feature.rawValue,
                "speechEngine": settings().speech.engine.rawValue,
            ])
            if takeWritten {
                let interval = env.flushInterval
                flushing = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard let self, !Task.isCancelled, self.state == .recording, self.takeWritten else { return }
                        self.append(self.env.recorder.samples(from: self.written)[...])
                    }
                }
            }
            startWarmupAndLiveStream(settings: settings())
            if stopRequested {
                stopRequested = false
                stop()
            }
        } catch {
            if recorderOwner == attempt {
                recorderOwner = nil
            }
            guard starting == attempt else { return }
            switch error as? RecorderError {
            case .microphoneDenied:
                state = .failed(.microphoneDenied)
            case .busy:
                state = .failed(.microphoneBusy)
            default:
                state = .failed(.other(error.localizedDescription))
            }
        }
    }

    /// Stops recording and runs the rest of the session; while the
    /// recording is still starting, as soon as it runs.
    public func stop() {
        if state == .starting {
            stopRequested = true
            return
        }
        guard state == .recording else { return }
        recorderOwner = nil
        let recording = env.recorder.stop()
        flushing?.cancel()
        streamTask?.cancel()
        streamTask = nil
        headStartTask?.cancel()
        headStartTask = nil
        let activeLiveStream = liveStream
        let sentCount = streamSent
        let streamBroken = liveStreamFailed
        let activeSpeculative = speculative
        let stopPartial = latestPartial
        liveStream = nil
        liveStreamFailed = false
        streamSent = 0
        speculative = nil
        latestPartial = ""
        loggedFirstPartial = false
        liveTranscript = ""
        if take != nil, written < recording.samples.count { append(recording.samples[written...]) }
        level = 0
        levels = []
        activeInputDevice = nil
        startedAt = nil
        guard recording.duration >= env.minimumSeconds else {
            activeSpeculative?.cancelAll()
            if let activeLiveStream {
                Task { await activeLiveStream.cancel() }
            }
            if let take { discard(take) }
            take = nil
            state = .failed(.noSpeech)
            return
        }
        if let take, takeWritten {
            try? env.takes?.mark(take, .recording, feature: feature, source: takeSource, turns: turns)
        }
        let snapshot = settings()
        let recordMs = Int(recording.duration * 1000)
        env.diagnostics.record(.session, "session.stop", durationMs: recordMs, fields: [
            "feature": feature.rawValue,
            "samples": "\(recording.samples.count)",
            "streaming": activeLiveStream != nil && !streamBroken ? "true" : "false",
            "partial": stopPartial,
        ])
        let captureFields = DiagnosticsLog.analyzeRawAudio(recording.samples)
        latestNoiseFloorDB = captureFields["p10FloorDB"].flatMap(Double.init)
        latestSpeechLevelDB = captureFields["p90SpeechDB"].flatMap(Double.init)
        if env.diagnostics.currentConfig().enabled {
            var fields = captureFields
            fields["engine"] = snapshot.speech.engine.rawValue
            env.diagnostics.record(.audio, "audio.capture", durationMs: recordMs, fields: fields)
            env.diagnostics.saveRawAudioSnapshot(samples: recording.samples)
        }
        // Stop-time HeadStart: overlap ASR finalization with speculative LLM cleanup when we already have a partial.
        if let activeSpeculative,
           feature == .transcribe,
           snapshot.transcribe.cleanup,
           !stopPartial.isEmpty {
            env.diagnostics.record(.headstart, "headstart.stop_trigger", fields: ["partial": stopPartial])
            let req = Self.request(
                feature: .transcribe,
                speech: stopPartial,
                source: "",
                turns: [],
                settings: snapshot,
                keys: env.keys
            )
            activeSpeculative.speculate(text: stopPartial, request: req)
        }
        recognize(
            recording,
            liveStream: streamBroken ? nil : activeLiveStream,
            streamSent: sentCount,
            speculative: activeSpeculative,
            settingsSnapshot: snapshot
        )
    }

    private func recognize(
        _ recording: Recording,
        liveStream: (any StreamingSpeechSession)? = nil,
        streamSent: Int = 0,
        speculative: SpeculativeCleaner? = nil,
        settingsSnapshot: AppSettings? = nil
    ) {
        let snapshot = settingsSnapshot ?? settings()
        state = .recognizing
        // Release the recording buffer as soon as speech recognition finishes
        // instead of holding multi-MB audio across the language-model call.
        final class Box: @unchecked Sendable {
            var recording: Recording?
            init(_ recording: Recording) { self.recording = recording }
        }
        let box = Box(recording)
        work = Task { [weak self] in
            guard let self else {
                speculative?.cancelAll()
                return
            }
            let text: String?
            let stopClock = ContinuousClock.now
            let asrStart = ContinuousClock.now
            var usedPath = "batch"
            do {
                guard let audio = box.recording else {
                    speculative?.cancelAll()
                    return
                }
                box.recording = nil
                if let liveStream {
                    let (streamed, streamErr) = await self.finishLiveStream(liveStream, audio: audio, sent: streamSent)
                    if let streamed {
                        text = streamed
                        usedPath = "stream"
                    } else if !Task.isCancelled {
                        self.env.diagnostics.record(.asr, "asr.stream.fallback", fields: [
                            "reason": streamErr ?? "empty_transcript",
                        ])
                        // Seamless fallback to full saved recording so no audio is ever lost.
                        text = await self.transcribe(recording: audio, settings: snapshot)
                        usedPath = "batch_fallback"
                    } else {
                        text = nil
                    }
                } else {
                    text = await self.transcribe(recording: audio, settings: snapshot)
                }
            }
            guard let text, !Task.isCancelled else {
                speculative?.cancelAll()
                return
            }
            let asrMs = Int(asrStart.duration(to: ContinuousClock.now).components.seconds * 1000
                            + asrStart.duration(to: ContinuousClock.now).components.attoseconds / 1_000_000_000_000_000)
            self.env.diagnostics.record(.asr, "asr.done", durationMs: asrMs, fields: [
                "engine": snapshot.speech.engine.rawValue,
                "path": usedPath,
                "speech": text,
            ])
            self.speech = text
            self.state = .composing
            await self.compose(speech: text, settings: snapshot, speculative: speculative, path: usedPath, asrMs: asrMs, stopClock: stopClock)
        }
    }

    /// Translates the typed text, without speech.
    public func translateTyped() {
        guard !isBusy else { return }
        kept = nil
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        reset(keepTurns: false)
        guard !text.isEmpty else {
            state = .failed(.noSource)
            return
        }
        let snapshot = settings()
        started = Date()
        state = .composing
        work = Task { [weak self] in
            await self?.compose(speech: "", settings: snapshot)
        }
    }

    /// Ends the session and keeps any undelivered recording.
    public func cancel() {
        starting = nil
        stopRequested = false
        flushing?.cancel()
        warmupTask?.cancel()
        warmupTask = nil
        streamTask?.cancel()
        streamTask = nil
        headStartTask?.cancel()
        headStartTask = nil
        speculative?.cancelAll()
        speculative = nil
        latestPartial = ""
        loggedFirstPartial = false
        liveTranscript = ""
        if let active = liveStream {
            liveStream = nil
            Task { await active.cancel() }
        }
        liveStreamFailed = false
        streamSent = 0
        if state == .recording {
            recorderOwner = nil
            if take != nil {
                let recording = env.recorder.stop()
                if written < recording.samples.count { append(recording.samples[written...]) }
            } else {
                env.recorder.cancel()
            }
        }
        work?.cancel()
        work = nil
        level = 0
        levels = []
        activeInputDevice = nil
        startedAt = nil
        env.diagnostics.record(.session, "session.cancel", fields: ["feature": feature.rawValue])
        keepTake(.cancelled)
        state = .idle
    }

    /// Runs a kept take without opening the microphone.
    public func retry(_ id: UUID) async {
        guard !isBusy, let takes = env.takes, takes.claim(id) else { return }
        defer { takes.release(id) }
        let attempt = UUID()
        starting = attempt
        defer {
            if starting == attempt {
                starting = nil
            }
        }
        newTake = false
        kept = nil
        state = .recognizing
        do {
            // A long take is tens of megabytes of audio: read it off the main
            // actor so a retry does not freeze the interface while it loads,
            // and drop the local reference before awaiting work so it is freed
            // once speech recognition completes.
            let loaded: (take: Take, recording: Recording)? = await Task.detached(priority: .userInitiated) {
                guard let saved = takes.takes().first(where: { $0.id == id }),
                      let recording = try? takes.recording(id) else { return nil }
                return (take: saved, recording: recording)
            }.value
            // Cancelled while loading PCM from disk.
            guard starting == attempt, state == .recognizing else { return }
            guard let saved = loaded else {
                state = .failed(.noSpeech)
                return
            }
            reset(keepTurns: false)
            take = id
            takeWritten = true
            written = saved.recording.samples.count
            feature = saved.take.feature
            source = saved.take.source
            turns = saved.take.turns
            started = Date().addingTimeInterval(-saved.recording.duration)
            recognize(saved.recording)
        }
        await work?.value
    }

    /// Deletes a kept take.
    @discardableResult
    public func discard(_ id: UUID) -> Bool {
        guard env.takes?.delete(id) == true else { return false }
        forget(id)
        return true
    }

    /// Stops offering a take handled elsewhere (History), without deleting it.
    public func forget(_ id: UUID) {
        if kept == id { kept = nil }
    }

    private var takeSource: String {
        feature == .transcribe ? "" : source.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func append(_ samples: ArraySlice<Float>) {
        guard let take, let takes = env.takes, takeWritten, !samples.isEmpty else { return }
        do {
            try takes.append(samples, to: take)
            written += samples.count
        } catch {
            takeWritten = false
        }
    }

    private func keepTake(_ status: Take.Status, problem: SessionProblem? = nil) {
        kept = nil
        guard let id = take, let takes = env.takes else { return }
        take = nil
        guard takeWritten, Double(written) / Double(Recording.sampleRate) >= env.minimumSeconds else {
            if newTake { takes.delete(id) }
            return
        }
        if (try? takes.mark(id, status, feature: feature, source: takeSource, turns: turns, problem: problem)) != nil {
            kept = id
        }
    }

    /// Forgets a Rewrite conversation.
    public func clearConversation() {
        turns = []
        if !isBusy {
            reset(keepTurns: false)
        }
    }

    /// Why the result was kept as recognised (the language model's step
    /// was skipped), nil when it was not.
    public var warningProblem: SessionProblem? {
        if !warningField.isEmpty {
            return .missing(warningField)
        }
        return warning.isEmpty ? nil : .other(warning)
    }

    private func reset(keepTurns: Bool) {
        stopRequested = false
        headStartTask?.cancel()
        headStartTask = nil
        speculative?.cancelAll()
        speculative = nil
        latestPartial = ""
        loggedFirstPartial = false
        liveTranscript = ""
        speech = ""
        result = ""
        title = ""
        warning = ""
        warningField = ""
        if !keepTurns {
            turns = []
        }
        state = .idle
    }

    private func speechLanguage(for settings: AppSettings) -> String? {
        if settings.speech.engine == .onDevice {
            return settings.general.mainLanguage.isEmpty ? nil : settings.general.mainLanguage
        }
        return feature == .rewrite || settings.general.otherLanguages.isEmpty ? settings.mainLanguage() : nil
    }

    /// Builds a concise language/script anchor prompt for multilingual remote ASR
    /// (when `language` is left nil so mixed speech isn't force-translated). Prevents
    /// remote models from hallucinating unrelated scripts (e.g. Russian/Georgian) on
    /// short mixed-language utterances.
    nonisolated static func speechPrompt(for settings: AppSettings, resolvedLanguage: String?) -> String? {
        guard settings.speech.engine != .onDevice, resolvedLanguage == nil else { return nil }
        var langs: [String] = []
        let main = settings.mainLanguage()
        if !main.isEmpty { langs.append(main) }
        for other in settings.general.otherLanguages where !other.isEmpty && !langs.contains(other) {
            langs.append(other)
        }
        guard !langs.isEmpty else { return nil }
        let labels = langs.map { Self.languageScriptLabel($0) }
        return "Spoken languages: \(labels.joined(separator: ", "))."
    }

    private nonisolated static func languageScriptLabel(_ code: String) -> String {
        let lower = code.lowercased()
        if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") { return "繁體中文" }
        if lower.hasPrefix("zh") { return "简体中文" }
        if lower.hasPrefix("en") { return "English" }
        if lower.hasPrefix("ja") { return "日本語" }
        if lower.hasPrefix("ko") { return "한국어" }
        return code
    }

    private func startWarmupAndLiveStream(settings snapshot: AppSettings) {
        warmupTask?.cancel()
        let provider = snapshot.languageModel.provider(keys: env.keys)
        let core = env.core
        warmupTask = Task {
            _ = try? await core.warmup(WarmupRequest(provider: provider))
        }

        streamTask?.cancel()
        headStartTask?.cancel()
        headStartTask = nil
        speculative?.cancelAll()
        speculative = nil
        latestPartial = ""
        loggedFirstPartial = false
        liveTranscript = ""
        liveStream = nil
        liveStreamFailed = false
        streamSent = 0
        guard env.enableLiveStreaming && snapshot.developer.liveStreamingEnabled,
              let streamingEngine = env.speech(snapshot, env.keys) as? StreamingSpeechEngine else {
            return
        }
        if feature == .transcribe && snapshot.transcribe.cleanup && snapshot.developer.speculativeHeadStartEnabled {
            speculative = SpeculativeCleaner(core: env.core)
        }
        let lang = speechLanguage(for: snapshot)
        let prompt = Self.speechPrompt(for: snapshot, resolvedLanguage: lang)
        let terms = snapshot.activeTerms
        let interval = env.streamInterval
        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let session = try await streamingEngine.startStreaming(language: lang, terms: terms, prompt: prompt) else {
                    return
                }
                guard !Task.isCancelled, self.state == .recording else {
                    await session.cancel()
                    return
                }
                session.setPartialHandler { [weak self] partial in
                    Task { @MainActor in
                        self?.handleLivePartial(partial)
                    }
                }
                self.liveStream = session
                self.env.diagnostics.record(.asr, "asr.stream.start", fields: ["engine": snapshot.speech.engine.rawValue])
                while !Task.isCancelled, self.state == .recording {
                    let next = self.env.recorder.samples(from: self.streamSent)
                    if !next.isEmpty {
                        self.streamSent += next.count
                        do {
                            try await session.append(next[...])
                        } catch {
                            self.liveStreamFailed = true
                            await session.cancel()
                            self.liveStream = nil
                            return
                        }
                    }
                    try? await Task.sleep(for: interval)
                }
            } catch {
                self.liveStreamFailed = true
            }
        }
    }

    private func finishLiveStream(
        _ stream: any StreamingSpeechSession,
        audio: Recording,
        sent: Int
    ) async -> (text: String?, error: String?) {
        do {
            if sent < audio.samples.count {
                try await stream.append(audio.samples[sent...])
            }
            let text = try await stream.finish().trimmingCharacters(in: .whitespacesAndNewlines)
            if let rep = stream.latestAudioReport {
                let dspMs = rep.processMs.map { Int($0.rounded()) }
                env.diagnostics.record(.audio, "audio.dsp", durationMs: dspMs, fields: rep.diagnosticFields(path: "stream"))
            }
            return (text.isEmpty ? nil : text, text.isEmpty ? "empty_transcript" : nil)
        } catch {
            await stream.cancel()
            return (nil, "\(error)")
        }
    }

    private func transcribe(recording: Recording, settings: AppSettings) async -> String? {
        // On-device Apple speech does not auto-detect, so keep the explicit main
        // language (or nil when "Same as this iPhone" to preserve the device locale).
        // Remote Whisper auto-detects when the user speaks other languages.
        let language = speechLanguage(for: settings)
        let prompt = Self.speechPrompt(for: settings, resolvedLanguage: language)
        let engine = env.speech(settings, env.keys)
        let prepared = await cleanForSpeech(recording)
        do {
            return try await engine.transcribe(SpeechInput(recording: prepared, language: language, terms: settings.activeTerms, prompt: prompt))
        } catch {
            finish(problem: Self.problem(speech: error))
            return nil
        }
    }

    /// Applies the shared Go adaptive audio front-end (95 Hz high-pass + SNR-gated
    /// GTCRN denoiser + quiet/whisper soft gain + limiter) before ASR without altering
    /// the raw archived take on disk.
    private func cleanForSpeech(_ recording: Recording) async -> Recording {
        guard !recording.samples.isEmpty else { return recording }
        let pcm = WAV.encodePCM16(recording.samples[...])
        let start = ContinuousClock.now
        do {
            let res = try await env.core.cleanAudio(AudioCleanRequest(
                pcmBase64: pcm.base64EncodedString(),
                sampleRate: Recording.sampleRate
            ))
            let elapsedMs = Int(start.duration(to: ContinuousClock.now).components.seconds * 1000
                                + start.duration(to: ContinuousClock.now).components.attoseconds / 1_000_000_000_000_000)
            env.diagnostics.record(.audio, "audio.dsp", durationMs: elapsedMs, fields: res.report.diagnosticFields(path: "batch"))
            guard let outData = Data(base64Encoded: res.pcmBase64), !outData.isEmpty else {
                return recording
            }
            let samples = WAV.decodePCM16(outData)
            if !samples.isEmpty {
                env.diagnostics.saveCleanedAudioSnapshot(samples: samples)
                return Recording(samples: samples)
            }
            return recording
        } catch {
            env.diagnostics.record(.audio, "audio.dsp.error", fields: ["err": error.localizedDescription])
            return recording
        }
    }

    private func handleLivePartial(_ partial: String) {
        guard state == .recording else { return }
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != latestPartial else { return }
        latestPartial = trimmed
        liveTranscript = trimmed
        if !loggedFirstPartial {
            loggedFirstPartial = true
            env.diagnostics.record(.asr, "asr.stream.first_partial", durationMs: Int(Date().timeIntervalSince(started) * 1000), fields: ["partial": trimmed])
        }

        headStartTask?.cancel()
        guard let speculative,
              feature == .transcribe,
              trimmed.count >= 6 else {
            return
        }
        let snapshot = settings()
        guard snapshot.transcribe.cleanup && snapshot.developer.speculativeHeadStartEnabled else { return }
        let pauseDelay = env.headStartPauseDuration
        let req = Self.request(
            feature: .transcribe,
            speech: trimmed,
            source: "",
            turns: [],
            settings: snapshot,
            keys: env.keys
        )
        headStartTask = Task { [weak self] in
            try? await Task.sleep(for: pauseDelay)
            guard !Task.isCancelled, let self, self.state == .recording else { return }
            self.env.diagnostics.record(.headstart, "headstart.pause_trigger", fields: ["partial": trimmed])
            speculative.speculate(text: trimmed, request: req)
        }
    }

    private func compose(
        speech text: String,
        settings: AppSettings,
        speculative: SpeculativeCleaner? = nil,
        path: String = "batch",
        asrMs: Int? = nil,
        stopClock: ContinuousClock.Instant? = nil
    ) async {
        let request = Self.request(feature: feature, speech: text, source: source, turns: turns, settings: settings, keys: env.keys)
        let llmStart = ContinuousClock.now
        do {
            let answer: ProcessResult
            var usedHeadStart = false
            if let speculative, feature == .transcribe, settings.transcribe.cleanup,
               let precomputed = await speculative.resolve(finalText: text) {
                answer = precomputed
                usedHeadStart = true
                env.diagnostics.record(.headstart, "headstart.hit", fields: ["speech": text])
            } else {
                if speculative != nil {
                    env.diagnostics.record(.headstart, "headstart.miss", fields: ["speech": text])
                }
                speculative?.cancelAll()
                answer = try await env.core.process(request)
            }
            guard !Task.isCancelled else { return }
            let llmMs = Int(llmStart.duration(to: ContinuousClock.now).components.seconds * 1000
                            + llmStart.duration(to: ContinuousClock.now).components.attoseconds / 1_000_000_000_000_000)
            env.diagnostics.record(.llm, "llm.done", durationMs: llmMs, fields: [
                "preset": settings.languageModel.preset,
                "headStart": usedHeadStart ? "hit" : "miss",
                "degraded": answer.degraded == true ? "true" : "false",
                "speech": text,
                "result": answer.text,
                "prompt": request.feature.prompt ?? "",
            ])
            if let stopClock {
                let stopToDoneMs = Int(stopClock.duration(to: ContinuousClock.now).components.seconds * 1000
                                       + stopClock.duration(to: ContinuousClock.now).components.attoseconds / 1_000_000_000_000_000)
                var summary: [String: String] = [
                    "path": path,
                    "llmMs": "\(llmMs)",
                    "stopToDoneMs": "\(stopToDoneMs)",
                    "headStart": usedHeadStart ? "hit" : "miss",
                    "inChars": "\(text.count)",
                    "outChars": "\(answer.text.count)",
                ]
                if let asrMs {
                    summary["asrMs"] = "\(asrMs)"
                }
                env.diagnostics.record(.session, "session.summary", durationMs: stopToDoneMs, fields: summary)
            }
            result = answer.text
            title = answer.title ?? ""
            warning = answer.degraded == true ? (answer.warning ?? "") : ""
            warningField = answer.degraded == true ? (answer.warningField ?? "") : ""
            var archivedAudioID: UUID?
            if env.archiveDeliveredAudio, let take, takeWritten,
               (try? env.takes?.mark(take, .archived, feature: feature, source: takeSource, turns: turns)) != nil {
                archivedAudioID = take
            }
            let savedToHistory = keep(speech: text, request: request, audioID: archivedAudioID)
            if let take {
                if savedToHistory && archivedAudioID == take {
                    forget(take)
                } else {
                    discard(take)
                }
                self.take = nil
            }
            if feature == .rewrite {
                turns.append(CoreTurn(instruction: text, source: request.text.isEmpty ? nil : request.text, title: answer.title, answer: answer.text))
                source = ""
            }
            state = .done
        } catch {
            finish(problem: Self.problem(core: error))
        }
    }

    /// Ends in problem, unless the session was cancelled meanwhile.
    private func finish(problem: SessionProblem) {
        guard !Task.isCancelled else { return }
        env.diagnostics.record(.session, "session.failed", fields: ["problem": String(describing: problem)])
        keepTake(.failed, problem: problem)
        state = .failed(problem)
    }

    /// Records a delivered answer in the history. Returns true when saved to disk.
    @discardableResult
    private func keep(speech text: String, request: ProcessRequest, audioID: UUID? = nil) -> Bool {
        let entry = HistoryEntry(feature: feature, speech: text, source: feature == .transcribe ? "" : (request.typed == true || feature == .rewrite ? request.text : ""),
                                 result: result, title: title, warning: warning, seconds: Date().timeIntervalSince(started), audioID: audioID,
                                 noiseFloorDB: latestNoiseFloorDB, speechLevelDB: latestSpeechLevelDB)
        do {
            try env.history.add(entry)
            onHistoryChange?()
            return true
        } catch {
            // The answer is on screen, so it counts as delivered: a retry
            // would type it twice. Only the history entry is lost.
            return false
        }
    }

    /// The core's request for a feature's step.
    public nonisolated static func request(feature: Feature, speech: String, source: String, turns: [CoreTurn],
                                    settings: AppSettings, keys: KeyStore) -> ProcessRequest {
        let provider = settings.languageModel.provider(keys: keys)
        var request = ProcessRequest(task: feature.rawValue, text: speech, mainLanguage: settings.mainLanguage(),
                                     otherLanguages: settings.general.otherLanguages, feature: CoreFeature(cleanup: true),
                                     notes: settings.activeNotes, terms: settings.activeTerms, provider: provider)
        let typed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        switch feature {
        case .transcribe:
            let f = settings.transcribe
            let override = settings.developer.transcribeSystemPromptOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            request.feature = CoreFeature(cleanup: f.cleanup, structure: f.structure, prompt: f.prompt, systemOverride: override.isEmpty ? nil : override)
            request.snippets = settings.snippets
        case .translate:
            let f = settings.translate
            let override = settings.developer.translateSystemPromptOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            request.feature = CoreFeature(cleanup: f.cleanup, prompt: f.prompt, systemOverride: override.isEmpty ? nil : override)
            request.targetLanguage = f.targetLanguage
            if speech.isEmpty {
                (request.text, request.typed) = (typed, true)
            }
        case .rewrite:
            let f = settings.rewrite
            request.feature = CoreFeature(cleanup: f.cleanup, prompt: f.prompt)
            (request.instruction, request.text) = (speech, typed)
            request.previous = turns.isEmpty ? nil : turns
        }
        return request
    }

    nonisolated static func problem(speech error: Error) -> SessionProblem {
        switch error {
        case SpeechError.notAuthorized: return .speechNotAuthorized
        case SpeechError.noSpeech: return .noSpeech
        case SpeechError.notOffline(let locale): return .notOffline(locale)
        case SpeechError.unavailable(let locale): return .speech(locale)
        case let e as CoreError where e.code == CoreError.config: return .speechConfig(e.message)
        case let e as CoreError: return .speech(e.message)
        default: return .speech(error.localizedDescription)
        }
    }

    nonisolated static func problem(core error: Error) -> SessionProblem {
        guard let e = error as? CoreError else {
            return .other(error.localizedDescription)
        }
        switch e.code {
        case CoreError.config: return e.field.map(SessionProblem.missing) ?? .config(e.message)
        case CoreError.untranslated: return .notTranslated
        case CoreError.truncated: return .truncated
        case CoreError.empty: return .emptyAnswer
        case CoreError.noText: return .noSpeech
        case CoreError.languageModel: return .languageModel(e.message)
        default: return .other(e.message)
        }
    }
}
