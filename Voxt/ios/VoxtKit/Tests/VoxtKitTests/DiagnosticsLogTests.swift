import Foundation
import Testing
@testable import VoxtKit

@Suite("Debug Diagnostics Logging")
struct DiagnosticsLogTests {
    @Test func disabledLoggerRecordsNothingAndDisablingClearsBuffer() {
        let log = DiagnosticsLog(maxEvents: 50)
        log.record(.session, "session.start", fields: ["feature": "transcribe"])
        #expect(log.events().isEmpty)

        log.setConfig(DiagnosticsConfig(enabled: true))
        log.record(.session, "session.start", fields: ["feature": "transcribe"])
        #expect(log.events().count == 1)

        // Turning debug mode off clears all cached events immediately.
        log.setConfig(DiagnosticsConfig(enabled: false))
        #expect(log.events().isEmpty)
    }

    @Test func defaultModeRedactsTextPromptsAndAlwaysRedactsSecrets() {
        let log = DiagnosticsLog(maxEvents: 50)
        log.setConfig(DiagnosticsConfig(
            enabled: true,
            includeTextContent: false,
            includePrompts: false,
            includeAudioDiagnostics: false
        ))

        log.record(.llm, "llm.done", durationMs: 320, fields: [
            "speech": "Secret spoken text",
            "result": "Secret polished output",
            "prompt": "My custom prompt rule",
            "apiKey": "sk-super-secret-123456",
            "authHeader": "Bearer tok_secret_xyz",
            "preset": "openai",
        ])

        let event = try! #require(log.events().first)
        #expect(event.durationMs == 320)
        #expect(event.fields["preset"] == "openai")
        #expect(event.fields["speech"] == "<redacted len=18>")
        #expect(event.fields["result"] == "<redacted len=22>")
        #expect(event.fields["prompt"] == "<redacted len=21>")
        #expect(event.fields["apiKey"] == "[REDACTED]")
        #expect(event.fields["authHeader"] == "[REDACTED]")

        let report = log.exportReport(
            appVersion: "2.0.0 (37)",
            osVersion: "iOS 27.0",
            speechEngine: "onDevice",
            llmPreset: "openai"
        )
        #expect(!report.contains("Secret spoken text"))
        #expect(!report.contains("Secret polished output"))
        #expect(!report.contains("My custom prompt rule"))
        #expect(!report.contains("sk-super-secret"))
        #expect(!report.contains("tok_secret_xyz"))
        #expect(report.contains("2.0.0 (37)"))
        #expect(report.contains("llm.done"))
    }

    @Test func optInTextAndPromptFlagsIncludeContentWhileStillRedactingSecrets() {
        let log = DiagnosticsLog(maxEvents: 50)
        log.setConfig(DiagnosticsConfig(
            enabled: true,
            includeTextContent: true,
            includePrompts: true,
            includeAudioDiagnostics: false
        ))

        log.record(.llm, "llm.done", durationMs: 180, fields: [
            "speech": "hello world",
            "result": "Hello, world.",
            "prompt": "keep casual",
            "key": "sk-never-leak-me",
        ])

        let event = try! #require(log.events().first)
        #expect(event.fields["speech"] == "hello world")
        #expect(event.fields["result"] == "Hello, world.")
        #expect(event.fields["prompt"] == "keep casual")
        #expect(event.fields["key"] == "[REDACTED]")
    }

    @Test func ringBufferCapsAtMaxEventsKeepingNewest() {
        let log = DiagnosticsLog(maxEvents: 5)
        log.setConfig(DiagnosticsConfig(enabled: true))
        for i in 1...8 {
            log.record(.audio, "tick.\(i)")
        }
        let names = log.events().map(\.name)
        #expect(names == ["tick.4", "tick.5", "tick.6", "tick.7", "tick.8"])
    }

    @MainActor
    @Test func voiceSessionEmitsStructuredPipelineEventsWhenDiagnosticsEnabled() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxt-diag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = DiagnosticsLog(maxEvents: 100)
        log.setConfig(DiagnosticsConfig(enabled: true, includeTextContent: false, includePrompts: false))

        let core = FakeCore()
        core.answer = ProcessResult(text: "Polished text", latencyMillis: 45)
        let recorder = FakeRecorder()
        recorder.seconds = 1.2
        var env = SessionEnvironment(
            core: core,
            recorder: recorder,
            keys: MemoryKeyStore(),
            history: HistoryStore(directory: dir),
            speech: { _, _ in FakeSpeech("raw spoken words") },
            microphoneAllowed: { true }
        )
        env.diagnostics = log

        let session = VoiceSession(environment: env) { AppSettings() }
        await session.start()
        session.stop()
        for _ in 0..<80 where session.state != .done {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.state == .done)

        let names = Set(log.events().map(\.name))
        #expect(names.contains("session.start"))
        #expect(names.contains("session.stop"))
        #expect(names.contains("asr.done"))
        #expect(names.contains("llm.done"))

        let report = log.exportReport(appVersion: "2.0.0 (37)", osVersion: "iOS", speechEngine: "onDevice", llmPreset: "openai")
        #expect(!report.contains("raw spoken words"), "default diagnostics mode must never leak transcript text")
        #expect(!report.contains("Polished text"), "default diagnostics mode must never leak cleaned text")
    }
}
