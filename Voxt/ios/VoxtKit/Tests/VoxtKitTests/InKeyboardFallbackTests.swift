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
    var lastFeature: DictationFeature?
    var levelHandler: (@MainActor (Float) -> Void)?
    var failureHandler: (@MainActor (String) -> Void)?
    var completeHandler: (@MainActor (Result<String, Error>) -> Void)?
    var capturedPCM = Data()
    var prependedPCM = Data()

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
}
