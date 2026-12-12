import Foundation
import Testing
@testable import VoxtKit

/// TDD tests for Go-backed speculative HeadStart cleanup:
/// - delegates HeadMatch decisions to the shared Go `compose.ApplyHeadMatch` via `VoxtCore`
/// - strictly caps speculative LLM calls per dictation (`maxSpeculativeCalls`)
/// - guarantees zero speculative LLM calls after `cancel()`
@Suite("Speculative HeadStart (Go-backed)")
struct SpeculativeHeadStartTests {
    @Test func speculativeCleanerCapsExtraCallsAndBlocksAfterCancel() async {
        let core = CountingHeadStartCore(delay: .milliseconds(10))
        let cleaner = SpeculativeCleaner(core: core, maxCalls: 2)
        let req = ProcessRequest(task: "transcribe", text: "one", mainLanguage: "en",
                                 otherLanguages: [], feature: CoreFeature(cleanup: true),
                                 provider: CoreProvider(preset: "openai"))

        #expect(cleaner.speculate(text: "first partial", request: req) == true)
        #expect(cleaner.speculate(text: "first partial", request: req) == false, "duplicate partial is deduplicated")
        #expect(cleaner.speculate(text: "second partial", request: req) == true)
        #expect(cleaner.speculate(text: "third partial", request: req) == false, "capped at maxCalls=2")
        #expect(cleaner.launchCount == 2)

        cleaner.cancelAll()
        #expect(cleaner.speculate(text: "after cancel", request: req) == false, "cancelled cleaner rejects new calls")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(core.processCalls <= 2)
    }

    @Test func speculativeCleanerReusesAndPatchesViaRealGoHeadMatch() async throws {
        let core = RealHeadMatchCore()
        let cleaner = SpeculativeCleaner(core: core, maxCalls: 2)
        let req = ProcessRequest(task: "transcribe", text: "please send the report to alice", mainLanguage: "en",
                                 otherLanguages: [], feature: CoreFeature(cleanup: true),
                                 provider: CoreProvider(preset: "openai"))
        cleaner.speculate(text: "please send the report to alice", request: req)

        // Single-word tail change is patched by Go's shared compose.PutRight without a second LLM call.
        let resolved = await cleaner.resolve(finalText: "please send the report to bob")
        #expect(resolved?.text == "Please send the report to bob.")
        #expect(core.processCalls == 1)
    }

    @Test func speculativeCleanerRejectsSelfCorrectionViaRealGoHeadMatch() async {
        let core = RealHeadMatchCore()
        let cleaner = SpeculativeCleaner(core: core, maxCalls: 2)
        let req = ProcessRequest(task: "transcribe", text: "明天下午开会", mainLanguage: "zh",
                                 otherLanguages: [], feature: CoreFeature(cleanup: true),
                                 provider: CoreProvider(preset: "openai"))
        cleaner.speculate(text: "明天下午开会", request: req)

        let resolved = await cleaner.resolve(finalText: "明天下午，不对，后天下午开会")
        #expect(resolved == nil, "self-correction cue must force a fresh LLM cleanup")
    }

    @MainActor
    @Test func cancelledVoiceSessionFiresZeroSpeculativeRequestsAfterCancel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxt-hs-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let core = CountingHeadStartCore(delay: .milliseconds(5))
        let recorder = FakeRecorder()
        let streamSession = PartialEmittingStream(partials: ["hello there testing cancel"])
        let engine = PartialStreamingEngine(stream: streamSession)

        var env = SessionEnvironment(
            core: core,
            recorder: recorder,
            keys: MemoryKeyStore(),
            history: HistoryStore(directory: dir),
            speech: { _, _ in engine },
            microphoneAllowed: { true }
        )
        env.streamInterval = .milliseconds(15)
        env.headStartPauseDuration = .milliseconds(80)
        env.maxSpeculativeCalls = 2

        let session = VoiceSession(environment: env, feature: .transcribe) { AppSettings() }
        await session.start()
        try await Task.sleep(for: .milliseconds(30))
        // Cancel before headStartPauseDuration expires: zero LLM requests should fire.
        session.cancel()
        try await Task.sleep(for: .milliseconds(140))

        #expect(session.state == .idle)
        #expect(core.processCalls == 0, "cancelling before pause fires zero speculative LLM calls")
    }
}

private final class CountingHeadStartCore: CoreService, @unchecked Sendable {
    private let lock = NSLock()
    private let delay: Duration
    private var _processCalls = 0
    var processCalls: Int { lock.withLock { _processCalls } }

    init(delay: Duration) { self.delay = delay }

    func process(_ request: ProcessRequest) async throws -> ProcessResult {
        lock.withLock { _processCalls += 1 }
        try await Task.sleep(for: delay)
        return ProcessResult(text: "Cleaned: \(request.text)", latencyMillis: 5)
    }
    func transcribe(_ request: SpeechRequest) async throws -> SpeechResult { SpeechResult(text: "", latencyMillis: 1) }
    func testProvider(_ provider: CoreProvider) async throws -> TestResult { TestResult(latencyMillis: 1) }
    func testSpeech(_ provider: SpeechProvider) async throws -> TestResult { TestResult(latencyMillis: 1) }
    func presets() async throws -> [Preset] { [] }
    func speechPresets() async throws -> [SpeechPreset] { [] }
    func languages() async throws -> [Language] { [] }
}

private final class RealHeadMatchCore: CoreService, @unchecked Sendable {
    private let real = VoxtCore()
    private let lock = NSLock()
    private var _processCalls = 0
    var processCalls: Int { lock.withLock { _processCalls } }

    func process(_ request: ProcessRequest) async throws -> ProcessResult {
        lock.withLock { _processCalls += 1 }
        if request.text == "please send the report to alice" {
            return ProcessResult(text: "Please send the report to alice.", latencyMillis: 5)
        }
        return ProcessResult(text: request.text + "。", latencyMillis: 5)
    }

    func headMatch(_ request: HeadMatchRequest) async throws -> HeadMatchResult {
        try await real.headMatch(request)
    }

    func transcribe(_ request: SpeechRequest) async throws -> SpeechResult { SpeechResult(text: "", latencyMillis: 1) }
    func testProvider(_ provider: CoreProvider) async throws -> TestResult { TestResult(latencyMillis: 1) }
    func testSpeech(_ provider: SpeechProvider) async throws -> TestResult { TestResult(latencyMillis: 1) }
    func presets() async throws -> [Preset] { [] }
    func speechPresets() async throws -> [SpeechPreset] { [] }
    func languages() async throws -> [Language] { [] }
}

private final class PartialEmittingStream: StreamingSpeechSession, @unchecked Sendable {
    private let lock = NSLock()
    private let partials: [String]
    private var emitted = false
    private var onPartial: (@Sendable (String) -> Void)?

    init(partials: [String]) { self.partials = partials }

    func setPartialHandler(_ onPartial: @escaping @Sendable (String) -> Void) {
        lock.withLock { self.onPartial = onPartial }
    }

    func append(_ samples: ArraySlice<Float>) async throws {
        let cb: (@Sendable (String) -> Void)? = lock.withLock {
            guard !emitted else { return nil }
            emitted = true
            return onPartial
        }
        for p in partials { cb?(p) }
    }

    func finish() async throws -> String { partials.last ?? "" }
    func cancel() async {}
}

private final class PartialStreamingEngine: StreamingSpeechEngine, @unchecked Sendable {
    private let stream: PartialEmittingStream
    init(stream: PartialEmittingStream) { self.stream = stream }
    func startStreaming(language: String?, terms: [Term]) async throws -> (any StreamingSpeechSession)? { stream }
    func transcribe(_ input: SpeechInput) async throws -> String { "" }
}
