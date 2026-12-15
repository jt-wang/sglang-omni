import Foundation
import Testing
import VoxtBridge
@testable import VoxtKeyboard
@testable import VoxtKit

@MainActor
private final class FakeInKeyboardBackend: InKeyboardVoiceBackend {
    var isAvailable = false
    var startReturnValue = true
    var startCount = 0
    var finishCount = 0
    var cancelCount = 0
    var teardownCount = 0
    var dismissCount = 0
    var lastFeature: DictationFeature?
    var levelHandler: (@MainActor (Float) -> Void)?
    var failureHandler: (@MainActor (String) -> Void)?
    var completeHandler: (@MainActor (Result<String, Error>) -> Void)?
    var availabilityHandler: (@MainActor () -> Void)?
    var inputDeviceHandler: (@MainActor (String?) -> Void)?
    var startedHandler: (@MainActor () -> Void)?
    var capturedPCM = Data()
    var prependedPCM = Data()

    func setAvailabilityChangeHandler(_ handler: (@MainActor () -> Void)?) {
        availabilityHandler = handler
    }
    func setInputDeviceHandler(_ handler: (@MainActor (String?) -> Void)?) {
        inputDeviceHandler = handler
    }
    func setStartedHandler(_ handler: (@MainActor () -> Void)?) {
        startedHandler = handler
    }
    func onKeyboardDismiss() {
        dismissCount += 1
    }
    func snapshotCapturedPCM() -> Data { capturedPCM }
    func prependPrefixPCM(_ pcm: Data) { prependedPCM = pcm }

    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool {
        startCount += 1
        guard startReturnValue else { return false }
        levelHandler = onLevel
        failureHandler = onFailure
        return true
    }

    func finish(
        feature: DictationFeature,
        onComplete: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        finishCount += 1
        lastFeature = feature
        completeHandler = onComplete
    }

    func cancel() {
        cancelCount += 1
        levelHandler = nil
        failureHandler = nil
        completeHandler = nil
    }

    func teardown() {
        teardownCount += 1
    }
}

@MainActor
@Suite("Experimental In-Keyboard Mic Seam & Auto-Fallback")
struct InKeyboardFallbackTests {
    @Test func developerToggleDefaultsOffAndResetRestoresOff() {
        var settings = AppSettings()
        #expect(settings.developer.experimentalInKeyboardMic == false)
        settings.developer.enabled = true
        settings.developer.experimentalInKeyboardMic = true
        settings.resetDeveloperDefaults()
        #expect(settings.developer.enabled == true)
        #expect(settings.developer.experimentalInKeyboardMic == false)
    }

    @Test func standaloneSupportMatrixOnlyEnablesRemoteHTTPServicesWhenToggleIsOn() {
        let off = ExperimentalKeyboardMicConfig(
            enabled: false,
            speechEngine: "remote",
            speechPreset: "openai",
            speechEndpoint: "https://api.openai.com/v1/audio/transcriptions"
        )
        #expect(!off.supportsStandaloneCapture)

        let onDevice = ExperimentalKeyboardMicConfig(
            enabled: true,
            speechEngine: "onDevice",
            speechPreset: "openai",
            speechEndpoint: "https://api.openai.com/v1/audio/transcriptions"
        )
        #expect(!onDevice.supportsStandaloneCapture)

        let doubao = ExperimentalKeyboardMicConfig(
            enabled: true,
            speechEngine: "remote",
            speechPreset: "doubao",
            speechEndpoint: "https://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"
        )
        #expect(!doubao.supportsStandaloneCapture)

        let openai = ExperimentalKeyboardMicConfig(
            enabled: true,
            speechEngine: "remote",
            speechPreset: "openai",
            speechEndpoint: "https://api.openai.com/v1/audio/transcriptions"
        )
        #expect(openai.supportsStandaloneCapture)

        let aliyun = ExperimentalKeyboardMicConfig(
            enabled: true,
            speechEngine: "remote",
            speechPreset: "aliyun",
            speechEndpoint: "wss://dashscope.aliyuncs.com/api-ws/v1/realtime",
            speechModel: "qwen3-asr-flash-realtime"
        )
        #expect(aliyun.supportsStandaloneCapture)

        let soniox = ExperimentalKeyboardMicConfig(
            enabled: true,
            speechEngine: "remote",
            speechPreset: "soniox",
            speechEndpoint: "wss://stt-rt.soniox.com/transcribe-websocket",
            speechModel: "stt-rt-v6"
        )
        #expect(soniox.supportsStandaloneCapture)
    }

    @Test func unavailableBackendStaysPureRouteAAndCallsTeardown() {
        let channel = DictationChannel(directory: scratchDirectory(), name: "test.ikb.off.\(UUID().uuidString)")
        let input = FakeInput()
        var opened: [URL] = []
        let backend = FakeInKeyboardBackend()
        backend.isAvailable = false

        let model = KeyboardModel(channel: channel, input: input, openApp: { opened.append($0) }, inKeyboardBackend: backend)
        #expect(model.status == .off)
        #expect(backend.teardownCount >= 1)

        model.press()
        #expect(backend.startCount == 0)
        #expect(opened == [DictationChannel.startURL])
    }

    @Test func availableBackendRecordsTranscriptionsWithoutOpeningHostApp() {
        let channel = DictationChannel(directory: scratchDirectory(), name: "test.ikb.on.\(UUID().uuidString)")
        let input = FakeInput()
        var opened: [URL] = []
        let backend = FakeInKeyboardBackend()
        backend.isAvailable = true

        let model = KeyboardModel(channel: channel, input: input, openApp: { opened.append($0) }, inKeyboardBackend: backend)
        model.appear()
        #expect(model.status == .ready)

        model.press()
        #expect(backend.startCount == 1)
        #expect(opened.isEmpty)
        backend.levelHandler?(0.45)
        #expect(model.status == .recording(0.45))

        model.release()
        model.finish()
        #expect(backend.finishCount == 1 && backend.lastFeature == .transcribe)
        #expect(model.status == .processing(translating: false))

        backend.completeHandler?(.success("Direct from keyboard."))
        #expect(input.typed == ["Direct from keyboard."])
        #expect(model.status == .ready && model.canUndo)
        #expect(opened.isEmpty)
    }

    @Test func syncAndAsyncCaptureFailuresAutomaticallyFallBackToRouteA() {
        // 1) Synchronous start refusal -> immediately opens Voxt (Route A).
        let ch1 = DictationChannel(directory: scratchDirectory(), name: "test.ikb.syncfail.\(UUID().uuidString)")
        var opened1: [URL] = []
        let b1 = FakeInKeyboardBackend()
        b1.isAvailable = true
        b1.startReturnValue = false
        let m1 = KeyboardModel(channel: ch1, input: FakeInput(), openApp: { opened1.append($0) }, inKeyboardBackend: b1)
        m1.appear()
        m1.press()
        #expect(b1.startCount == 1)
        #expect(opened1 == [DictationChannel.startURL])
        #expect(!m1.isRecording)

        // 2) Asynchronous WebKit failure after start -> cleans up and opens Voxt (Route A).
        let ch2 = DictationChannel(directory: scratchDirectory(), name: "test.ikb.asyncfail.\(UUID().uuidString)")
        var opened2: [URL] = []
        let b2 = FakeInKeyboardBackend()
        b2.isAvailable = true
        let m2 = KeyboardModel(channel: ch2, input: FakeInput(), openApp: { opened2.append($0) }, inKeyboardBackend: b2)
        m2.appear()
        m2.press()
        #expect(m2.isRecording)
        b2.failureHandler?("getUserMedia blocked")
        #expect(!m2.isRecording)
        #expect(m2.status == .off)
        #expect(opened2 == [DictationChannel.startURL])
    }

    @Test func keyboardDisappearCancelsInKeyboardCaptureCleanly() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.dismiss.\(UUID().uuidString)")
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        m.press()
        #expect(m.isRecording)
        m.disappear()
        #expect(b.cancelCount == 1)
        #expect(!m.isRecording)
    }

    @Test func keyboardDiagnosticsTrackErrorsAcrossProcessesAndHandOffToLiveRouteA() throws {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.diag.\(UUID().uuidString)")
        try ch.setDiagnosticsEnabled(true)
        // Host IS alive in background (Route A ready).
        try ch.publish(DictationState(phase: .ready, aliveUntil: Date().addingTimeInterval(60)))

        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        m.press()
        #expect(m.isRecording)

        // Simulate WebKit failure: must log kb.webkit.error AND immediately start Route A recording.
        b.failureHandler?("simulated webkit error")
        #expect(m.isRecording)
        #expect(ch.command()?.action == .start)

        let events = ch.keyboardDiagnostics()
        #expect(events.contains { $0.event == "kb.webkit.error" && $0.detail.contains("simulated webkit error") })
        #expect(events.contains { $0.event == "kb.webkit.fallback_route_a" && $0.detail == "host_alive" })

        // Disabling diagnostics clears keyboard diagnostic events.
        try ch.setDiagnosticsEnabled(false)
        #expect(ch.keyboardDiagnostics().isEmpty)
    }

    @Test func keyboardDismissDuringProcessingResumesAndDeliversOnReopen() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.resume.\(UUID().uuidString)")
        let docID = UUID()
        let input = FakeInput()
        input.id = docID
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: input, openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        m.press()
        m.release() // listening
        m.release() // finish -> processing
        #expect(m.status == .processing(translating: false))

        // Dismissing keyboard while processing must NOT cancel in-flight ASR/LLM.
        m.disappear()
        #expect(b.cancelCount == 0)

        // Reopening while still processing resumes the processing indicator.
        m.appear()
        #expect(m.status == .processing(translating: false))

        // Dismiss again, complete while away, then reopen on same field -> auto-inserts!
        m.disappear()
        b.completeHandler?(.success("Recovered after dismiss."))
        #expect(input.typed.isEmpty)
        m.appear()
        #expect(input.typed == ["Recovered after dismiss."])
    }

    @Test func inKeyboardFailureRemainsVisibleAcrossRefreshPolls() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.stickyerr.\(UUID().uuidString)")
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        m.press()
        m.release()
        m.release()
        b.completeHandler?(.failure(NSError(domain: "test", code: -1005, userInfo: [NSLocalizedDescriptionKey: "Network lost"])))
        #expect(m.status == .failed("Network lost"))

        // Subsequent 1s refresh polls must NOT erase the failure message back to .ready.
        m.refresh()
        #expect(m.status == .failed("Network lost"))
    }

    @Test func keyboardDismissWhileRecordingAutoResumesWithStitchedPCMOnReopen() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.autoresume.\(UUID().uuidString)")
        let docID = UUID()
        let input = FakeInput()
        input.id = docID
        let b1 = FakeInKeyboardBackend()
        b1.isAvailable = true
        b1.capturedPCM = Data(repeating: 0x2A, count: 16_000)

        let m1 = KeyboardModel(channel: ch, input: input, openApp: { _ in }, inKeyboardBackend: b1)
        m1.appear()
        m1.select(.translate)
        m1.press()
        m1.release() // listening
        #expect(m1.isRecording)
        #expect(m1.choice == .translate)

        // Dismissing keyboard while recording saves PCM prefix + session and cleanly stops WebKit.
        m1.disappear()
        #expect(b1.cancelCount == 1)
        #expect(!m1.isRecording)

        // Simulate a full keyboard extension reload: a brand new KeyboardModel & backend reopen.
        let b2 = FakeInKeyboardBackend()
        b2.isAvailable = true
        let m2 = KeyboardModel(channel: ch, input: input, openApp: { _ in }, inKeyboardBackend: b2)
        m2.appear()
        #expect(m2.isRecording)
        #expect(m2.stage == .listening)
        #expect(m2.choice == .translate)
        #expect(b2.startCount == 1)
        #expect(b2.prependedPCM.count == 16_000)
    }

    @Test func keyboardDismissDuringProcessingSurvivesExtensionReload() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.reload.\(UUID().uuidString)")
        let docID = UUID()
        let input = FakeInput()
        input.id = docID
        let b1 = FakeInKeyboardBackend()
        b1.isAvailable = true
        let m1 = KeyboardModel(channel: ch, input: input, openApp: { _ in }, inKeyboardBackend: b1)
        m1.appear()
        m1.press()
        m1.release()
        m1.release() // processing
        m1.disappear()
        b1.completeHandler?(.success("Persisted across extension reload."))

        // Brand-new KeyboardModel on same field auto-inserts immediately from App Group.
        let b2 = FakeInKeyboardBackend()
        b2.isAvailable = true
        let m2 = KeyboardModel(channel: ch, input: input, openApp: { _ in }, inKeyboardBackend: b2)
        m2.appear()
        #expect(input.typed == ["Persisted across extension reload."])
    }

    @Test func emptyFieldAsyncInsertStillTriggersEditToDictionary() {
        final class AsyncEmptyFieldInput: TextInput {
            var isReadyForInput = true
            var documentIdentifier: UUID? = UUID()
            var documentContextBeforeInput: String? = nil
            var documentContextAfterInput: String? = nil
            var selectedText: String? = nil
            var typed: [String] = []
            func insertText(_ text: String) {
                // Simulate Slack/WeChat host that does NOT synchronously update read-back.
                typed.append(text)
            }
            func deleteBackward() {}
        }

        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.dict.\(UUID().uuidString)")
        let input = AsyncEmptyFieldInput()
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: input, openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        m.press()
        m.release()
        m.release()
        b.completeHandler?(.success("我现在在用 Worx 语音输入"))
        #expect(input.typed == ["我现在在用 Worx 语音输入"])

        // Host asynchronously reflects text, then user fixes "Worx" -> "Voxt".
        input.documentContextBeforeInput = "我现在在用 Voxt 语音输入"
        m.fieldChanged()
        #expect(m.dictionarySuggestion?.term == "Voxt")
    }

    @Test func openMainAppShortcutOpensAppURL() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.openapp.\(UUID().uuidString)")
        var opened: [URL] = []
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { opened.append($0) })
        m.openMainApp()
        #expect(opened == [DictationChannel.appURL])
    }

    @Test func availabilityChangeCallbackRefreshesKeyboardImmediately() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.avail.\(UUID().uuidString)")
        let b = FakeInKeyboardBackend()
        b.isAvailable = false
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        #expect(m.status == .off)

        b.isAvailable = true
        b.availabilityHandler?()
        #expect(m.status == .ready)
    }

    @Test func memoryWarningTearsDownOnlyIdleBackend() {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.mem.\(UUID().uuidString)")
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        let beforeIdle = b.teardownCount
        m.handleMemoryWarning()
        #expect(b.teardownCount == beforeIdle + 1)

        // While actively capturing, memory warning must not tear down mid-recording.
        m.press()
        let duringRec = b.teardownCount
        m.handleMemoryWarning()
        #expect(b.teardownCount == duringRec)
    }

    @Test func experimentalMicConfigStampTracksChanges() throws {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.stamp.\(UUID().uuidString)")
        #expect(ch.experimentalMicConfigStamp() == nil)

        try ch.setExperimentalMicConfig(ExperimentalKeyboardMicConfig(enabled: false, speechEngine: "remote", speechPreset: "openai"))
        let stamp1 = ch.experimentalMicConfigStamp()
        #expect(stamp1 != nil)

        try ch.setExperimentalMicConfig(ExperimentalKeyboardMicConfig(
            enabled: true,
            speechEngine: "remote",
            speechPreset: "soniox",
            speechEndpoint: "wss://stt-rt.soniox.com/transcribe-websocket"
        ))
        let stamp2 = ch.experimentalMicConfigStamp()
        #expect(stamp2 != nil && stamp2 != stamp1)
    }

    @Test func activeInputDeviceTracksInKeyboardAndRouteAAndFormatsBadges() throws {
        // Formatting helper checks (AirPods, headphones, built-in iPhone mic).
        #expect(AudioInputDisplay.symbolName(for: "Alex's AirPods Pro") == "airpodspro")
        #expect(AudioInputDisplay.shortLabel(for: "Alex's AirPods Pro") == "AirPods Pro")
        #expect(AudioInputDisplay.symbolName(for: "iPhone Microphone") == "iphone")
        #expect(AudioInputDisplay.shortLabel(for: "iPhone Microphone") == "iPhone")
        #expect(AudioInputDisplay.symbolName(for: "Wired Headset") == "headphones")

        // In-keyboard backend reports mic device while recording and clears on finish.
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.mic.\(UUID().uuidString)")
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { _ in }, inKeyboardBackend: b)
        m.appear()
        #expect(m.activeInputDevice == nil)
        m.press()
        b.inputDeviceHandler?("AirPods Pro")
        #expect(m.activeInputDevice == "AirPods Pro")
        m.release()
        m.finish()
        #expect(m.activeInputDevice == nil)

        // Route A mirrors DictationState.inputDevice while recording.
        let ch2 = DictationChannel(directory: scratchDirectory(), name: "test.routea.mic.\(UUID().uuidString)")
        try ch2.publish(DictationState(
            phase: .recording,
            feature: .transcribe,
            level: 0.4,
            aliveUntil: Date().addingTimeInterval(15),
            inputDevice: "iPhone Microphone"
        ))
        let m2 = KeyboardModel(channel: ch2, input: FakeInput(), openApp: { _ in })
        m2.appear()
        #expect(m2.activeInputDevice == "iPhone Microphone")
    }

    @Test func highPassFilterAttenuatesRumblePreservesSpeechAndMatchesChunkedStreaming() {
        let sampleRate = 16_000.0
        let count = 3200 // 200 ms

        func makeSine(freq: Double, amplitude: Double = 16_000) -> Data {
            var data = Data(count: count * 2)
            data.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let s = sin(2.0 * Double.pi * freq * Double(i) / sampleRate) * amplitude
                    dst[i] = Int16(max(-32768.0, min(32767.0, s.rounded()))).littleEndian
                }
            }
            return data
        }

        func rms(_ data: Data, skipInitial: Int = 320) -> Double {
            let total = data.count / 2
            guard total > skipInitial else { return 0 }
            var sq = 0.0
            data.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                for i in skipInitial..<total {
                    let v = Double(Int16(littleEndian: src[i]))
                    sq += v * v
                }
            }
            return sqrt(sq / Double(total - skipInitial))
        }

        // 30 Hz vehicle rumble must be strongly attenuated (> 8 dB cut).
        let rumble = makeSine(freq: 30)
        let filteredRumble = PCM16HighPassFilter.filter(rumble)
        let rumbleRatio = rms(filteredRumble) / rms(rumble)
        #expect(rumbleRatio < 0.36, "Expected 30 Hz rumble ratio < 0.36, got \(rumbleRatio)")

        // 1000 Hz & 2500 Hz speech tones must preserve > 95% amplitude.
        let speech1k = makeSine(freq: 1000)
        let speech1kRatio = rms(PCM16HighPassFilter.filter(speech1k)) / rms(speech1k)
        #expect(speech1kRatio > 0.96, "Expected 1 kHz speech ratio > 0.96, got \(speech1kRatio)")

        let speech2500 = makeSine(freq: 2500)
        let speech2500Ratio = rms(PCM16HighPassFilter.filter(speech2500)) / rms(speech2500)
        #expect(speech2500Ratio > 0.98, "Expected 2.5 kHz speech ratio > 0.98, got \(speech2500Ratio)")

        // Stateful chunked filtering (streaming) must be bit-identical to single-pass filtering.
        let singlePass = PCM16HighPassFilter.filter(speech1k)
        var streaming = PCM16HighPassFilter()
        var chunked = Data()
        let chunkBytes = 640 // 20 ms chunks
        var offset = 0
        while offset < speech1k.count {
            let end = min(offset + chunkBytes, speech1k.count)
            chunked.append(streaming.process(speech1k.subdata(in: offset..<end)))
            offset = end
        }
        #expect(chunked == singlePass)

        // Empty data edge case must never crash.
        #expect(PCM16HighPassFilter.filter(Data()).isEmpty)
    }

    @Test func connectingHintOnlyAppearsOnSlowColdStartAndDismissClosesIdleContext() async throws {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.connect.\(UUID().uuidString)")
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { _ in }, inKeyboardBackend: b)
        m.connectingHintDelay = .milliseconds(30)
        m.appear()

        // Slow cold start (> 30 ms): connecting hint appears, then clears immediately on started.
        m.press()
        #expect(!m.isConnectingMic)
        try await Task.sleep(for: .milliseconds(60))
        #expect(m.isConnectingMic)
        b.startedHandler?()
        #expect(!m.isConnectingMic)

        m.release()
        m.cancel()

        // Idle keyboard disappear must still notify backend so AudioContext closes cleanly.
        let dismissBefore = b.dismissCount
        m.disappear()
        #expect(b.dismissCount == dismissBefore + 1)
    }

    @Test func hdMicEscapeHatchSwitchesToRouteAAndAutoReturnsWhenHostExpires() throws {
        let ch = DictationChannel(directory: scratchDirectory(), name: "test.ikb.hdmic.\(UUID().uuidString)")
        var opened: [URL] = []
        let b = FakeInKeyboardBackend()
        b.isAvailable = true
        let m = KeyboardModel(channel: ch, input: FakeInput(), openApp: { opened.append($0) }, inKeyboardBackend: b)
        m.appear()

        // 1) In-keyboard dictation fails with "No speech was heard." -> offers 1-tap HD Mic switch.
        m.press()
        m.release()
        m.finish()
        b.completeHandler?(.success(""))
        #expect(m.status == .failed("No speech was heard."))
        #expect(m.canSwitchToHDMic)

        // 2) Tapping Use HD Mic closes WebKit context and wakes Route A with auto-record.
        let dismissBefore = b.dismissCount
        m.switchToHDMic()
        #expect(!m.canSwitchToHDMic)
        #expect(b.dismissCount == dismissBefore + 1)
        #expect(opened == [DictationChannel.startURL])
        #expect(ch.consumePendingAutoRecord(now: Date()) != nil)

        // 3) While Route A host is alive, next tap stays on Route A (zero CoreAudio/WebKit contention).
        try ch.publish(DictationState(phase: .ready, aliveUntil: Date().addingTimeInterval(60)))
        let startsBefore = b.startCount
        m.press()
        #expect(b.startCount == startsBefore)
        #expect(ch.command()?.action == .start)
        m.cancel()

        // 4) Once Route A host expires, keyboard automatically returns to instant in-keyboard capture.
        try ch.publish(DictationState(phase: .off, aliveUntil: Date().addingTimeInterval(-10)))
        m.press()
        #expect(b.startCount == startsBefore + 1)
    }

    @Test func realtimeStreamerNeverDeadlocksMainThreadAcrossAllFourProviders() async throws {
        // Runtime anti-freeze regression test covering all 4 streaming protocols
        // (OpenAI Realtime, Soniox Realtime, Aliyun Qwen Realtime, Aliyun Fun-ASR Inference).
        // Build 68-75 froze Thread 0 because Soniox's start() acquired NSLock twice via
        // sendInitialHandshake() -> enqueueFrame(); running every provider's real start(),
        // append(), completedText, latestText, cancel(), and finish() on @MainActor against
        // a closed loopback URL guarantees any re-entrant lock bug immediately fails CI.
        let loopback = URL(string: "ws://127.0.0.1:1/ws")!
        let cases: [(name: String, expected: KeyboardRealtimeStreamer.ProtocolMode, config: ExperimentalKeyboardMicConfig)] = [
            (
                "openaiRealtime",
                .openaiRealtime,
                ExperimentalKeyboardMicConfig(
                    enabled: true,
                    speechEngine: "remote",
                    speechPreset: "openai",
                    speechEndpoint: "https://api.openai.com/v1/audio/transcriptions",
                    speechModel: "gpt-4o-mini-transcribe",
                    liveStreamingEnabled: true
                )
            ),
            (
                "sonioxRealtime",
                .sonioxRealtime,
                ExperimentalKeyboardMicConfig(
                    enabled: true,
                    speechEngine: "remote",
                    speechPreset: "soniox",
                    speechEndpoint: "wss://stt-rt.soniox.com/transcribe-websocket",
                    speechModel: "stt-rt-v6",
                    dictionaryTerms: ["Voxt", "Soniox"],
                    liveStreamingEnabled: true
                )
            ),
            (
                "aliyunRealtime",
                .aliyunRealtime,
                ExperimentalKeyboardMicConfig(
                    enabled: true,
                    speechEngine: "remote",
                    speechPreset: "aliyun",
                    speechEndpoint: "wss://dashscope.aliyuncs.com/api-ws/v1/realtime",
                    speechModel: "qwen3-asr-flash-realtime",
                    liveStreamingEnabled: true
                )
            ),
            (
                "aliyunInference",
                .aliyunInference,
                ExperimentalKeyboardMicConfig(
                    enabled: true,
                    speechEngine: "remote",
                    speechPreset: "aliyun",
                    speechEndpoint: "wss://dashscope.aliyuncs.com/api-ws/v1/inference",
                    speechModel: "fun-asr-realtime",
                    liveStreamingEnabled: true
                )
            ),
        ]

        let chunk = Data(repeating: 0x05, count: 2560) // 80 ms @ 16 kHz PCM16
        let clock = ContinuousClock()

        for tc in cases {
            // Pass 1: start -> append -> read -> cancel strictly on @MainActor within < 200 ms.
            let s1 = try #require(
                KeyboardRealtimeStreamer(
                    config: tc.config,
                    apiKey: "test-key",
                    overrideURL: loopback,
                    onPartial: { _, _ in }
                ),
                "\(tc.name) failed to initialize"
            )
            #expect(s1.protocolMode == tc.expected)
            let elapsed = clock.measure {
                s1.start()
                s1.append(pcm16: chunk)
                _ = s1.completedText
                _ = s1.latestText
                s1.cancel()
            }
            #expect(elapsed < .milliseconds(200), "\(tc.name) main-thread lifecycle took \(elapsed)")

            // Pass 2: concurrent background append + main-thread finish() must resolve cleanly without deadlock.
            let s2 = try #require(
                KeyboardRealtimeStreamer(
                    config: tc.config,
                    apiKey: "test-key",
                    overrideURL: loopback,
                    onPartial: { _, _ in }
                )
            )
            s2.start()
            let stressTask = Task.detached {
                for _ in 0..<10 {
                    s2.append(pcm16: chunk)
                    _ = s2.completedText
                }
            }
            await stressTask.value
            let outcome = await s2.finish(trailingPCM: chunk)
            #expect(outcome.text == nil)
        }
    }
}
