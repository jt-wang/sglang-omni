import Foundation
import VoxtBridge

/// Isolated pure-Swift OpenAI Realtime Transcription WebSocket streamer for the
/// experimental in-keyboard capture path.
///
/// Streams 250 ms PCM16 chunks live while the user speaks so `server_vad` commits
/// and transcribes earlier clauses before Stop, feeds live partials + Speculative
/// HeadStart, and falls back cleanly to lossless batch WAV transcription if the
/// WebSocket is unavailable, errors, or times out.
final class KeyboardRealtimeStreamer: @unchecked Sendable {
    struct FinishOutcome: Sendable {
        let text: String?
        let wsConnectMs: Int
        let completedTurns: Int
        let fallbackReason: String?
    }

    private static let inputSampleRate = 16_000
    private static let realtimeSampleRate = 24_000
    private static let bytesPerSecond24k = realtimeSampleRate * 2 // 48,000 B/s
    private static let commitMinPCMBytes = bytesPerSecond24k / 10 // 100 ms @ 24 kHz mono PCM16
    /// Proactive soft-commit thresholds so continuous 30s–120s monologues without long
    /// pauses still stream incrementally every ~6.5–11s instead of buffering until Stop.
    private static let softCommitDipMinBytes = (bytesPerSecond24k * 65) / 10 // 6.5 s
    private static let softCommitHardMaxBytes = bytesPerSecond24k * 11 // 11.0 s
    private static let finishTimeoutNs: UInt64 = 3_500_000_000 // 3.5 s ceiling before seamless batch fallback

    private let url: URL
    private let apiKey: String
    private let model: String
    private let language: String?
    private let prompt: String?
    private let onPartial: @Sendable (String, Bool) -> Void

    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var startedAt = ContinuousClock.now
    private var wsConnectMs = -1
    private var ready = false
    private var closed = false
    private var failedReason: String?

    // Pending 16 kHz PCM16 chunks captured before WebSocket session.update finished.
    private var pendingChunks: [Data] = []
    private var uncommittedPCMBytes = 0
    private var softCommitInFlight = false

    // Live causal gain tracker (lifts quiet -45 dBFS WebKit mic safely without boosting noise).
    private var floorEstimateDB: Double = -62.0
    private var speechEstimateDB: Double = -32.0
    private var currentGainDB: Double = 12.0

    // Server VAD / commit item tracking (ordered, commit-race safe).
    private var itemOrder: [String] = []
    private var seenItems: Set<String> = []
    private var completed: [String: String] = [:]
    private var deltas: [String: String] = [:]
    private var finishing = false
    private var commitPending = false
    private var awaitingItemID: String?
    private var finishContinuation: CheckedContinuation<FinishOutcome, Never>?
    private var finishTimeoutTask: Task<Void, Never>?

    static func supports(config: ExperimentalKeyboardMicConfig, apiKey: String) -> Bool {
        guard config.liveStreamingEnabled,
              !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let endpoint = URL(string: config.speechEndpoint),
              endpoint.host?.lowercased() == "api.openai.com" else {
            return false
        }
        let model = config.speechModel.isEmpty ? "gpt-4o-mini-transcribe" : config.speechModel
        switch model {
        case "gpt-4o-mini-transcribe", "gpt-4o-transcribe", "whisper-1":
            return true
        default:
            return false
        }
    }

    init?(
        config: ExperimentalKeyboardMicConfig,
        apiKey: String,
        onPartial: @escaping @Sendable (String, Bool) -> Void
    ) {
        guard Self.supports(config: config, apiKey: apiKey),
              let endpoint = URL(string: config.speechEndpoint),
              var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.scheme = (comps.scheme?.lowercased() == "http") ? "ws" : "wss"
        comps.path = "/v1/realtime"
        comps.query = "intent=transcription"
        guard let wsURL = comps.url else { return nil }

        self.url = wsURL
        self.apiKey = apiKey
        self.model = config.speechModel.isEmpty ? "gpt-4o-mini-transcribe" : config.speechModel
        if let lang = config.speechLanguage, !lang.isEmpty {
            let iso = lang.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lang
            self.language = iso.count == 2 ? iso.lowercased() : nil
        } else {
            self.language = nil
        }
        var promptParts: [String] = []
        if self.language == nil {
            let mainLabel = config.mainLanguage.lowercased().hasPrefix("zh") ? "简体中文" : "English"
            promptParts.append("Spoken languages: \(mainLabel), English.")
        }
        if !config.dictionaryTerms.isEmpty {
            promptParts.append(config.dictionaryTerms.joined(separator: ", "))
        }
        self.prompt = promptParts.isEmpty ? nil : String(promptParts.joined(separator: " ").prefix(600))
        self.onPartial = onPartial
    }

    var latestText: String {
        lock.withLock { joinedLocked() }
    }

    func start() {
        lock.withLock {
            guard !closed, task == nil else { return }
            startedAt = ContinuousClock.now
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            let ws = URLSession.shared.webSocketTask(with: req)
            task = ws
            ws.resume()
            sendSessionUpdate(ws)
            receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.receiveLoop(ws)
            }
        }
    }

    func append(pcm16: Data) {
        guard pcm16.count >= 2 else { return }
        let toSend: (URLSessionWebSocketTask, [Data])? = lock.withLock {
            guard !closed, failedReason == nil else { return nil }
            if !ready || task == nil {
                pendingChunks.append(pcm16)
                return nil
            }
            return (task!, [pcm16])
        }
        if let (ws, chunks) = toSend {
            for c in chunks {
                sendPCMChunk(ws: ws, pcm16: c)
            }
        }
    }

    func finish(trailingPCM: Data) async -> FinishOutcome {
        if !trailingPCM.isEmpty {
            append(pcm16: trailingPCM)
        }
        // Give a briefly-in-flight handshake up to 250 ms to flush if already connecting.
        if lock.withLock({ !ready && !closed && failedReason == nil }) {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        return await withCheckedContinuation { continuation in
            let action: FinishAction = lock.withLock {
                if closed {
                    let text = joinedLocked()
                    return .resolve(FinishOutcome(
                        text: text.isEmpty ? nil : text,
                        wsConnectMs: wsConnectMs,
                        completedTurns: completed.count,
                        fallbackReason: text.isEmpty ? (failedReason ?? "closed") : nil
                    ))
                }
                if let reason = failedReason {
                    let text = joinedLocked()
                    return .resolve(FinishOutcome(
                        text: text.isEmpty ? nil : text,
                        wsConnectMs: wsConnectMs,
                        completedTurns: completed.count,
                        fallbackReason: text.isEmpty ? reason : nil
                    ))
                }
                guard ready, let ws = task else {
                    return .resolve(FinishOutcome(
                        text: nil,
                        wsConnectMs: wsConnectMs,
                        completedTurns: completed.count,
                        fallbackReason: "not_ready"
                    ))
                }
                finishing = true
                let needCommit = uncommittedPCMBytes >= Self.commitMinPCMBytes
                let hasText = !joinedLocked().isEmpty
                let allDone = allItemsCompletedLocked()
                if !needCommit && hasText && allDone {
                    let text = joinedLocked()
                    return .resolve(FinishOutcome(
                        text: text,
                        wsConnectMs: wsConnectMs,
                        completedTurns: completed.count,
                        fallbackReason: nil
                    ))
                }
                if !needCommit && !hasText && itemOrder.isEmpty {
                    return .resolve(FinishOutcome(
                        text: nil,
                        wsConnectMs: wsConnectMs,
                        completedTurns: 0,
                        fallbackReason: "no_audio_sent"
                    ))
                }
                if needCommit {
                    commitPending = true
                }
                finishContinuation = continuation
                return .wait(ws: ws, sendCommit: needCommit)
            }

            switch action {
            case .resolve(let outcome):
                closeInternal(reason: "finish_immediate")
                continuation.resume(returning: outcome)
            case .wait(let ws, let sendCommit):
                if sendCommit {
                    ws.send(.string("{\"type\":\"input_audio_buffer.commit\"}")) { [weak self] err in
                        if let err {
                            self?.completeFinishIfWaiting(fallbackReason: "commit_send:\(err.localizedDescription)")
                        }
                    }
                }
                let timeout = Task.detached { [weak self] in
                    try? await Task.sleep(nanoseconds: Self.finishTimeoutNs)
                    guard !Task.isCancelled else { return }
                    self?.completeFinishIfWaiting(fallbackReason: "finish_timeout")
                }
                lock.withLock { finishTimeoutTask = timeout }
            }
        }
    }

    func cancel() {
        completeFinishIfWaiting(fallbackReason: "cancelled")
        closeInternal(reason: "cancel")
    }

    // MARK: - Internals

    private enum FinishAction {
        case resolve(FinishOutcome)
        case wait(ws: URLSessionWebSocketTask, sendCommit: Bool)
    }

    private struct SessionUpdateMessage: Encodable {
        struct Session: Encodable {
            struct Audio: Encodable {
                struct Input: Encodable {
                    struct Format: Encodable {
                        let type: String
                        let rate: Int
                    }
                    struct NoiseReduction: Encodable {
                        let type: String
                    }
                    struct Transcription: Encodable {
                        let model: String
                        let language: String?
                        let prompt: String?
                    }
                    struct TurnDetection: Encodable {
                        let type: String
                        let threshold: Decimal
                        let prefix_padding_ms: Int
                        let silence_duration_ms: Int
                    }
                    let format: Format
                    let noise_reduction: NoiseReduction
                    let transcription: Transcription
                    let turn_detection: TurnDetection
                }
                let input: Input
            }
            let type: String
            let audio: Audio
        }
        let type: String
        let session: Session
    }

    private func sendSessionUpdate(_ ws: URLSessionWebSocketTask) {
        // Use a typed Encodable payload with Decimal(0.45) + JSONEncoder so iOS
        // Foundation emits exact "0.45" rather than NSJSONSerialization's 17-digit
        // Double expansion (0.45000000000000001), which OpenAI Realtime rejects.
        let message = SessionUpdateMessage(
            type: "session.update",
            session: .init(
                type: "transcription",
                audio: .init(
                    input: .init(
                        format: .init(type: "audio/pcm", rate: Self.realtimeSampleRate),
                        noise_reduction: .init(type: "near_field"),
                        transcription: .init(model: model, language: language, prompt: prompt),
                        turn_detection: .init(
                            type: "server_vad",
                            threshold: Decimal(sign: .plus, exponent: -2, significand: 45),
                            prefix_padding_ms: 200,
                            silence_duration_ms: 250
                        )
                    )
                )
            )
        )
        guard let data = try? JSONEncoder().encode(message),
              let json = String(data: data, encoding: .utf8) else {
            markFailed("marshal_init")
            return
        }
        ws.send(.string(json)) { [weak self] err in
            guard let self else { return }
            if let err {
                self.markFailed("init_send:\(err.localizedDescription)")
                return
            }
            let backlog: [Data] = self.lock.withLock {
                guard !self.closed else { return [] }
                self.ready = true
                self.wsConnectMs = Self.elapsedMs(since: self.startedAt)
                let q = self.pendingChunks
                self.pendingChunks.removeAll(keepingCapacity: false)
                return q
            }
            for chunk in backlog {
                self.sendPCMChunk(ws: ws, pcm16: chunk)
            }
        }
    }

    /// Finalized transcript assembled strictly from completed turns (safe for
    /// background incremental cleanup while the user keeps speaking).
    var completedText: String {
        lock.withLock {
            itemOrder.compactMap { id -> String? in
                guard let done = completed[id], !done.isEmpty else { return nil }
                return done
            }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func sendPCMChunk(ws: URLSessionWebSocketTask, pcm16: Data) {
        let (boostedAndResampled, chunkRMSDB): (Data, Double) = lock.withLock {
            let (gained, rmsDB) = applyCausalGainLocked(pcm16)
            return (Self.resample16kTo24k(gained), rmsDB)
        }
        guard !boostedAndResampled.isEmpty else { return }
        let b64 = boostedAndResampled.base64EncodedString()
        let msg = "{\"type\":\"input_audio_buffer.append\",\"audio\":\"\(b64)\"}"
        let shouldSoftCommit: Bool = lock.withLock {
            uncommittedPCMBytes += boostedAndResampled.count
            guard !finishing, !softCommitInFlight else { return false }
            let isDip = chunkRMSDB <= floorEstimateDB + 6.0 || chunkRMSDB <= speechEstimateDB - 10.0
            if (uncommittedPCMBytes >= Self.softCommitDipMinBytes && isDip)
                || uncommittedPCMBytes >= Self.softCommitHardMaxBytes {
                softCommitInFlight = true
                uncommittedPCMBytes = 0
                return true
            }
            return false
        }
        ws.send(.string(msg)) { [weak self] err in
            if let err {
                self?.markFailed("append_send:\(err.localizedDescription)")
            }
        }
        if shouldSoftCommit {
            ws.send(.string("{\"type\":\"input_audio_buffer.commit\"}")) { [weak self] err in
                if err != nil {
                    self?.lock.withLock { self?.softCommitInFlight = false }
                }
            }
        }
    }

    /// Gently normalizes quiet iPhone WebKit captures (-45 dBFS) toward -24 dBFS so
    /// OpenAI `server_vad` detects soft speech reliably while never boosting loud noise
    /// floors (>= -40 dBFS) or clipping peaks (-3 dBFS ceiling).
    private func applyCausalGainLocked(_ pcm16: Data) -> (Data, Double) {
        let count = pcm16.count / 2
        guard count > 0 else { return (pcm16, -100.0) }
        var sumSq = 0.0
        var maxAbs = 0.0
        pcm16.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let v = Double(Int16(littleEndian: ptr[i])) / 32768.0
                sumSq += v * v
                let a = abs(v)
                if a > maxAbs { maxAbs = a }
            }
        }
        guard maxAbs > 1e-6 else { return (pcm16, -100.0) }
        let rmsDB = max(20.0 * log10(sqrt(sumSq / Double(count))), -100.0)
        let peakDB = 20.0 * log10(maxAbs)

        // Asymmetric floor tracker: drops fast on quiet pauses, rises very slowly on speech.
        if rmsDB < floorEstimateDB {
            floorEstimateDB = floorEstimateDB * 0.5 + rmsDB * 0.5
        } else {
            floorEstimateDB = floorEstimateDB * 0.96 + rmsDB * 0.04
        }
        if rmsDB > floorEstimateDB + 8.0 {
            speechEstimateDB = speechEstimateDB * 0.85 + rmsDB * 0.15
        }

        let targetGainDB: Double
        if floorEstimateDB >= -40.0 {
            targetGainDB = 0.0
        } else {
            let floorBudget = max(0.0, -38.0 - floorEstimateDB)
            let desired = max(0.0, -24.0 - rmsDB)
            targetGainDB = min(16.0, min(floorBudget, desired))
        }
        // Smooth gain slew so speech envelope stays natural for VAD.
        let alpha = targetGainDB < currentGainDB ? 0.5 : 0.25
        currentGainDB = currentGainDB * (1.0 - alpha) + targetGainDB * alpha

        // Instant peak ceiling protection (-3 dBFS) so loud syllables never clip.
        let peakBudget = max(0.0, -3.0 - peakDB)
        let appliedDB = min(currentGainDB, peakBudget)
        guard appliedDB >= 0.5 else { return (pcm16, rmsDB) }

        let linear = pow(10.0, appliedDB / 20.0)
        var out = Data(count: count * 2)
        pcm16.withUnsafeBytes { rawIn in
            out.withUnsafeMutableBytes { rawOut in
                let src = rawIn.bindMemory(to: Int16.self)
                let dst = rawOut.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let scaled = (Double(Int16(littleEndian: src[i])) * linear).rounded()
                    let clamped = max(-32768.0, min(32767.0, scaled))
                    dst[i] = Int16(clamped).littleEndian
                }
            }
        }
        return (out, rmsDB)
    }

    static func resample16kTo24k(_ pcm16: Data) -> Data {
        let nIn = pcm16.count / 2
        guard nIn > 0 else { return Data() }
        let nOut = (nIn * realtimeSampleRate) / inputSampleRate
        guard nOut > 0 else { return Data() }
        var out = Data(count: nOut * 2)
        let step = Double(inputSampleRate) / Double(realtimeSampleRate)
        pcm16.withUnsafeBytes { rawIn in
            out.withUnsafeMutableBytes { rawOut in
                let src = rawIn.bindMemory(to: Int16.self)
                let dst = rawOut.bindMemory(to: Int16.self)
                for i in 0..<nOut {
                    let pos = Double(i) * step
                    let idx = Int(pos)
                    let frac = pos - Double(idx)
                    let s0 = Double(Int16(littleEndian: src[idx]))
                    let s1 = (idx + 1 < nIn) ? Double(Int16(littleEndian: src[idx + 1])) : s0
                    let v = max(-32768.0, min(32767.0, (s0 + (s1 - s0) * frac).rounded()))
                    dst[i] = Int16(v).littleEndian
                }
            }
        }
        return out
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await ws.receive()
                let data: Data
                switch message {
                case .string(let s):
                    data = Data(s.utf8)
                case .data(let d):
                    data = d
                @unknown default:
                    continue
                }
                handleServerEvent(data)
            } catch {
                markFailed("recv:\(error.localizedDescription)")
                return
            }
        }
    }

    private struct ServerEvent: Decodable {
        struct ErrBody: Decodable {
            let code: String?
            let message: String?
        }
        let type: String
        let item_id: String?
        let delta: String?
        let transcript: String?
        let error: ErrBody?
    }

    private func handleServerEvent(_ data: Data) {
        guard let ev = try? JSONDecoder().decode(ServerEvent.self, from: data) else { return }
        switch ev.type {
        case "input_audio_buffer.committed":
            lock.withLock {
                uncommittedPCMBytes = 0
                softCommitInFlight = false
                if let id = ev.item_id, !id.isEmpty {
                    trackItemLocked(id)
                    if finishing {
                        commitPending = false
                        awaitingItemID = id
                    }
                }
            }

        case "conversation.item.input_audio_transcription.delta":
            guard let id = ev.item_id, !id.isEmpty, let delta = ev.delta else { return }
            let full: String = lock.withLock {
                trackItemLocked(id)
                deltas[id, default: ""] += delta
                return joinedLocked()
            }
            if !full.isEmpty {
                onPartial(full, false)
            }

        case "conversation.item.input_audio_transcription.completed":
            guard let id = ev.item_id, !id.isEmpty else { return }
            let transcript = (ev.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let (full, shouldFinish): (String, Bool) = lock.withLock {
                trackItemLocked(id)
                completed[id] = transcript
                let joined = joinedLocked()
                let done = finishing && !commitPending && allItemsCompletedLocked() && (awaitingItemID == nil || awaitingItemID == id)
                return (joined, done)
            }
            if !full.isEmpty {
                onPartial(full, true)
            }
            if shouldFinish {
                completeFinishIfWaiting(fallbackReason: nil)
            }

        case "error":
            let code = ev.error?.code ?? ""
            if code == "input_audio_buffer_commit_empty" {
                let canFinish: Bool = lock.withLock {
                    commitPending = false
                    softCommitInFlight = false
                    return finishing && allItemsCompletedLocked()
                }
                if canFinish {
                    completeFinishIfWaiting(fallbackReason: nil)
                }
                return
            }
            markFailed("server:\(code):\(ev.error?.message ?? "error")")

        default:
            break
        }
    }

    private func markFailed(_ reason: String) {
        lock.withLock {
            if failedReason == nil {
                failedReason = reason
            }
        }
        completeFinishIfWaiting(fallbackReason: reason)
    }

    private func completeFinishIfWaiting(fallbackReason: String?) {
        let resolved: (CheckedContinuation<FinishOutcome, Never>, FinishOutcome)? = lock.withLock {
            finishTimeoutTask?.cancel()
            finishTimeoutTask = nil
            guard let cont = finishContinuation else { return nil }
            finishContinuation = nil
            let text = joinedLocked()
            let outcome = FinishOutcome(
                text: text.isEmpty ? nil : text,
                wsConnectMs: wsConnectMs,
                completedTurns: completed.count,
                fallbackReason: text.isEmpty ? (fallbackReason ?? failedReason ?? "empty") : nil
            )
            return (cont, outcome)
        }
        if let (cont, outcome) = resolved {
            closeInternal(reason: "done")
            cont.resume(returning: outcome)
        }
    }

    private func closeInternal(reason: String) {
        let (ws, recv, timer): (URLSessionWebSocketTask?, Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
            if closed { return (nil, nil, nil) }
            closed = true
            let w = task
            task = nil
            let r = receiveTask
            receiveTask = nil
            let t = finishTimeoutTask
            finishTimeoutTask = nil
            pendingChunks.removeAll(keepingCapacity: false)
            return (w, r, t)
        }
        timer?.cancel()
        recv?.cancel()
        ws?.cancel(with: .normalClosure, reason: Data(reason.utf8))
    }

    private func trackItemLocked(_ id: String) {
        if !seenItems.contains(id) {
            seenItems.insert(id)
            itemOrder.append(id)
        }
    }

    private func allItemsCompletedLocked() -> Bool {
        for id in itemOrder where completed[id] == nil {
            return false
        }
        return true
    }

    private func joinedLocked() -> String {
        var parts: [String] = []
        for id in itemOrder {
            if let t = completed[id]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                parts.append(t)
            } else if let d = deltas[id]?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                parts.append(d)
            }
        }
        return Self.joinSegments(parts)
    }

    private static func joinSegments(_ parts: [String]) -> String {
        guard !parts.isEmpty else { return "" }
        var out = ""
        for (i, part) in parts.enumerated() {
            if i > 0, let prevLast = parts[i - 1].unicodeScalars.last, let curFirst = part.unicodeScalars.first {
                if needsSpaceBetween(prevLast, curFirst) {
                    out.append(" ")
                }
            }
            out.append(part)
        }
        return out
    }

    private static func needsSpaceBetween(_ a: UnicodeScalar, _ b: UnicodeScalar) -> Bool {
        if a == " " || b == " " || a == "\n" || b == "\n" { return false }
        func isCJK(_ s: UnicodeScalar) -> Bool {
            (0x4E00...0x9FFF).contains(s.value) || (0x3000...0x303F).contains(s.value) || (0xFF00...0xFFEF).contains(s.value)
        }
        return !isCJK(a) || !isCJK(b)
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: ContinuousClock.now)
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }
}
