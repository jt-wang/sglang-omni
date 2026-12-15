import Foundation

// The keyboard and the app talk through the App Group's container: the
// keyboard writes a command, the app writes its state, and each posts a
// Darwin notification so that the other reads the file at once. A keyboard
// extension cannot record, so the app holds the microphone in the
// background and runs the session; the keyboard only asks and types.

/// What the keyboard does with speech (VoxtKit's Feature of the same names).
public enum DictationFeature: String, Codable, Sendable {
    case transcribe
    case translate
}

/// What the keyboard asks the app.
public struct DictationCommand: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        /// Start recording (the button pressed).
        case start
        /// Stop recording and run the rest of the session for feature (the
        /// tap that finishes; the feature was chosen when the finger slid).
        case stop
        /// Cancel the recording or the answer in progress.
        case cancel
        /// Runs the kept take again (take).
        case retry
        /// Deletes the kept take (take).
        case discard
    }

    /// Increases with every command, so that the app handles each once.
    public var id: Int
    public var action: Action
    /// For stop or cancel.
    public var feature: DictationFeature?
    /// For retry and discard.
    public var take: UUID?

    public init(id: Int, action: Action, feature: DictationFeature? = nil, take: UUID? = nil) {
        self.id = id
        self.action = action
        self.feature = feature
        self.take = take
    }
}

/// What the app tells the keyboard.
public struct DictationState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// No session: the keyboard opens the app to start one.
        case off
        /// The app holds the microphone and waits for a command.
        case ready
        case recording
        /// Recognising the speech, then the language model's step.
        case processing
        /// result holds the answer to type.
        case done
        /// message says why.
        case failed
    }

    public var phase: Phase
    /// The feature the answer in progress, or the last one, is for.
    public var feature: DictationFeature
    /// The input's level while recording (0...1).
    public var level: Float
    /// The answer, for done.
    public var result: String
    /// Increases with every answer, so that the keyboard types each once.
    public var resultID: Int
    /// Why it failed, or a warning beside a result, in the app's language.
    public var message: String
    /// The last command the app handled.
    public var command: Int
    /// The app's heartbeat: past this the session is gone (the app was
    /// closed or the system stopped it).
    public var aliveUntil: Date
    /// The take the app kept on disk for the last failure or cancel; nil when it was not written.
    public var take: UUID?
    /// Live streaming partial transcript while recording (optional, backwards-compatible).
    public var partial: String?
    /// Active microphone display label while recording (e.g. "AirPods Pro", "iPhone Microphone").
    public var inputDevice: String?

    public init(phase: Phase, feature: DictationFeature = .transcribe, level: Float = 0, result: String = "", resultID: Int = 0,
                message: String = "", command: Int = 0, aliveUntil: Date = .distantPast, take: UUID? = nil, partial: String? = nil,
                inputDevice: String? = nil) {
        self.phase = phase
        self.feature = feature
        self.level = level
        self.result = result
        self.resultID = resultID
        self.message = message
        self.command = command
        self.aliveUntil = aliveUntil
        self.take = take
        self.partial = partial
        self.inputDevice = inputDevice
    }

    /// Whether the app is there to answer a command at now.
    public func isAlive(at now: Date) -> Bool {
        phase != .off && aliveUntil > now
    }
}

/// Formats active microphone route labels into a compact icon + short name for the
/// recording status indicator across both Keyboard and Voice screens.
public enum AudioInputDisplay {
    public static func symbolName(for rawLabel: String) -> String {
        let lower = rawLabel.lowercased()
        if lower.contains("airpods max") {
            return "airpodsmax"
        }
        if lower.contains("airpods pro") {
            return "airpodspro"
        }
        if lower.contains("airpods") {
            return "airpods"
        }
        if lower.contains("headphone") || lower.contains("headset") || lower.contains("earpod") || lower.contains("buds") || lower.contains("bluetooth") || lower.contains("beats") || lower.contains("耳机") {
            return "headphones"
        }
        if lower.contains("iphone") {
            return "iphone"
        }
        if lower.contains("ipad") {
            return "ipad"
        }
        return "mic.fill"
    }

    public static func shortLabel(for rawLabel: String) -> String {
        let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if lower == "iphone microphone" || lower == "iphone 麦克风" || lower == "built-in microphone" {
            return "iPhone"
        }
        if lower == "ipad microphone" || lower == "ipad 麦克风" {
            return "iPad"
        }
        // Strip possessive prefixes like "Alex's AirPods Pro" or "小王的 AirPods" for a crisp badge.
        if let range = trimmed.range(of: "AirPods", options: .caseInsensitive) {
            let suffix = String(trimmed[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty {
                return String(suffix.prefix(16))
            }
        }
        return trimmed.count > 16 ? String(trimmed.prefix(15)) + "…" : trimmed
    }
}

/// Non-secret runtime snapshot synced from the app to the keyboard extension
/// only when the Developer Option "Experimental in-keyboard mic (WebKit)" is
/// enabled. API keys stay strictly in the shared Keychain and are never written here.
public struct ExperimentalKeyboardMicConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var speechEngine: String
    public var speechPreset: String
    public var speechEndpoint: String
    public var speechModel: String
    public var speechKeyAccount: String
    public var speechKeyOptional: Bool
    public var speechLanguage: String?
    public var llmPreset: String
    public var llmBaseURL: String
    public var llmModel: String
    public var llmKeyAccount: String
    public var llmKeyOptional: Bool
    public var transcribeCleanup: Bool
    public var transcribeStructure: Bool
    public var transcribePrompt: String
    public var translateCleanup: Bool
    public var translateTargetLanguage: String
    public var translatePrompt: String
    public var mainLanguage: String
    public var dictionaryTerms: [String]
    public var dictionaryAliases: [DictionaryAliasEntry]
    public var dictionaryNotes: String
    public var liveStreamingEnabled: Bool
    public var speculativeHeadStartEnabled: Bool
    public var predictedOutputsEnabled: Bool
    public var archiveAudio: Bool
    public var includeDiagnosticsText: Bool
    /// Pre-rendered Go `internal/compose` system prompts synced from the main app so the
    /// lightweight keyboard extension runs 100% identical desktop/Route-A prompts with 0 MB Go overhead.
    public var transcribeSystemPromptZH: String
    public var transcribeSystemPromptEN: String
    public var translateSystemPromptZH: String
    public var translateSystemPromptEN: String

    public init(
        enabled: Bool = false,
        speechEngine: String = "onDevice",
        speechPreset: String = "openai",
        speechEndpoint: String = "",
        speechModel: String = "",
        speechKeyAccount: String = "asr.remote",
        speechKeyOptional: Bool = false,
        speechLanguage: String? = nil,
        llmPreset: String = "openai",
        llmBaseURL: String = "",
        llmModel: String = "",
        llmKeyAccount: String = "llm.openai",
        llmKeyOptional: Bool = false,
        transcribeCleanup: Bool = true,
        transcribeStructure: Bool = true,
        transcribePrompt: String = "",
        translateCleanup: Bool = true,
        translateTargetLanguage: String = "en",
        translatePrompt: String = "",
        mainLanguage: String = "en",
        dictionaryTerms: [String] = [],
        dictionaryAliases: [DictionaryAliasEntry] = [],
        dictionaryNotes: String = "",
        liveStreamingEnabled: Bool = true,
        speculativeHeadStartEnabled: Bool = true,
        predictedOutputsEnabled: Bool = true,
        archiveAudio: Bool = true,
        includeDiagnosticsText: Bool = false,
        transcribeSystemPromptZH: String = "",
        transcribeSystemPromptEN: String = "",
        translateSystemPromptZH: String = "",
        translateSystemPromptEN: String = ""
    ) {
        self.enabled = enabled
        self.speechEngine = speechEngine
        self.speechPreset = speechPreset
        self.speechEndpoint = speechEndpoint
        self.speechModel = speechModel
        self.speechKeyAccount = speechKeyAccount
        self.speechKeyOptional = speechKeyOptional
        self.speechLanguage = speechLanguage
        self.llmPreset = llmPreset
        self.llmBaseURL = llmBaseURL
        self.llmModel = llmModel
        self.llmKeyAccount = llmKeyAccount
        self.llmKeyOptional = llmKeyOptional
        self.transcribeCleanup = transcribeCleanup
        self.transcribeStructure = transcribeStructure
        self.transcribePrompt = transcribePrompt
        self.translateCleanup = translateCleanup
        self.translateTargetLanguage = translateTargetLanguage
        self.translatePrompt = translatePrompt
        self.mainLanguage = mainLanguage
        self.dictionaryTerms = dictionaryTerms
        self.dictionaryAliases = dictionaryAliases
        self.dictionaryNotes = dictionaryNotes
        self.liveStreamingEnabled = liveStreamingEnabled
        self.speculativeHeadStartEnabled = speculativeHeadStartEnabled
        self.predictedOutputsEnabled = predictedOutputsEnabled
        self.archiveAudio = archiveAudio
        self.includeDiagnosticsText = includeDiagnosticsText
        self.transcribeSystemPromptZH = transcribeSystemPromptZH
        self.transcribeSystemPromptEN = transcribeSystemPromptEN
        self.translateSystemPromptZH = translateSystemPromptZH
        self.translateSystemPromptEN = translateSystemPromptEN
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        speechEngine = try c.decodeIfPresent(String.self, forKey: .speechEngine) ?? "onDevice"
        speechPreset = try c.decodeIfPresent(String.self, forKey: .speechPreset) ?? "openai"
        speechEndpoint = try c.decodeIfPresent(String.self, forKey: .speechEndpoint) ?? ""
        speechModel = try c.decodeIfPresent(String.self, forKey: .speechModel) ?? ""
        speechKeyAccount = try c.decodeIfPresent(String.self, forKey: .speechKeyAccount) ?? "asr.remote"
        speechKeyOptional = try c.decodeIfPresent(Bool.self, forKey: .speechKeyOptional) ?? false
        speechLanguage = try c.decodeIfPresent(String.self, forKey: .speechLanguage)
        llmPreset = try c.decodeIfPresent(String.self, forKey: .llmPreset) ?? "openai"
        llmBaseURL = try c.decodeIfPresent(String.self, forKey: .llmBaseURL) ?? ""
        llmModel = try c.decodeIfPresent(String.self, forKey: .llmModel) ?? ""
        llmKeyAccount = try c.decodeIfPresent(String.self, forKey: .llmKeyAccount) ?? "llm.openai"
        llmKeyOptional = try c.decodeIfPresent(Bool.self, forKey: .llmKeyOptional) ?? false
        transcribeCleanup = try c.decodeIfPresent(Bool.self, forKey: .transcribeCleanup) ?? true
        transcribeStructure = try c.decodeIfPresent(Bool.self, forKey: .transcribeStructure) ?? true
        transcribePrompt = try c.decodeIfPresent(String.self, forKey: .transcribePrompt) ?? ""
        translateCleanup = try c.decodeIfPresent(Bool.self, forKey: .translateCleanup) ?? true
        translateTargetLanguage = try c.decodeIfPresent(String.self, forKey: .translateTargetLanguage) ?? "en"
        translatePrompt = try c.decodeIfPresent(String.self, forKey: .translatePrompt) ?? ""
        mainLanguage = try c.decodeIfPresent(String.self, forKey: .mainLanguage) ?? "en"
        dictionaryTerms = try c.decodeIfPresent([String].self, forKey: .dictionaryTerms) ?? []
        dictionaryAliases = try c.decodeIfPresent([DictionaryAliasEntry].self, forKey: .dictionaryAliases) ?? []
        dictionaryNotes = try c.decodeIfPresent(String.self, forKey: .dictionaryNotes) ?? ""
        liveStreamingEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveStreamingEnabled) ?? true
        speculativeHeadStartEnabled = try c.decodeIfPresent(Bool.self, forKey: .speculativeHeadStartEnabled) ?? true
        predictedOutputsEnabled = try c.decodeIfPresent(Bool.self, forKey: .predictedOutputsEnabled) ?? true
        archiveAudio = try c.decodeIfPresent(Bool.self, forKey: .archiveAudio) ?? true
        includeDiagnosticsText = try c.decodeIfPresent(Bool.self, forKey: .includeDiagnosticsText) ?? false
        transcribeSystemPromptZH = try c.decodeIfPresent(String.self, forKey: .transcribeSystemPromptZH) ?? ""
        transcribeSystemPromptEN = try c.decodeIfPresent(String.self, forKey: .transcribeSystemPromptEN) ?? ""
        translateSystemPromptZH = try c.decodeIfPresent(String.self, forKey: .translateSystemPromptZH) ?? ""
        translateSystemPromptEN = try c.decodeIfPresent(String.self, forKey: .translateSystemPromptEN) ?? ""
    }

    /// True when the toggle is ON and a remote transcription endpoint supported by
    /// in-keyboard capture is configured: OpenAI-compatible HTTP endpoints (with
    /// live Realtime WebSocket upgrade on OpenAI), Soniox real-time WebSocket ASR,
    /// or Alibaba Cloud / Qwen DashScope real-time WebSocket ASR.
    public var supportsStandaloneCapture: Bool {
        guard enabled, speechEngine == "remote" else { return false }
        let lowerPreset = speechPreset.lowercased()
        if lowerPreset == "doubao" || lowerPreset == "gemini" {
            return false
        }
        let trimmed = speechEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerPreset == "aliyun" || lowerPreset == "soniox" {
            return trimmed.isEmpty
                || trimmed.hasPrefix("wss://")
                || trimmed.hasPrefix("ws://")
                || trimmed.hasPrefix("https://")
                || trimmed.hasPrefix("http://")
        }
        return trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://")
    }
}

public struct DictionaryAliasEntry: Codable, Equatable, Sendable {
    public var term: String
    public var aliases: [String]

    public init(term: String, aliases: [String]) {
        self.term = term
        self.aliases = aliases
    }
}

/// Completed or failed in-keyboard dictation queued in the shared App Group so the main app
/// imports it into History (or Unsent/Failed takes for 1-tap Retry when `failedError` is set).
public struct PendingKeyboardHistoryItem: Codable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var feature: DictationFeature
    public var speech: String
    public var result: String
    public var warning: String
    public var seconds: Double
    public var audioFileName: String?
    /// Non-nil when transcription failed after audio was captured; imported as a failed Take for Retry.
    public var failedError: String?
    /// Measured 10th-percentile acoustic noise floor (dBFS), for real environment insights.
    public var noiseFloorDB: Double?
    /// Measured 90th-percentile speech level (dBFS), for real whisper/quiet-speech insights.
    public var speechLevelDB: Double?

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        feature: DictationFeature,
        speech: String,
        result: String,
        warning: String = "",
        seconds: Double = 0,
        audioFileName: String? = nil,
        failedError: String? = nil,
        noiseFloorDB: Double? = nil,
        speechLevelDB: Double? = nil
    ) {
        self.id = id
        self.date = date
        self.feature = feature
        self.speech = speech
        self.result = result
        self.warning = warning
        self.seconds = seconds
        self.audioFileName = audioFileName
        self.failedError = failedError
        self.noiseFloorDB = noiseFloorDB
        self.speechLevelDB = speechLevelDB
    }
}

/// Lightweight intent stored by the keyboard when the user taps Speak while the
/// container app session is offline, so returning to the keyboard starts recording immediately.
public struct PendingAutoRecord: Codable, Equatable, Sendable {
    public let feature: DictationFeature
    public let requestedAt: Date

    public init(feature: DictationFeature, requestedAt: Date = Date()) {
        self.feature = feature
        self.requestedAt = requestedAt
    }
}

/// Persisted result from an in-keyboard dictation that completed while the keyboard
/// was dismissed, surviving keyboard extension reloads.
public struct PendingInKeyboardResult: Codable, Equatable, Sendable {
    public let text: String
    public let documentID: String?
    public let createdAt: Date

    public init(text: String, documentID: String?, createdAt: Date = Date()) {
        self.text = text
        self.documentID = documentID
        self.createdAt = createdAt
    }
}

/// Persisted metadata for an in-keyboard recording interrupted by keyboard dismiss,
/// allowing reopening the keyboard within the TTL to auto-resume seamlessly with the
/// pre-dismiss audio stitched in front.
public struct InterruptedInKeyboardRecording: Codable, Equatable, Sendable {
    public let feature: DictationFeature
    public let documentID: String?
    public let startedAt: Date
    public let interruptedAt: Date
    public let liveTranscript: String

    public init(
        feature: DictationFeature,
        documentID: String?,
        startedAt: Date,
        interruptedAt: Date = Date(),
        liveTranscript: String = ""
    ) {
        self.feature = feature
        self.documentID = documentID
        self.startedAt = startedAt
        self.interruptedAt = interruptedAt
        self.liveTranscript = liveTranscript
    }
}

/// The files and notifications between the keyboard and the app.
public final class DictationChannel: @unchecked Sendable {
    public enum Signal: String, Sendable {
        case command
        case state
    }

    /// The app's link that turns the keyboard's session on (the keyboard
    /// opens it when no session is alive).
    public static let startURL = URL(string: "voxt://dictation")!
    /// The keyboard's link that opens the main Voxt app directly.
    public static let appURL = URL(string: "voxt://open")!
    /// The keyboard's link that opens History.
    public static let historyURL = URL(string: "voxt://history")!

    /// Whether url is the keyboard's History link.
    public static func isHistory(_ url: URL) -> Bool {
        url.scheme == "voxt" && url.host == "history"
    }

    /// Whether url is the keyboard's link.
    public static func isStart(_ url: URL) -> Bool {
        url.scheme == "voxt" && url.host == "dictation"
    }

    /// The App Group both targets name in their Info.plist (VoxtAppGroup),
    /// set from the build setting VOXT_APP_GROUP.
    public static var appGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "VoxtAppGroup") as? String, !group.isEmpty else { return nil }
        return group
    }

    /// The channel in the App Group's container; nil when the container
    /// cannot be opened (a keyboard without full access, or no group).
    public static func shared(group: String? = appGroup) -> DictationChannel? {
        guard let group, let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return DictationChannel(directory: container.appendingPathComponent("Dictation", isDirectory: true), name: group)
    }

    let directory: URL
    /// Prefixes the Darwin notifications, which are system-wide.
    let name: String
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var directoryCreated = false
    private let commandURL: URL
    private let stateURL: URL
    private let ackURL: URL
    private let languageURL: URL
    private let experimentalMicURL: URL
    private let diagEnabledURL: URL
    private let keyboardDiagURL: URL
    private let trackedInsertionURL: URL
    private let learnedTermsURL: URL
    private let knownTermsURL: URL
    private let correctionHistoryURL: URL
    private let pendingAutoRecordURL: URL
    private let pendingHistoryURL: URL
    private let pendingHistoryAudioDir: URL
    private let pendingInKeyboardResultURL: URL
    private let interruptedInKeyboardURL: URL
    private let interruptedInKeyboardAudioURL: URL

    public init(directory: URL, name: String) {
        self.directory = directory
        self.name = name
        commandURL = directory.appendingPathComponent("command.json")
        stateURL = directory.appendingPathComponent("state.json")
        ackURL = directory.appendingPathComponent("ack.json")
        languageURL = directory.appendingPathComponent("language.json")
        experimentalMicURL = directory.appendingPathComponent("experimental_mic.json")
        diagEnabledURL = directory.appendingPathComponent("diag_enabled.json")
        keyboardDiagURL = directory.appendingPathComponent("keyboard_diag.json")
        trackedInsertionURL = directory.appendingPathComponent("tracked_insertion.json")
        learnedTermsURL = directory.appendingPathComponent("learned_terms.json")
        knownTermsURL = directory.appendingPathComponent("known_terms.json")
        correctionHistoryURL = directory.appendingPathComponent("correction_history.json")
        pendingAutoRecordURL = directory.appendingPathComponent("pending_auto_record.json")
        pendingHistoryURL = directory.appendingPathComponent("pending_history.json")
        pendingHistoryAudioDir = directory.appendingPathComponent("pending_history_audio", isDirectory: true)
        pendingInKeyboardResultURL = directory.appendingPathComponent("pending_in_keyboard_result.json")
        interruptedInKeyboardURL = directory.appendingPathComponent("interrupted_in_keyboard.json")
        interruptedInKeyboardAudioURL = directory.appendingPathComponent("interrupted_in_keyboard.pcm")
    }

    private struct ResultAck: Codable {
        var resultID: Int
    }

    private struct LanguagePreference: Codable {
        var language: String
    }

    private struct DiagnosticsFlag: Codable {
        var enabled: Bool
    }

    public struct KeyboardDiagnosticEntry: Codable, Equatable, Sendable {
        public var timestamp: Date
        public var event: String
        public var detail: String

        public init(timestamp: Date = Date(), event: String, detail: String = "") {
            self.timestamp = timestamp
            self.event = event
            self.detail = detail
        }
    }

    func notificationName(_ signal: Signal) -> String { "\(name).dictation.\(signal.rawValue)" }

    public func send(_ command: DictationCommand) throws {
        try write(command, to: commandURL)
        post(.command)
    }

    public func command() -> DictationCommand? {
        read(DictationCommand.self, from: commandURL)
    }

    public func publish(_ state: DictationState) throws {
        try write(state, to: stateURL)
        post(.state)
    }

    public func state() -> DictationState? {
        read(DictationState.self, from: stateURL)
    }

    /// Tells the app that the keyboard has handled resultID, so the app can
    /// remove the answer text from state.json without racing command.json.
    public func acknowledge(_ resultID: Int) throws {
        try write(ResultAck(resultID: resultID), to: ackURL)
        post(.command)
    }

    /// The highest resultID acknowledged by the keyboard, or 0 when none.
    public func acknowledgedResultID() -> Int {
        read(ResultAck.self, from: ackURL)?.resultID ?? 0
    }

    /// Stores the app's UI language preference ("", "en", "zh-Hans") so the
    /// keyboard extension follows it immediately, even when dictation is off.
    public func setLanguage(_ tag: String) throws {
        try write(LanguagePreference(language: tag), to: languageURL)
        post(.state)
    }

    /// Reads the app's UI language preference, or "" when unset.
    public func language() -> String {
        read(LanguagePreference.self, from: languageURL)?.language ?? ""
    }

    /// Stores the non-secret Developer Option config for optional experimental
    /// in-keyboard capture. Default is disabled (nil / enabled == false).
    public func setExperimentalMicConfig(_ config: ExperimentalKeyboardMicConfig) throws {
        try write(config, to: experimentalMicURL)
        post(.state)
    }

    /// Reads the optional experimental in-keyboard capture config (nil when unset).
    public func experimentalMicConfig() -> ExperimentalKeyboardMicConfig? {
        read(ExperimentalKeyboardMicConfig.self, from: experimentalMicURL)
    }

    /// Lightweight `stat()` stamp (mtime + file size) for `experimental_mic.json` so
    /// the keyboard extension can cache the decoded ~14 KB config without re-reading
    /// and JSON-decoding it on the main thread during every 1 s poll.
    public func experimentalMicConfigStamp() -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: experimentalMicURL.path),
              let modified = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return "\(modified.timeIntervalSinceReferenceDate):\(size.intValue)"
    }

    /// Syncs whether Debug Diagnostics logging is enabled so the keyboard extension
    /// process records its own errors/fallbacks into the shared App Group ring buffer.
    public func setDiagnosticsEnabled(_ enabled: Bool) throws {
        try write(DiagnosticsFlag(enabled: enabled), to: diagEnabledURL)
        if !enabled {
            clearKeyboardDiagnostics()
        }
    }

    public func isDiagnosticsEnabled() -> Bool {
        read(DiagnosticsFlag.self, from: diagEnabledURL)?.enabled ?? false
    }

    /// Appends a diagnostic event from the keyboard extension process when Debug
    /// Diagnostics is enabled (capped at 120 most recent entries, never logs secrets).
    public func appendKeyboardDiagnostic(event: String, detail: String = "") {
        guard isDiagnosticsEnabled() else { return }
        var entries = read([KeyboardDiagnosticEntry].self, from: keyboardDiagURL) ?? []
        let safeDetail = String(detail.prefix(240))
        entries.append(KeyboardDiagnosticEntry(event: event, detail: safeDetail))
        if entries.count > 120 {
            entries.removeFirst(entries.count - 120)
        }
        try? write(entries, to: keyboardDiagURL)
    }

    /// Reads diagnostic events recorded by the keyboard extension process.
    public func keyboardDiagnostics() -> [KeyboardDiagnosticEntry] {
        read([KeyboardDiagnosticEntry].self, from: keyboardDiagURL) ?? []
    }

    /// Clears recorded keyboard extension diagnostic events.
    public func clearKeyboardDiagnostics() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: keyboardDiagURL)
    }

    // MARK: - Edit-to-Dictionary Learning

    /// Persists the most recent keyboard insertion so edits made after switching
    /// away to another keyboard and back can still be detected safely.
    public func saveTrackedInsertion(_ tracked: TrackedInsertion) {
        try? write(tracked, to: trackedInsertionURL)
    }

    /// Reads the most recent keyboard insertion snapshot, if any.
    public func trackedInsertion() -> TrackedInsertion? {
        read(TrackedInsertion.self, from: trackedInsertionURL)
    }

    /// Clears the tracked keyboard insertion snapshot once learned, undone, or dismissed.
    public func clearTrackedInsertion() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: trackedInsertionURL)
    }

    /// Queues a dictionary correction accepted from the keyboard extension and
    /// signals the container app so it persists immediately for the next dictation.
    public func appendLearnedTerm(_ suggestion: DictionarySuggestion) {
        var pending = read([DictionarySuggestion].self, from: learnedTermsURL) ?? []
        if !pending.contains(suggestion) {
            pending.append(suggestion)
            if pending.count > 64 {
                pending.removeFirst(pending.count - 64)
            }
            try? write(pending, to: learnedTermsURL)
        }
        post(.command)
    }

    /// Atomically reads and clears all pending dictionary corrections queued by the keyboard.
    public func drainLearnedTerms() -> [DictionarySuggestion] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: learnedTermsURL),
              let items = try? decoder.decode([DictionarySuggestion].self, from: data) else {
            return []
        }
        try? FileManager.default.removeItem(at: learnedTermsURL)
        return items
    }

    /// Syncs the app's current dictionary terms/aliases so the keyboard never
    /// suggests adding an entry that is already known.
    public func setKnownTerms(_ terms: [KnownDictionaryTerm]) {
        try? write(terms, to: knownTermsURL)
    }

    /// Reads the app's known dictionary terms/aliases.
    public func knownTerms() -> [KnownDictionaryTerm] {
        read([KnownDictionaryTerm].self, from: knownTermsURL) ?? []
    }

    /// Returns how many times an ordinary term was previously corrected within the repeat window.
    public func correctionCount(for normalizedTerm: String, now: Date = Date()) -> Int {
        let key = normalizedTerm.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return 0 }
        let entries = read([CorrectionHistoryEntry].self, from: correctionHistoryURL) ?? []
        guard let hit = entries.first(where: { $0.normalizedTerm == key }),
              now.timeIntervalSince(hit.lastSeenAt) <= DictionaryLearner.repeatWindowSeconds else {
            return 0
        }
        return hit.count
    }

    /// Increments the silent repeat-correction counter for an ordinary term (Tier 3 memory).
    public func recordDeferredCorrection(term: String, now: Date = Date()) {
        let key = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        var entries = (read([CorrectionHistoryEntry].self, from: correctionHistoryURL) ?? [])
            .filter { now.timeIntervalSince($0.lastSeenAt) <= DictionaryLearner.repeatWindowSeconds }
        if let idx = entries.firstIndex(where: { $0.normalizedTerm == key }) {
            entries[idx].count += 1
            entries[idx].lastSeenAt = now
        } else {
            entries.append(CorrectionHistoryEntry(normalizedTerm: key, count: 1, lastSeenAt: now))
        }
        if entries.count > 100 {
            entries.sort { $0.lastSeenAt > $1.lastSeenAt }
            entries = Array(entries.prefix(100))
        }
        try? write(entries, to: correctionHistoryURL)
    }

    /// Clears a term's deferred counter once the user adds or dismisses it.
    public func clearDeferredCorrection(term: String) {
        let key = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        var entries = read([CorrectionHistoryEntry].self, from: correctionHistoryURL) ?? []
        let before = entries.count
        entries.removeAll { $0.normalizedTerm == key }
        if entries.count != before {
            try? write(entries, to: correctionHistoryURL)
        }
    }

    // MARK: - Auto-Record on Return After Wake

    /// Marks that the user tapped Speak while offline and wants recording to start
    /// automatically the instant they return to the keyboard after waking the app.
    public func setPendingAutoRecord(_ pending: PendingAutoRecord) {
        try? write(pending, to: pendingAutoRecordURL)
    }

    /// Atomically consumes a fresh pending auto-record request (nil if absent or expired).
    public func consumePendingAutoRecord(now: Date = Date(), maxAge: TimeInterval = 30) -> PendingAutoRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: pendingAutoRecordURL),
              let pending = try? decoder.decode(PendingAutoRecord.self, from: data) else {
            return nil
        }
        try? FileManager.default.removeItem(at: pendingAutoRecordURL)
        guard now.timeIntervalSince(pending.requestedAt) <= maxAge else {
            return nil
        }
        return pending
    }

    /// Clears any pending auto-record request.
    public func clearPendingAutoRecord() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: pendingAutoRecordURL)
    }

    // MARK: - In-Keyboard Dismiss / Reload Continuity

    /// Persists an in-keyboard result that completed while dismissed so it survives
    /// keyboard extension process termination and auto-inserts/recovers on reopen.
    public func savePendingInKeyboardResult(_ result: PendingInKeyboardResult) {
        try? write(result, to: pendingInKeyboardResultURL)
    }

    /// Consumes a fresh persisted in-keyboard result if within `maxAge`.
    public func consumePendingInKeyboardResult(maxAge: TimeInterval = 300, now: Date = Date()) -> PendingInKeyboardResult? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: pendingInKeyboardResultURL),
              let pending = try? decoder.decode(PendingInKeyboardResult.self, from: data) else {
            return nil
        }
        try? FileManager.default.removeItem(at: pendingInKeyboardResultURL)
        guard now.timeIntervalSince(pending.createdAt) <= maxAge else {
            return nil
        }
        return pending
    }

    /// Clears any persisted pending in-keyboard result.
    public func clearPendingInKeyboardResult() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: pendingInKeyboardResultURL)
    }

    /// Persists an in-keyboard recording interrupted by keyboard dismiss along with
    /// the 16 kHz mono PCM16 audio already captured, so reopening the keyboard
    /// automatically resumes recording seamlessly.
    public func saveInterruptedInKeyboardRecording(_ recording: InterruptedInKeyboardRecording, pcm16: Data) {
        lock.lock()
        defer { lock.unlock() }
        if !directoryCreated {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            directoryCreated = true
        }
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        if !pcm16.isEmpty {
            try? pcm16.write(to: interruptedInKeyboardAudioURL, options: options)
        } else {
            try? FileManager.default.removeItem(at: interruptedInKeyboardAudioURL)
        }
        if let data = try? encoder.encode(recording) {
            try? data.write(to: interruptedInKeyboardURL, options: options)
        }
    }

    /// Consumes an interrupted in-keyboard recording (and its captured PCM16 prefix)
    /// if the user returns to the keyboard within `maxAge`.
    public func consumeInterruptedInKeyboardRecording(
        maxAge: TimeInterval = 60,
        now: Date = Date()
    ) -> (recording: InterruptedInKeyboardRecording, pcm16: Data)? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: interruptedInKeyboardURL),
              let recording = try? decoder.decode(InterruptedInKeyboardRecording.self, from: data) else {
            return nil
        }
        let pcm = (try? Data(contentsOf: interruptedInKeyboardAudioURL)) ?? Data()
        try? FileManager.default.removeItem(at: interruptedInKeyboardURL)
        try? FileManager.default.removeItem(at: interruptedInKeyboardAudioURL)
        guard now.timeIntervalSince(recording.interruptedAt) <= maxAge else {
            return nil
        }
        return (recording: recording, pcm16: pcm)
    }

    /// Clears any interrupted in-keyboard recording state.
    public func clearInterruptedInKeyboardRecording() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: interruptedInKeyboardURL)
        try? FileManager.default.removeItem(at: interruptedInKeyboardAudioURL)
    }

    // MARK: - In-Keyboard History Sync

    /// Queues a completed in-keyboard dictation (with optional 16 kHz mono PCM16 audio)
    /// in the shared App Group so the main app imports it into History.
    public func appendPendingHistory(_ item: PendingKeyboardHistoryItem, pcm16: Data? = nil) {
        lock.lock()
        var entry = item
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        if let pcm16, !pcm16.isEmpty {
            let fileName = "\(entry.id.uuidString).pcm"
            do {
                try FileManager.default.createDirectory(at: pendingHistoryAudioDir, withIntermediateDirectories: true)
                let audioURL = pendingHistoryAudioDir.appendingPathComponent(fileName)
                try pcm16.write(to: audioURL, options: options)
                entry.audioFileName = fileName
            } catch {
                entry.audioFileName = nil
            }
        }
        var pending: [PendingKeyboardHistoryItem] = []
        if let data = try? Data(contentsOf: pendingHistoryURL),
           let decoded = try? decoder.decode([PendingKeyboardHistoryItem].self, from: data) {
            pending = decoded
        }
        pending.append(entry)
        if pending.count > 100 {
            let dropped = pending.prefix(pending.count - 100)
            for old in dropped {
                if let name = old.audioFileName {
                    try? FileManager.default.removeItem(at: pendingHistoryAudioDir.appendingPathComponent(name))
                }
            }
            pending.removeFirst(pending.count - 100)
        }
        if let data = try? encoder.encode(pending) {
            if !directoryCreated {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                directoryCreated = true
            }
            try? data.write(to: pendingHistoryURL, options: options)
        }
        lock.unlock()
        post(.command)
    }

    /// Atomically drains all queued in-keyboard history entries and their optional PCM16 audio.
    public func drainPendingHistory() -> [(item: PendingKeyboardHistoryItem, pcm16: Data?)] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: pendingHistoryURL),
              let items = try? decoder.decode([PendingKeyboardHistoryItem].self, from: data) else {
            return []
        }
        try? FileManager.default.removeItem(at: pendingHistoryURL)
        return items.map { item in
            var pcm: Data?
            if let name = item.audioFileName {
                let url = pendingHistoryAudioDir.appendingPathComponent(name)
                pcm = try? Data(contentsOf: url)
                try? FileManager.default.removeItem(at: url)
            }
            return (item: item, pcm16: pcm)
        }
    }

    /// Calls handler, on the main queue, whenever the other side posts
    /// signal, until the observation is released.
    public func observe(_ signal: Signal, handler: @escaping @Sendable () -> Void) -> DarwinObservation {
        DarwinObservation(name: notificationName(signal), handler: handler)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        let data = try encoder.encode(value)
        if !directoryCreated {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            directoryCreated = true
        }
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        do {
            try data.write(to: url, options: options)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: options)
        }
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func post(_ signal: Signal) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(notificationName(signal) as CFString), nil, nil, true)
    }
}

/// A Darwin notification observer, removed when released.
/// Uses a locked token table instead of an unretained raw object pointer so
/// callbacks arriving concurrently with `deinit` can never dereference freed memory.
public final class DarwinObservation: @unchecked Sendable {
    private static let lock = NSLock()
    private static var nextToken: UInt = 1
    private static var handlers: [UInt: @Sendable () -> Void] = [:]

    private let token: UInt
    private let name: String

    init(name: String, handler: @escaping @Sendable () -> Void) {
        self.name = name
        let token: UInt = Self.lock.withLock {
            let current = Self.nextToken
            Self.nextToken = current &+ 1
            if Self.nextToken == 0 { Self.nextToken = 1 }
            Self.handlers[current] = handler
            return current
        }
        self.token = token
        let observer = UnsafeRawPointer(bitPattern: token)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), observer, { _, observer, _, _, _ in
            guard let observer else { return }
            let token = UInt(bitPattern: observer)
            let handler = DarwinObservation.lock.withLock { DarwinObservation.handlers[token] }
            guard let handler else { return }
            DispatchQueue.main.async { handler() }
        }, name as CFString, nil, .deliverImmediately)
    }

    deinit {
        Self.lock.withLock {
            _ = Self.handlers.removeValue(forKey: token)
        }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            UnsafeRawPointer(bitPattern: token),
            CFNotificationName(name as CFString),
            nil
        )
    }
}
