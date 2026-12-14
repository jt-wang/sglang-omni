import Foundation
import Security
import UIKit
import VoxtBridge
import VoxtKeyboard

/// Isolated experimental in-keyboard voice backend combining `WebKitAudioCapture`
/// with a lightweight pure-Swift `URLSession` client for OpenAI-compatible remote
/// ASR and macOS-parity LLM cleanup/translation.
///
/// Key optimizations:
/// - Pre-warms TLS/HTTP2 connections to ASR + LLM hosts while speaking.
/// - Trims leading/trailing silence (with 120 ms safety pad) before WAV upload.
/// - Shares the exact macOS Go `compose` cleanup/structure rules (zh-Hans & en),
///   dictionary terms, and `gpt-5*`/`o*` reasoning-effort handling.
/// - Emits per-stage millisecond telemetry (`stopToAudioMs`, `asrMs`, `llmMs`,
///   `llmStatus`, `totalStopMs`) to cross-process Debug Diagnostics.
@MainActor
final class KeyboardDirectPipeline: InKeyboardVoiceBackend {
    private let channel: DictationChannel?
    private let capture: WebKitAudioCapture
    private var inFlight: Task<Void, Never>?
    private var warmupTask: Task<Void, Never>?
    private var realtimeStreamer: KeyboardRealtimeStreamer?
    private var speculativeCleaner: KeyboardSpeculativeCleaner?
    private var speculativeDebounceTask: Task<Void, Never>?
    private var onPartial: (@MainActor (String) -> Void)?
    private var activeConfig: ExperimentalKeyboardMicConfig?
    private var activeLLMKey: String = ""
    /// Pre-dismiss 16 kHz mono PCM16 audio stitched in front of a resumed recording.
    private var prefixPCM = Data()
    /// Pre-dismiss already-streamed ASR transcript preserved across brief keyboard dismiss/resume.
    private var prefixTranscript = ""

    init(channel: DictationChannel?, hostView: UIView?) {
        self.channel = channel
        self.capture = WebKitAudioCapture(hostView: hostView)
    }

    func setPartialHandler(_ handler: (@MainActor (String) -> Void)?) {
        onPartial = handler
    }

    func snapshotCapturedPCM() -> Data {
        var combined = Data()
        if !prefixPCM.isEmpty { combined.append(prefixPCM) }
        let current = capture.currentCapturedPCM
        if !current.isEmpty { combined.append(current) }
        return combined
    }

    func prependPrefixPCM(_ pcm: Data) {
        prefixPCM = pcm
    }

    func prependPrefixTranscript(_ text: String) {
        prefixTranscript = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isAvailable: Bool {
        guard let config = channel?.experimentalMicConfig(), config.supportsStandaloneCapture else {
            return false
        }
        if config.speechKeyOptional {
            return true
        }
        let key = Self.readKeychainKey(account: config.speechKeyAccount)
        return !(key?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard isAvailable else { return false }
        inFlight?.cancel()
        inFlight = nil
        teardownActiveStream()

        if let config = channel?.experimentalMicConfig() {
            activeConfig = config
            prewarmConnections(config: config)
            let speechKey = Self.readKeychainKey(account: config.speechKeyAccount) ?? ""
            let llmKey = Self.readKeychainKey(account: config.llmKeyAccount) ?? ""
            activeLLMKey = llmKey

            if config.speculativeHeadStartEnabled && config.transcribeCleanup {
                speculativeCleaner = KeyboardSpeculativeCleaner()
            }

            if let streamer = KeyboardRealtimeStreamer(
                config: config,
                apiKey: speechKey,
                onPartial: { [weak self] text, isCompleted in
                    Task { @MainActor in
                        self?.handleLivePartial(text, isCompleted: isCompleted)
                    }
                }
            ) {
                realtimeStreamer = streamer
                streamer.start()
            }
        }

        let onChunk: (@MainActor (Data) -> Void)?
        if let activeStreamer = realtimeStreamer {
            onChunk = { [weak activeStreamer] pcm in
                activeStreamer?.append(pcm16: pcm)
            }
        } else {
            onChunk = nil
        }
        return capture.start(
            onLevel: onLevel,
            onChunk: onChunk,
            onFailure: { [weak self] reason in
                self?.teardownActiveStream()
                onFailure(reason)
            }
        )
    }

    func finish(
        feature: DictationFeature,
        onComplete: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        guard let config = channel?.experimentalMicConfig(), config.supportsStandaloneCapture else {
            teardownActiveStream()
            capture.cancel()
            onComplete(.failure(PipelineError.unavailable))
            return
        }
        let speechKey = Self.readKeychainKey(account: config.speechKeyAccount) ?? ""
        let llmKey = Self.readKeychainKey(account: config.llmKeyAccount) ?? ""
        let stopAt = ContinuousClock.now
        let channelRef = channel

        let activeStreamer = realtimeStreamer
        let activeSpeculative = (feature == .transcribe && config.transcribeCleanup && config.speculativeHeadStartEnabled)
            ? speculativeCleaner
            : nil
        speculativeDebounceTask?.cancel()
        speculativeDebounceTask = nil
        if activeSpeculative == nil {
            speculativeCleaner?.cancelAll()
        }
        realtimeStreamer = nil
        speculativeCleaner = nil

        // Stop-time HeadStart: enqueue any final live partial into the chained incremental cleaner
        // so it overlaps with ASR finalization.
        if let activeSpeculative {
            let liveSuffix = activeStreamer?.latestText ?? ""
            let latest = Self.joinTranscripts(prefixTranscript, liveSuffix)
            if latest.count >= 4 {
                activeSpeculative.enqueue(
                    targetRaw: latest,
                    cleanFull: { raw in
                        await Self.maybeProcessLLM(speech: raw, feature: .transcribe, config: config, apiKey: llmKey)
                    },
                    cleanTail: { prefix, tail in
                        await Self.maybeProcessTailLLM(cleanedPrefix: prefix, rawTail: tail, config: config, apiKey: llmKey)
                    },
                    joinCleaned: { a, b in Self.joinCleaned(a, b) },
                    hasRetractionCue: { tail in Self.hasRetractionCue(tail) }
                )
            }
        }

        let carriedPrefix = prefixPCM
        let carriedTranscript = prefixTranscript
        prefixPCM.removeAll(keepingCapacity: false)
        prefixTranscript = ""

        capture.stop { [weak self] audioResult in
            guard let self else {
                activeStreamer?.cancel()
                activeSpeculative?.cancelAll()
                return
            }
            let stopToAudioMs = Self.elapsedMs(since: stopAt)
            let resolvedResult: Result<WebKitAudioCapture.CapturedAudio, Error>
            switch audioResult {
            case .success(let captured):
                if carriedPrefix.isEmpty {
                    resolvedResult = .success(captured)
                } else {
                    var combined = Data(capacity: carriedPrefix.count + captured.fullPCM.count)
                    combined.append(carriedPrefix)
                    combined.append(captured.fullPCM)
                    resolvedResult = .success(WebKitAudioCapture.CapturedAudio(fullPCM: combined, trailingPCM: captured.trailingPCM))
                }
            case .failure(let error):
                if carriedPrefix.count >= 9600 {
                    resolvedResult = .success(WebKitAudioCapture.CapturedAudio(fullPCM: carriedPrefix, trailingPCM: Data()))
                } else {
                    resolvedResult = .failure(error)
                }
            }
            switch resolvedResult {
            case .failure(let error):
                activeStreamer?.cancel()
                activeSpeculative?.cancelAll()
                channelRef?.appendKeyboardDiagnostic(
                    event: "kb.webkit.audio_error",
                    detail: "stopToAudioMs=\(stopToAudioMs) err=\(error.localizedDescription)"
                )
                onComplete(.failure(error))
            case .success(let captured):
                let pcm16 = captured.fullPCM
                let trailingPCM = captured.trailingPCM
                let hasResumedPrefix = !carriedPrefix.isEmpty
                self.inFlight?.cancel()
                self.inFlight = Task {
                    let rawDurMs = (pcm16.count / 2) * 1000 / 16_000
                    let audioStats = Self.analyzePCM16(pcm16, sampleRate: 16_000)
                    do {
                        let (normalizedPCM, gainDB) = Self.normalizePCM16(pcm16, sampleRate: 16_000)
                        channelRef?.appendKeyboardDiagnostic(
                            event: "kb.webkit.audio",
                            detail: "\(audioStats.summary) rawMs=\(rawDurMs) gainDB=\(String(format: "%+.1f", gainDB))\(hasResumedPrefix ? " resumed=true" : "")"
                        )

                        let asrStart = ContinuousClock.now
                        let rawTranscript: String
                        var path = "batch"
                        var wsMs = -1
                        var turns = 0
                        var wavKB = 0
                        if let activeStreamer, (!hasResumedPrefix || !carriedTranscript.isEmpty) {
                            let outcome = await activeStreamer.finish(trailingPCM: trailingPCM)
                            wsMs = outcome.wsConnectMs
                            turns = outcome.completedTurns
                            if let streamed = outcome.text, !streamed.isEmpty {
                                rawTranscript = Self.joinTranscripts(carriedTranscript, streamed)
                                path = hasResumedPrefix ? "realtime_resumed" : "realtime"
                            } else if hasResumedPrefix && !carriedTranscript.isEmpty && captured.fullPCM.count < 9600 {
                                rawTranscript = carriedTranscript
                                path = "realtime_resumed"
                            } else {
                                try Task.checkCancellation()
                                let wav = Self.wrapWAV(pcm16: normalizedPCM, sampleRate: 16_000)
                                wavKB = max(1, wav.count / 1024)
                                rawTranscript = try await Self.transcribe(wav: wav, config: config, apiKey: speechKey)
                                path = hasResumedPrefix ? "batch_resumed" : "batch_fallback(\(outcome.fallbackReason ?? "empty"))"
                            }
                        } else {
                            activeStreamer?.cancel()
                            let wav = Self.wrapWAV(pcm16: normalizedPCM, sampleRate: 16_000)
                            wavKB = max(1, wav.count / 1024)
                            rawTranscript = try await Self.transcribe(wav: wav, config: config, apiKey: speechKey)
                            if hasResumedPrefix { path = "batch_resumed" }
                        }
                        let transcript = Self.applyDictionaryAliases(rawTranscript, entries: config.dictionaryAliases)
                        let asrMs = Self.elapsedMs(since: asrStart)
                        try Task.checkCancellation()

                        let llmStart = ContinuousClock.now
                        let cleaned: String
                        let llmStatus: String
                        let resolvedModel: String
                        var headStart = "miss"
                        if let activeSpeculative {
                            switch await activeSpeculative.resolveOrPrefix(finalText: transcript) {
                            case .exact(let hit):
                                cleaned = hit.text
                                llmStatus = hit.status
                                resolvedModel = hit.model
                                headStart = "hit"
                            case .prefix(let cleanedPrefix, let rawTail, _):
                                if !rawTail.isEmpty && cleanedPrefix.count >= 20 && !Self.hasRetractionCue(rawTail) {
                                    // Chained incremental tail cleanup: earlier turns are already cleaned in RAM;
                                    // clean ONLY the final uncleaned tail with trailing context.
                                    let tailRes = await Self.maybeProcessTailLLM(
                                        cleanedPrefix: cleanedPrefix,
                                        rawTail: rawTail,
                                        config: config,
                                        apiKey: llmKey
                                    )
                                    cleaned = Self.joinCleaned(cleanedPrefix, tailRes.text)
                                    llmStatus = tailRes.status
                                    resolvedModel = tailRes.model
                                    headStart = "prefix_hit"
                                } else {
                                    let predicted = "<output>\n\(Self.joinCleaned(cleanedPrefix, rawTail))\n</output>"
                                    let res = await Self.maybeProcessLLM(
                                        speech: transcript,
                                        feature: feature,
                                        config: config,
                                        apiKey: llmKey,
                                        predictionOverride: predicted
                                    )
                                    cleaned = res.text
                                    llmStatus = res.status
                                    resolvedModel = res.model
                                    headStart = "prefix_pred"
                                }
                            case .none:
                                let res = await Self.maybeProcessLLM(
                                    speech: transcript,
                                    feature: feature,
                                    config: config,
                                    apiKey: llmKey
                                )
                                cleaned = res.text
                                llmStatus = res.status
                                resolvedModel = res.model
                            }
                        } else {
                            let res = await Self.maybeProcessLLM(
                                speech: transcript,
                                feature: feature,
                                config: config,
                                apiKey: llmKey
                            )
                            cleaned = res.text
                            llmStatus = res.status
                            resolvedModel = res.model
                        }
                        let llmMs = Self.elapsedMs(since: llmStart)
                        let totalStopMs = Self.elapsedMs(since: stopAt)
                        try Task.checkCancellation()

                        channelRef?.appendKeyboardDiagnostic(
                            event: "kb.webkit.timing",
                            detail: "path=\(path) wsMs=\(wsMs) turns=\(turns) headStart=\(headStart) stopToAudioMs=\(stopToAudioMs) wavKB=\(wavKB) asrMs=\(asrMs) llmMs=\(llmMs) llmStatus=\(llmStatus) llmModel=\(resolvedModel) totalStopMs=\(totalStopMs)"
                        )
                        if config.includeDiagnosticsText {
                            let rawPreview = transcript.replacingOccurrences(of: "\n", with: " ").prefix(180)
                            let outPreview = cleaned.replacingOccurrences(of: "\n", with: " ").prefix(180)
                            channelRef?.appendKeyboardDiagnostic(
                                event: "kb.webkit.text",
                                detail: "raw=\(rawPreview) | out=\(outPreview)"
                            )
                        }
                        // Persist to shared App Group history queue so every keyboard dictation
                        // (with raw transcript, cleaned result, real acoustic stats, and optional archived audio) appears in History.
                        let warningText = llmStatus.hasPrefix("err:") ? String(llmStatus.dropFirst(4)) : ""
                        let historyItem = PendingKeyboardHistoryItem(
                            date: Date(),
                            feature: feature,
                            speech: transcript,
                            result: cleaned,
                            warning: warningText,
                            seconds: Double(rawDurMs) / 1000.0,
                            noiseFloorDB: audioStats.p10FloorDB,
                            speechLevelDB: audioStats.p90SpeechDB
                        )
                        channelRef?.appendPendingHistory(historyItem, pcm16: config.archiveAudio ? pcm16 : nil)

                        await MainActor.run { onComplete(.success(cleaned)) }
                    } catch is CancellationError {
                        activeStreamer?.cancel()
                        activeSpeculative?.cancelAll()
                        return
                    } catch {
                        activeStreamer?.cancel()
                        activeSpeculative?.cancelAll()
                        let totalStopMs = Self.elapsedMs(since: stopAt)
                        let errMessage = error.localizedDescription.isEmpty ? "Transcription failed." : error.localizedDescription
                        channelRef?.appendKeyboardDiagnostic(
                            event: "kb.webkit.pipeline_error",
                            detail: "totalStopMs=\(totalStopMs) err=\(errMessage)"
                        )
                        // Preserve failed keyboard recording so the user sees the exact failure reason
                        // and can replay or 1-tap retry it inside the main app's History tab!
                        if pcm16.count >= 9600 {
                            let failedItem = PendingKeyboardHistoryItem(
                                date: Date(),
                                feature: feature,
                                speech: "",
                                result: "",
                                warning: errMessage,
                                seconds: Double(rawDurMs) / 1000.0,
                                failedError: errMessage,
                                noiseFloorDB: audioStats.p10FloorDB,
                                speechLevelDB: audioStats.p90SpeechDB
                            )
                            channelRef?.appendPendingHistory(failedItem, pcm16: pcm16)
                        }
                        await MainActor.run { onComplete(.failure(error)) }
                    }
                }
            }
        }
    }

    func cancel() {
        inFlight?.cancel()
        inFlight = nil
        warmupTask?.cancel()
        warmupTask = nil
        prefixPCM.removeAll(keepingCapacity: false)
        prefixTranscript = ""
        teardownActiveStream()
        capture.cancel()
    }

    func teardown() {
        cancel()
        capture.teardown()
    }

    private func teardownActiveStream() {
        speculativeDebounceTask?.cancel()
        speculativeDebounceTask = nil
        speculativeCleaner?.cancelAll()
        speculativeCleaner = nil
        realtimeStreamer?.cancel()
        realtimeStreamer = nil
        activeConfig = nil
        activeLLMKey = ""
    }

    private func handleLivePartial(_ text: String, isCompleted: Bool) {
        let combined = Self.joinTranscripts(prefixTranscript, text)
        guard !combined.isEmpty else { return }
        onPartial?(combined)
        guard isCompleted,
              let config = activeConfig,
              let cleaner = speculativeCleaner,
              config.speculativeHeadStartEnabled,
              config.transcribeCleanup,
              combined.count >= 12 else {
            return
        }
        let llmKey = activeLLMKey
        // Each completed ASR turn (~250ms breath or 6.5–11s soft-commit) advances the
        // chained incremental cleaner in the background, cleaning ONLY the new delta
        // instead of re-cleaning the entire monologue from scratch.
        let completedOnly = Self.joinTranscripts(prefixTranscript, realtimeStreamer?.completedText ?? text)
        guard completedOnly.count >= 12 else { return }
        speculativeDebounceTask?.cancel()
        speculativeDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, self != nil else { return }
            cleaner.enqueue(
                targetRaw: completedOnly,
                cleanFull: { raw in
                    await Self.maybeProcessLLM(speech: raw, feature: .transcribe, config: config, apiKey: llmKey)
                },
                cleanTail: { prefix, tail in
                    await Self.maybeProcessTailLLM(cleanedPrefix: prefix, rawTail: tail, config: config, apiKey: llmKey)
                },
                joinCleaned: { a, b in Self.joinCleaned(a, b) },
                hasRetractionCue: { tail in Self.hasRetractionCue(tail) }
            )
        }
    }

    nonisolated private static func joinTranscripts(_ prefix: String, _ suffix: String) -> String {
        let a = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        let aEndsCJK = a.last.map { isCJKChar($0) } ?? false
        let bStartsCJK = b.first.map { isCJKChar($0) } ?? false
        return (aEndsCJK && bStartsCJK) ? (a + b) : (a + " " + b)
    }

    nonisolated private static func joinCleaned(_ prefix: String, _ suffix: String) -> String {
        let a = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        let aEndsCJK = a.last.map { isCJKChar($0) || "，。！？；：、".contains($0) } ?? false
        let bStartsCJK = b.first.map { isCJKChar($0) } ?? false
        if aEndsCJK && bStartsCJK { return a + b }
        return a + " " + b
    }

    nonisolated private static func isCJKChar(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { s in
            (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value)
        }
    }

    nonisolated private static func hasRetractionCue(_ tail: String) -> Bool {
        let lower = tail.lowercased()
        let cues = ["不对", "不是", "全删", "重写", "重来", "算了还是", "刚才说错", "前面那个", "scratch that", "never mind", "actually no"]
        return cues.contains { lower.contains($0) }
    }

    // MARK: - TLS / HTTP2 Pre-Warming During Speech

    private func prewarmConnections(config: ExperimentalKeyboardMicConfig) {
        warmupTask?.cancel()
        var urls: [URL] = []
        if let u = URL(string: config.speechEndpoint), let origin = Self.originURL(from: u) {
            urls.append(origin)
        }
        if let u = URL(string: config.llmBaseURL), let origin = Self.originURL(from: u), !urls.contains(origin) {
            urls.append(origin)
        }
        guard !urls.isEmpty else { return }
        warmupTask = Task.detached(priority: .utility) {
            // Warm `ephemeralSession` (the EXACT session pool used by `callOpenAICompatible`
            // and `transcribe`), avoiding a +500 ms cold TLS handshake after Stop.
            for url in urls {
                var req = URLRequest(url: url, timeoutInterval: 4)
                req.httpMethod = "HEAD"
                _ = try? await Self.ephemeralSession.data(for: req)
            }
        }
    }

    private static func originURL(from url: URL) -> URL? {
        var comps = URLComponents()
        comps.scheme = url.scheme
        comps.host = url.host
        comps.port = url.port
        comps.path = "/"
        return comps.url
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: ContinuousClock.now)
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - Shared Keychain Reader

    /// Reads an API key from the shared Keychain access group, checking both
    /// iCloud Keychain (`kSecAttrSynchronizable = true`, used when iCloud sync is on)
    /// and device-only items (`kSecAttrSynchronizable = false`).
    /// Without `kSecAttrSynchronizable`, `SecItemCopyMatching` only searches
    /// non-synchronizable items and misses keys migrated to iCloud Keychain.
    private static func readKeychainKey(account: String) -> String? {
        if let synced = readKeychainKey(account: account, synchronizable: true) {
            return synced
        }
        return readKeychainKey(account: account, synchronizable: false)
    }

    private static func readKeychainKey(account: String, synchronizable: Bool) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Voxt",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Ephemeral HTTP Client with Stale-Socket (-1005) Retry

    private static let ephemeralSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 20
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }()

    /// Executes an idempotent POST with an automatic 1× fresh-socket retry on transient
    /// mobile HTTP/2 keep-alive drops (`NSURLErrorNetworkConnectionLost` -1005, etc.).
    private static func performRequestWithRetry(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await ephemeralSession.data(for: request)
        } catch let err as URLError where isTransientSocketError(err) {
            let freshCfg = URLSessionConfiguration.ephemeral
            freshCfg.waitsForConnectivity = false
            freshCfg.timeoutIntervalForRequest = request.timeoutInterval
            let freshSession = URLSession(configuration: freshCfg)
            defer { freshSession.finishTasksAndInvalidate() }
            return try await freshSession.data(for: request)
        }
    }

    private static func isTransientSocketError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .cannotConnectToHost, .timedOut, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    // MARK: - PCM16 Acoustic Summary & Silence Trimming

    private struct PCM16Stats {
        let p10FloorDB: Double?
        let p90SpeechDB: Double?
        let summary: String
    }

    private static func analyzePCM16(_ pcm16: Data, sampleRate: Int) -> PCM16Stats {
        let totalSamples = pcm16.count / 2
        guard totalSamples > 0, sampleRate > 0 else {
            return PCM16Stats(p10FloorDB: nil, p90SpeechDB: nil, summary: "samples=0")
        }
        let frameSamples = max(sampleRate / 50, 1) // 20 ms
        let frameCount = max(totalSamples / frameSamples, 1)
        var frameDBs: [Double] = []
        frameDBs.reserveCapacity(frameCount)
        var clipped = 0
        pcm16.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for f in 0..<frameCount {
                let s = f * frameSamples
                let e = min(s + frameSamples, totalSamples)
                var sq = 0.0
                for i in s..<e {
                    let v = Double(Int16(littleEndian: ptr[i])) / 32768.0
                    sq += v * v
                    if abs(v) >= 0.99 { clipped += 1 }
                }
                let r = sqrt(sq / Double(max(e - s, 1)))
                frameDBs.append(r > 0 ? max(20.0 * log10(r), -120.0) : -120.0)
            }
        }
        let sorted = frameDBs.sorted()
        let p10 = sorted[min(max(Int((Double(sorted.count - 1) * 0.10).rounded()), 0), sorted.count - 1)]
        let p90 = sorted[min(max(Int((Double(sorted.count - 1) * 0.90).rounded()), 0), sorted.count - 1)]
        let snr = max(0.0, p90 - p10)
        return PCM16Stats(
            p10FloorDB: p10,
            p90SpeechDB: p90,
            summary: String(format: "p10FloorDB=%.1f p90SpeechDB=%.1f estSNRDB=%.1f clipped=%d", p10, p90, snr, clipped)
        )
    }

    // MARK: - Non-Destructive Soft Gain Normalization & WAV Encoding

    /// Safely lifts quiet WebKit captures (e.g. -46 dBFS) toward -20 dBFS without ever
    /// trimming/chopping speech frames or clipping peaks (hard ceiling -3 dBFS).
    private static func normalizePCM16(_ pcm16: Data, sampleRate: Int) -> (Data, Double) {
        let totalSamples = pcm16.count / 2
        guard totalSamples > 0, sampleRate > 0 else { return (pcm16, 0) }
        let frameSamples = max(sampleRate / 50, 1)
        let frameCount = max(totalSamples / frameSamples, 1)
        var frameDBs: [Double] = []
        frameDBs.reserveCapacity(frameCount)
        var maxAbs = 0.0
        pcm16.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for f in 0..<frameCount {
                let s = f * frameSamples
                let e = min(s + frameSamples, totalSamples)
                var sq = 0.0
                for i in s..<e {
                    let v = Double(Int16(littleEndian: ptr[i])) / 32768.0
                    sq += v * v
                    let a = abs(v)
                    if a > maxAbs { maxAbs = a }
                }
                let r = sqrt(sq / Double(max(e - s, 1)))
                frameDBs.append(r > 0 ? max(20.0 * log10(r), -120.0) : -120.0)
            }
        }
        guard maxAbs > 1e-6 else { return (pcm16, 0) }
        let sorted = frameDBs.sorted()
        let p10 = sorted[min(max(Int((Double(sorted.count - 1) * 0.10).rounded()), 0), sorted.count - 1)]
        let p90 = sorted[min(max(Int((Double(sorted.count - 1) * 0.90).rounded()), 0), sorted.count - 1)]
        let peakDB = 20.0 * log10(maxAbs)
        // Only boost quiet captures when noise floor is safe (< -40 dBFS) and speech is below -22 dBFS.
        guard p10 < -40.0, p90 > -58.0, p90 < -22.0 else { return (pcm16, 0) }
        let desired = -20.0 - p90
        let floorBudget = max(0.0, -38.0 - p10)
        let peakBudget = max(0.0, -3.0 - peakDB)
        let gainDB = min(18.0, min(desired, min(floorBudget, peakBudget)))
        guard gainDB >= 1.0 else { return (pcm16, 0) }

        let linear = pow(10.0, gainDB / 20.0)
        var out = Data(count: totalSamples * 2)
        pcm16.withUnsafeBytes { rawIn in
            out.withUnsafeMutableBytes { rawOut in
                let src = rawIn.bindMemory(to: Int16.self)
                let dst = rawOut.bindMemory(to: Int16.self)
                for i in 0..<totalSamples {
                    let scaled = (Double(Int16(littleEndian: src[i])) * linear).rounded()
                    let clamped = max(-32768.0, min(32767.0, scaled))
                    dst[i] = Int16(clamped).littleEndian
                }
            }
        }
        return (out, gainDB)
    }

    private static func wrapWAV(pcm16: Data, sampleRate: UInt32) -> Data {
        let dataSize = UInt32(pcm16.count)
        var out = Data(capacity: 44 + pcm16.count)
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        out.append(contentsOf: "RIFF".utf8)
        le32(36 + dataSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        le32(16)
        le16(1)
        le16(1)
        le32(sampleRate)
        le32(sampleRate * 2)
        le16(2)
        le16(16)
        out.append(contentsOf: "data".utf8)
        le32(dataSize)
        out.append(pcm16)
        return out
    }

    // MARK: - OpenAI-Compatible ASR & macOS-Parity LLM Cleanup

    private enum PipelineError: LocalizedError {
        case unavailable
        case badEndpoint
        case httpStatus(Int, String)
        case emptyTranscript

        var errorDescription: String? {
            switch self {
            case .unavailable: return "In-keyboard capture is not configured."
            case .badEndpoint: return "Invalid speech service endpoint."
            case .httpStatus(let code, let detail): return "Speech service error (\(code)): \(detail)"
            case .emptyTranscript: return "No speech was heard."
            }
        }
    }

    private static func transcribe(wav: Data, config: ExperimentalKeyboardMicConfig, apiKey: String) async throws -> String {
        guard let url = URL(string: config.speechEndpoint) else { throw PipelineError.badEndpoint }
        let boundary = "VoxtBoundary-\(UUID().uuidString)"
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\r\n".utf8)
            body.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8)
            body.append(contentsOf: "\(value)\r\n".utf8)
        }
        let model = config.speechModel.isEmpty ? "gpt-4o-mini-transcribe" : config.speechModel
        addField("model", model)
        addField("response_format", "json")
        if let lang = config.speechLanguage, !lang.isEmpty {
            let iso = lang.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lang
            if iso.count == 2 {
                addField("language", iso.lowercased())
            }
        }
        var promptParts: [String] = []
        if config.speechLanguage == nil || config.speechLanguage?.isEmpty == true {
            let mainLabel = config.mainLanguage.lowercased().hasPrefix("zh") ? "简体中文" : "English"
            promptParts.append("Spoken languages: \(mainLabel), English.")
        }
        if !config.dictionaryTerms.isEmpty {
            promptParts.append(config.dictionaryTerms.joined(separator: ", "))
        }
        if !promptParts.isEmpty {
            let prompt = promptParts.joined(separator: " ").prefix(600)
            addField("prompt", String(prompt))
        }
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(wav)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body

        let (data, response) = try await performRequestWithRetry(req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data.prefix(160), encoding: .utf8) ?? ""
            throw PipelineError.httpStatus(status, msg)
        }
        struct ASRReply: Decodable { var text: String? }
        let decoded = try JSONDecoder().decode(ASRReply.self, from: data)
        let text = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { throw PipelineError.emptyTranscript }
        return text
    }

    private static func maybeProcessLLM(
        speech: String,
        feature: DictationFeature,
        config: ExperimentalKeyboardMicConfig,
        apiKey: String,
        predictionOverride: String? = nil,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async -> (text: String, status: String, model: String) {
        let shouldRun = (feature == .translate) || config.transcribeCleanup
        guard shouldRun else { return (speech, "cleanup_off", "none") }
        guard config.llmKeyOptional || !apiKey.isEmpty else { return (speech, "no_key", "none") }
        let base = config.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawModel = config.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = rawModel.isEmpty && config.llmPreset == "openai" ? "gpt-4.1-mini" : rawModel
        guard !base.isEmpty, !model.isEmpty else { return (speech, "no_config", model) }

        let systemPrompt = resolveSystemPrompt(speech: speech, feature: feature, config: config)
        let userContent = "<input>\n\(speech)\n</input>"
        // Predicted Outputs accelerates longer spans (>= 80 chars) but adds verification overhead
        // on short 1-sentence dictations.
        let prediction: String?
        if let override = predictionOverride, config.predictedOutputsEnabled {
            prediction = override
        } else if feature == .transcribe && config.predictedOutputsEnabled && speech.count >= 80 {
            prediction = "<output>\n\(speech)\n</output>"
        } else {
            prediction = nil
        }
        do {
            let raw: String
            if config.llmPreset.lowercased() == "anthropic" || base.lowercased().contains("anthropic.com") {
                raw = try await callAnthropic(baseURL: base, model: model, apiKey: apiKey, system: systemPrompt, user: userContent)
            } else {
                raw = try await callOpenAICompatible(
                    baseURL: base,
                    preset: config.llmPreset,
                    model: model,
                    apiKey: apiKey,
                    system: systemPrompt,
                    user: userContent,
                    prediction: prediction,
                    onDelta: onDelta
                )
            }
            let extracted = extractOutputTag(raw)
            guard !extracted.isEmpty else { return (speech, "empty_output", model) }
            return (extracted, "ok", model)
        } catch {
            return (speech, "err:\(error.localizedDescription.prefix(60))", model)
        }
    }

    /// Cleans only the new trailing segment of a long monologue when the earlier prefix
    /// has already been cleaned in the background while speaking.
    private static func maybeProcessTailLLM(
        cleanedPrefix: String,
        rawTail: String,
        config: ExperimentalKeyboardMicConfig,
        apiKey: String,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async -> (text: String, status: String, model: String) {
        guard config.transcribeCleanup else { return (rawTail, "cleanup_off", "none") }
        guard config.llmKeyOptional || !apiKey.isEmpty else { return (rawTail, "no_key", "none") }
        let base = config.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawModel = config.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = rawModel.isEmpty && config.llmPreset == "openai" ? "gpt-4.1-mini" : rawModel
        guard !base.isEmpty, !model.isEmpty else { return (rawTail, "no_config", model) }

        let basePrompt = resolveSystemPrompt(speech: rawTail, feature: .transcribe, config: config)
        let contextWindow = String(cleanedPrefix.suffix(140))
        let continuationHint = """

        Continuation mode: <previous_context> has ALREADY been cleaned and written before this segment. Do NOT repeat <previous_context>. Clean ONLY the new speech inside <input>...</input> so it continues naturally (matching tone, punctuation, and paragraphing) and put ONLY the cleaned continuation inside <output>...</output>.
        """
        let userContent = "<previous_context>\n\(contextWindow)\n</previous_context>\n<input>\n\(rawTail)\n</input>"
        do {
            let raw: String
            if config.llmPreset.lowercased() == "anthropic" || base.lowercased().contains("anthropic.com") {
                raw = try await callAnthropic(baseURL: base, model: model, apiKey: apiKey, system: basePrompt + continuationHint, user: userContent)
            } else {
                raw = try await callOpenAICompatible(
                    baseURL: base,
                    preset: config.llmPreset,
                    model: model,
                    apiKey: apiKey,
                    system: basePrompt + continuationHint,
                    user: userContent,
                    prediction: nil,
                    onDelta: onDelta
                )
            }
            let extracted = extractOutputTag(raw)
            guard !extracted.isEmpty else { return (rawTail, "empty_output", model) }
            return (extracted, "ok", model)
        } catch {
            return (rawTail, "err:\(error.localizedDescription.prefix(60))", model)
        }
    }

    /// Prefers the exact Go `internal/compose` system prompts synced from the main app
    /// (100% identical to desktop/Route A with zero drift); falls back to built-in rules
    /// only if the app has not yet written synced templates.
    private static func resolveSystemPrompt(
        speech: String,
        feature: DictationFeature,
        config: ExperimentalKeyboardMicConfig
    ) -> String {
        let useZH = isPredominantlyChinese(speech) || config.mainLanguage.lowercased().hasPrefix("zh")
        if feature == .translate {
            let synced = useZH ? config.translateSystemPromptZH : config.translateSystemPromptEN
            if !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return synced
            }
        } else {
            let synced = useZH ? config.transcribeSystemPromptZH : config.transcribeSystemPromptEN
            if !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return synced
            }
        }
        return buildMacOSParityPrompt(speech: speech, feature: feature, config: config)
    }

    /// Mirrors Voxt macOS `internal/compose/templates/{zh-Hans,en}` cleanup & structure rules
    /// so WebKit direct mode fixes homophones, recognition errors, fillers, self-corrections,
    /// CJK-Latin spacing, numbers, and natural paragraphing identically to desktop/Route A.
    private static func buildMacOSParityPrompt(
        speech: String,
        feature: DictationFeature,
        config: ExperimentalKeyboardMicConfig
    ) -> String {
        let isChinese = containsCJK(speech) || config.mainLanguage.lowercased().hasPrefix("zh")

        var sections: [String] = []
        if feature == .translate {
            if !config.translatePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sections.append(config.translatePrompt)
            } else {
                sections.append(
                    """
                    You are a voice dictation cleaner and native translator. Clean up the spoken dictation first (remove fillers, repetitions, self-corrections, fix clear recognition errors), then translate the intended meaning idiomatically into natural \(config.translateTargetLanguage).
                    Do NOT translate literally or mirror the source sentence structure; reorder clauses and use natural native phrasing while preserving the speaker's intent, tone, and technical/product terms.
                    Output ONLY the final translated text between <output> and </output> with nothing outside those tags.
                    """
                )
            }
        } else {
            if isChinese {
                sections.append(
                    """
                    你是语音输入应用的听写整理器。用户说了一段话，语音识别把听到的内容记了下来，你输出的文字会插入到用户正在输入的位置。

                    基础清理：
                    - 保留说话者的原意、语气和真实用词：不翻译、不总结、不扩写、不解释，不写成公文或 AI 腔。
                    - 删除语气词、停顿和边想边说的话（“嗯、呃、啊、哎、诶、哦、那个、就是、就是说、然后、我想想、怎么说呢”）、说了一半又重来的词和结巴；这些词在句子里有实际意思时才保留。
                    - 重复说的词或短语只保留一次。
                    - 自我修正：说话者否定或改口时（“明天，不对，后天”），只保留最后确认的内容，连同改口词一起删掉。
                    - 理顺口语里的倒装、语序缠绕、缺字和残句，改成自然通顺、可以直接发出去的书面句子。
                    - 根据上下文修正明显的语音识别错误、同音错字、标点、大小写和空格，中文和英文单词相连处加一个空格。
                    - 数字一律用阿拉伯数字：数量、金额、日期、时间、百分比、单位和电话号码。
                    - 人名、产品名、技术术语、命令、代码、文件路径、URL、邮箱和数字原样保留。
                    - 用说话时的语言输出：说中文输出中文，说英文输出英文，中英混说保留混合；不要翻译。
                    """
                )
                if config.transcribeStructure {
                    sections.append(
                        """
                        结构整理：
                        - 只有说话者明确列举步骤或并列的几项时，才整理成列表：有先后顺序用编号列表，没有顺序用“-”列表。
                        - 说话较长、出现话题转换或“首先/另外/还有/顺便说一下”等转折时，主动用空行（两道换行）自然分段，让长消息一眼易读；短句保持为一段。
                        - 不要添加标题、总结或没有说过的内容。
                        """
                    )
                }
                if !config.transcribePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sections.append("用户自定义规则：\n\(config.transcribePrompt)")
                }
                sections.append("输出：最终文本放在 <output> 和 </output> 之间，标签之外不写任何内容。")
            } else {
                sections.append(
                    """
                    You clean up dictation for a voice input app. The user spoke, a speech recognizer wrote down what it heard, and your text is inserted where the user is typing.

                    Basic cleanup:
                    - Keep what the speaker meant, in their words: do not translate, summarize, expand, explain or change the style.
                    - Remove fillers, hesitations and false starts ("um", "uh", "er", "you know", "I mean", "like"), keeping words only where they carry real meaning.
                    - Collapse repeated words or phrases and resolve self-corrections (keep only the final intended version).
                    - Fix clear speech recognition errors, homophones, grammar slips, punctuation, capitalization, and spacing (including a space between CJK and Latin text).
                    - Write numbers in digits (counts, money, dates, times, percentages, units).
                    - Keep names, product names, technical terms, commands, code, file paths, URLs, and emails exact.
                    - Write in the language spoken; preserve code-switching as spoken.
                    """
                )
                if config.transcribeStructure {
                    sections.append(
                        """
                        Structure:
                        - Only when the speaker clearly lists steps or items, format as a numbered or "-" list.
                        - Break longer dictation into natural paragraphs where the topic shifts; keep short single thoughts as one paragraph.
                        - Do not add headings, summaries, or anything not said.
                        """
                    )
                }
                if !config.transcribePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sections.append("Custom rules:\n\(config.transcribePrompt)")
                }
                sections.append("Output: return ONLY the final text between <output> and </output>, with nothing outside those tags.")
            }
        }

        if !config.dictionaryTerms.isEmpty {
            sections.append("Preferred terms & spellings:\n" + config.dictionaryTerms.joined(separator: ", "))
        }
        if !config.dictionaryNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("User notes:\n" + config.dictionaryNotes)
        }
        return sections.joined(separator: "\n\n")
    }

    private static func applyDictionaryAliases(_ text: String, entries: [DictionaryAliasEntry]) -> String {
        guard !entries.isEmpty, !text.isEmpty else { return text }
        var result = text
        let pairs: [(alias: String, term: String)] = entries
            .flatMap { entry in entry.aliases.map { (alias: $0, term: entry.term) } }
            .filter { !$0.alias.isEmpty && !$0.term.isEmpty }
            .sorted { $0.alias.count > $1.alias.count }
        for pair in pairs {
            result = result.replacingOccurrences(of: pair.alias, with: pair.term, options: [.caseInsensitive])
        }
        return result
    }

    private static func isPredominantlyChinese(_ text: String) -> Bool {
        var han = 0
        var letters = 0
        for scalar in text.unicodeScalars {
            // Exclude Japanese Hiragana/Katakana so Japanese Kanji never triggers zh-Hans prompt.
            if (0x3040...0x30FF).contains(scalar.value) {
                return false
            }
            if (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) {
                han += 1
                letters += 1
            } else if CharacterSet.letters.contains(scalar) {
                letters += 1
            }
        }
        return han >= 4 && han * 10 >= letters * 3
    }

    private static func containsCJK(_ text: String) -> Bool {
        isPredominantlyChinese(text)
    }

    private static func supportsPredictedOutputs(preset: String, baseURL: String, model: String) -> Bool {
        guard preset.lowercased() == "openai" || baseURL.lowercased().contains("api.openai.com") else {
            return false
        }
        let m = model.lowercased()
        return m == "gpt-4.1-mini" || m == "gpt-4.1" || m == "gpt-4.1-nano" || m == "gpt-4o" || m == "gpt-4o-mini"
    }

    private static func extractOutputTag(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = trimmed.range(of: "<output>"),
           let end = trimmed.range(of: "</output>", range: start.upperBound..<trimmed.endIndex) {
            return String(trimmed[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
            .replacingOccurrences(of: "<output>", with: "")
            .replacingOccurrences(of: "</output>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isReasoningModel(_ model: String) -> Bool {
        let m = model.lowercased()
        return m.hasPrefix("gpt-5") || m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4")
    }

    private struct OpenAIChatRequest: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        struct Prediction: Encodable {
            let type: String
            let content: String
        }
        let model: String
        let messages: [Message]
        var temperature: Decimal?
        var max_tokens: Int?
        var max_completion_tokens: Int?
        var reasoning_effort: String?
        var prediction: Prediction?
        var stream: Bool?
    }

    private static func callOpenAICompatible(
        baseURL: String,
        preset: String,
        model: String,
        apiKey: String,
        system: String,
        user: String,
        prediction: String?,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let endpoint = trimmed.hasSuffix("/chat/completions") ? trimmed : "\(trimmed)/chat/completions"
        guard let url = URL(string: endpoint) else { throw PipelineError.badEndpoint }
        var body = OpenAIChatRequest(
            model: model,
            messages: [
                .init(role: "system", content: system),
                .init(role: "user", content: user),
            ]
        )
        let usingPrediction = !isReasoningModel(model) && prediction != nil && supportsPredictedOutputs(preset: preset, baseURL: baseURL, model: model)
        let usingStream = onDelta != nil
        if isReasoningModel(model) {
            // Reasoning models reject `temperature` and waste seconds on default thinking tokens.
            body.reasoning_effort = "minimal"
            body.max_completion_tokens = 2048
        } else if usingPrediction, let prediction {
            // OpenAI Predicted Outputs accelerates speculative decoding 2x-4x on matching dictation spans.
            // OpenAI API rejects max_tokens / max_completion_tokens when `prediction` is attached.
            body.temperature = Decimal(sign: .plus, exponent: -1, significand: 1) // exact 0.1
            body.prediction = .init(type: "content", content: prediction)
        } else {
            body.temperature = Decimal(sign: .plus, exponent: -1, significand: 1) // exact 0.1
            body.max_tokens = 2048
        }
        if usingStream {
            body.stream = true
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONEncoder().encode(body)

        if usingStream, let onDelta {
            do {
                let (bytes, response) = try await ephemeralSession.bytes(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if usingPrediction && (status == 400 || status == 422) {
                    return try await callOpenAICompatible(
                        baseURL: baseURL,
                        preset: preset,
                        model: model,
                        apiKey: apiKey,
                        system: system,
                        user: user,
                        prediction: nil,
                        onDelta: onDelta
                    )
                }
                guard (200..<300).contains(status) else {
                    throw PipelineError.httpStatus(status, "stream_status")
                }
                struct StreamChunk: Decodable {
                    struct Choice: Decodable {
                        struct Delta: Decodable { var content: String? }
                        var delta: Delta?
                    }
                    var choices: [Choice]?
                }
                var full = ""
                var lastPreview = ""
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmedLine.hasPrefix("data:") else { continue }
                    let payload = trimmedLine.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { break }
                    guard let jsonData = payload.data(using: .utf8),
                          let chunk = try? JSONDecoder().decode(StreamChunk.self, from: jsonData),
                          let delta = chunk.choices?.first?.delta?.content,
                          !delta.isEmpty else {
                        continue
                    }
                    full += delta
                    let preview = stripLiveOutputTags(full)
                    if !preview.isEmpty && preview != lastPreview {
                        lastPreview = preview
                        onDelta(preview)
                    }
                }
                if !full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return full
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Seamless fallback to standard non-streaming POST if a proxy/network drops SSE.
                return try await callOpenAICompatible(
                    baseURL: baseURL,
                    preset: preset,
                    model: model,
                    apiKey: apiKey,
                    system: system,
                    user: user,
                    prediction: nil,
                    onDelta: nil
                )
            }
        }

        let (data, response) = try await performRequestWithRetry(req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if usingPrediction && (status == 400 || status == 422) {
            // If a proxy or model rejects `prediction`, immediately retry once without it
            // so automatic cleanup/correction never silently degrades to raw ASR.
            return try await callOpenAICompatible(
                baseURL: baseURL,
                preset: preset,
                model: model,
                apiKey: apiKey,
                system: system,
                user: user,
                prediction: nil,
                onDelta: nil
            )
        }
        guard (200..<300).contains(status) else {
            let msg = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw PipelineError.httpStatus(status, msg)
        }
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { var content: String? }
                var message: Message?
            }
            var choices: [Choice]?
        }
        let decoded = try JSONDecoder().decode(Reply.self, from: data)
        return decoded.choices?.first?.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func stripLiveOutputTags(_ raw: String) -> String {
        var s = raw
        if let start = s.range(of: "<output>") {
            s = String(s[start.upperBound...])
        } else if s.hasPrefix("<") && s.count < 9 {
            return ""
        }
        if let end = s.range(of: "</output>") {
            s = String(s[..<end.lowerBound])
        } else if let partialClose = s.range(of: "</", options: .backwards) {
            let tail = String(s[partialClose.lowerBound...])
            if "</output>".hasPrefix(tail) {
                s = String(s[..<partialClose.lowerBound])
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func callAnthropic(baseURL: String, model: String, apiKey: String, system: String, user: String) async throws -> String {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let endpoint = trimmed.hasSuffix("/messages") ? trimmed : "\(trimmed)/messages"
        guard let url = URL(string: endpoint) else { throw PipelineError.badEndpoint }
        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "system": system,
            "messages": [["role": "user", "content": user]],
        ]
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await performRequestWithRetry(req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw PipelineError.httpStatus(status, msg)
        }
        struct Reply: Decodable {
            struct Block: Decodable { var text: String? }
            var content: [Block]?
        }
        let decoded = try JSONDecoder().decode(Reply.self, from: data)
        return decoded.content?.compactMap(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

/// Chained incremental speculative cleaner:
/// - Cleans completed ASR turns sequentially in small ~20–60 char deltas while the user
///   is still speaking (O(delta) per turn instead of re-cleaning all 1..N turns from scratch).
/// - By Stop, turns 1..(N-1) are already cleaned and settled in RAM, so `resolveOrPrefix`
///   only cleans the tiny remaining tail (~500–700 ms) — or returns instantaneously (`0 ms`)
///   when the final transcript matches `settledRaw`.
private final class KeyboardSpeculativeCleaner: @unchecked Sendable {
    typealias Outcome = (text: String, status: String, model: String)

    enum ResolveResult {
        case exact(Outcome)
        case prefix(cleanedPrefix: String, rawTail: String, model: String)
        case none
    }

    private struct WorkFns {
        let cleanFull: @Sendable (String) async -> Outcome
        let cleanTail: @Sendable (String, String) async -> Outcome
        let joinCleaned: @Sendable (String, String) -> String
        let hasRetractionCue: @Sendable (String) -> Bool
    }

    private static let latinFillers: Set<String> = [
        "um", "umm", "uh", "uhh", "er", "erm", "ah", "ahh", "oh", "hm", "hmm", "mhm", "mm",
    ]
    private static let cjkFillers: Set<Character> = [
        "嗯", "呃", "啊", "哎", "诶", "哦",
    ]

    private let lock = NSLock()
    private var settledRaw: String = ""
    private var settledCleaned: String = ""
    private var settledModel: String = ""
    private var inFlightTarget: String?
    private var inFlightTask: Task<Void, Never>?
    private var queuedTarget: String?
    private var workFns: WorkFns?
    private var cancelled = false

    func enqueue(
        targetRaw: String,
        cleanFull: @escaping @Sendable (String) async -> Outcome,
        cleanTail: @escaping @Sendable (String, String) async -> Outcome,
        joinCleaned: @escaping @Sendable (String, String) -> String,
        hasRetractionCue: @escaping @Sendable (String) -> Bool
    ) {
        let trimmed = targetRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock {
            guard !cancelled else { return }
            workFns = WorkFns(
                cleanFull: cleanFull,
                cleanTail: cleanTail,
                joinCleaned: joinCleaned,
                hasRetractionCue: hasRetractionCue
            )
            // Ignore duplicates or shorter revisions of what is already settled/in-flight.
            if Self.canReuse(guessed: settledRaw, final: trimmed) { return }
            if let cur = inFlightTarget, Self.canReuse(guessed: cur, final: trimmed) { return }
            queuedTarget = trimmed
            if inFlightTask == nil {
                startNextLocked()
            }
        }
    }

    private func startNextLocked() {
        guard !cancelled, let target = queuedTarget, let fns = workFns else { return }
        queuedTarget = nil

        let baseRaw = settledRaw
        let baseCleaned = settledCleaned

        // Decide whether to clean a small incremental delta or an initial chunk.
        let isIncremental = !baseRaw.isEmpty && !baseCleaned.isEmpty && target.hasPrefix(baseRaw)
        let delta: String
        if isIncremental {
            delta = String(target.dropFirst(baseRaw.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if delta.isEmpty || fns.hasRetractionCue(delta) {
                // Keep settled prefix intact; Stop will handle retraction with full context.
                return
            }
        } else {
            delta = target
        }

        inFlightTarget = target
        inFlightTask = Task<Void, Never> { [weak self] in
            let res: Outcome
            if isIncremental {
                res = await fns.cleanTail(baseCleaned, delta)
            } else {
                res = await fns.cleanFull(delta)
            }
            guard let self else { return }
            self.lock.withLock {
                defer {
                    self.inFlightTarget = nil
                    self.inFlightTask = nil
                    if !self.cancelled, self.queuedTarget != nil {
                        self.startNextLocked()
                    }
                }
                guard !self.cancelled, !Task.isCancelled, res.status == "ok", !res.text.isEmpty else { return }
                if isIncremental && self.settledRaw == baseRaw {
                    self.settledRaw = target
                    self.settledCleaned = fns.joinCleaned(baseCleaned, res.text)
                    self.settledModel = res.model
                } else if !isIncremental && self.settledRaw.isEmpty {
                    self.settledRaw = target
                    self.settledCleaned = res.text
                    self.settledModel = res.model
                }
            }
        }
    }

    func resolveOrPrefix(finalText: String) async -> ResolveResult {
        let trimmedFinal = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingToWait: Task<Void, Never>? = lock.withLock {
            // Stop starting any further queued background chunks.
            queuedTarget = nil
            if let task = inFlightTask, let target = inFlightTarget {
                if Self.canReuse(guessed: target, final: trimmedFinal) || trimmedFinal.hasPrefix(target) {
                    return task
                }
                task.cancel()
            }
            return nil
        }
        // Wait at most for the single small in-flight delta (already running in background).
        if let pendingToWait {
            await pendingToWait.value
        }

        let (raw, cleaned, model): (String, String, String) = lock.withLock {
            cancelled = true
            inFlightTask?.cancel()
            inFlightTask = nil
            inFlightTarget = nil
            queuedTarget = nil
            return (settledRaw, settledCleaned, settledModel)
        }

        guard !cleaned.isEmpty, !raw.isEmpty else { return .none }
        if Self.canReuse(guessed: raw, final: trimmedFinal) {
            return .exact((text: cleaned, status: "ok", model: model))
        }
        if raw.count >= 20 && trimmedFinal.hasPrefix(raw) {
            let tail = String(trimmedFinal.dropFirst(raw.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if tail.isEmpty {
                return .exact((text: cleaned, status: "ok", model: model))
            }
            return .prefix(cleanedPrefix: cleaned, rawTail: tail, model: model)
        }
        return .none
    }

    func cancelAll() {
        let task: Task<Void, Never>? = lock.withLock {
            cancelled = true
            queuedTarget = nil
            inFlightTarget = nil
            let t = inFlightTask
            inFlightTask = nil
            return t
        }
        task?.cancel()
    }

    private static func canReuse(guessed: String, final: String) -> Bool {
        let a = normalize(guessed)
        let b = normalize(final)
        return !a.isEmpty && a == b
    }

    private static func normalize(_ text: String) -> String {
        var tokens: [String] = []
        var latinRun = ""
        func flushLatin() {
            guard !latinRun.isEmpty else { return }
            if !latinFillers.contains(latinRun) { tokens.append(latinRun) }
            latinRun.removeAll(keepingCapacity: true)
        }
        let chars = Array(text.lowercased())
        for (idx, ch) in chars.enumerated() {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                latinRun.append(ch)
                continue
            }
            flushLatin()
            if ch.isWhitespace || ch.isPunctuation || ch.isSymbol { continue }
            if cjkFillers.contains(ch) {
                let prevBoundary = idx == 0 || chars[idx - 1].isWhitespace || chars[idx - 1].isPunctuation
                let nextBoundary = idx + 1 == chars.count || chars[idx + 1].isWhitespace || chars[idx + 1].isPunctuation
                if prevBoundary || nextBoundary { continue }
            }
            tokens.append(String(ch))
        }
        flushLatin()
        return tokens.joined()
    }
}
