import Foundation
import Testing
@testable import VoxtKit

/// TDD tests for Slice (c) latency tuning:
/// - AudioTrimmer silence stripping with soft-speech edge preservation (250 ms padding)
/// - EndOfSpeechSettleGate mid-sentence pause (>700 ms) safety + post-Stop settle
@Suite("Latency Tuning")
struct LatencyTuningTests {
    @Test func audioTrimmerRejectsPureSilenceAndAcceptsSpeech() {
        let rate = Recording.sampleRate
        let silence = [Float](repeating: 0, count: rate)
        #expect(!AudioTrimmer.containsSpeech(silence))

        let quietHum = (0..<rate).map { i in Float(sin(Double(i) * 0.1)) * 0.0005 }
        #expect(!AudioTrimmer.containsSpeech(quietHum))

        let speech = Self.makeTone(seconds: 0.8, amplitude: 0.25)
        #expect(AudioTrimmer.containsSpeech(speech))
    }

    @Test func audioTrimmerStripsDeadSilenceWhilePreservingSoftSpeechAtBothEnds() {
        let rate = Recording.sampleRate
        // 1.5s dead silence -> 0.4s soft onset (-32 dBFS, amp 0.025) -> 1.0s normal speech -> 0.4s soft tail -> 2.0s dead silence
        let leadSilence = [Float](repeating: 0, count: Int(1.5 * Double(rate)))
        let softLead = Self.makeTone(seconds: 0.4, amplitude: 0.025)
        let normalSpeech = Self.makeTone(seconds: 1.0, amplitude: 0.20)
        let softTail = Self.makeTone(seconds: 0.4, amplitude: 0.025)
        let tailSilence = [Float](repeating: 0, count: Int(2.0 * Double(rate)))
        let full = Recording(samples: leadSilence + softLead + normalSpeech + softTail + tailSilence)

        let trimmed = AudioTrimmer.trimSilence(full)
        // Must remove the bulk of dead silence (full=5.3s) while retaining all 1.8s of speech + both soft ends + 0.5s padding.
        #expect(trimmed.duration < 3.0)
        #expect(trimmed.duration >= 1.8)
        // Verify soft speech energy is present near both leading and trailing edges (inside pad + soft segment).
        let headWindow = trimmed.samples.prefix(Int(0.65 * Double(rate)))
        let tailWindow = trimmed.samples.suffix(Int(0.65 * Double(rate)))
        #expect(headWindow.contains { abs($0) >= 0.02 }, "soft leading word must not be clipped")
        #expect(tailWindow.contains { abs($0) >= 0.02 }, "soft trailing word must not be clipped")
    }

    @Test func audioTrimmerAdaptsToAmbientNoiseFloor() {
        let rate = Recording.sampleRate
        let ambientLead = (0..<(2 * rate)).map { i in Float(sin(Double(i) * 0.05)) * 0.008 }
        let speech = Self.makeTone(seconds: 0.8, amplitude: 0.15)
        let ambientTail = (0..<(2 * rate)).map { i in Float(sin(Double(i) * 0.05)) * 0.008 }
        let trimmed = AudioTrimmer.trimSilence(Recording(samples: ambientLead + speech + ambientTail))
        #expect(trimmed.duration < 2.2)
        #expect(trimmed.duration >= 1.0)
    }

    @Test func endOfSpeechSettleNeverFiresDuringMidSentencePauseLongerThanDelay() async throws {
        // Use 60 ms settle delay in test; pause for 120 ms (>2x delay) mid-sentence before Stop.
        let gate = EndOfSpeechSettleGate(delay: .milliseconds(60))
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var settledCount = 0
            var transcript = ""
            func bump() { lock.withLock { settledCount += 1 } }
            func set(_ s: String) { lock.withLock { transcript = s } }
            var count: Int { lock.withLock { settledCount } }
            var text: String { lock.withLock { transcript } }
        }
        let state = State()

        // Mid-sentence: first clause arrives, then speaker pauses longer than settle delay.
        state.set("First half of the sentence")
        gate.recordPartial { state.bump() }
        try await Task.sleep(for: .milliseconds(120))
        #expect(state.count == 0, "mid-sentence pause longer than settle delay must NOT settle while recording")

        // Speaker continues after the pause: full sentence is preserved.
        state.set("First half of the sentence and the second half too.")
        gate.recordPartial { state.bump() }
        #expect(state.count == 0)

        // Now user taps Stop (endAudio()): settle fires once after delay with the complete sentence.
        gate.beginFinishing(hasPartial: true) { state.bump() }
        try await Task.sleep(for: .milliseconds(120))
        #expect(state.count == 1)
        #expect(state.text == "First half of the sentence and the second half too.")
    }

    @Test func endOfSpeechSettleResetsWhenLatePartialArrivesAfterStop() async throws {
        let gate = EndOfSpeechSettleGate(delay: .milliseconds(80))
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var n = 0
            func inc() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }
        let counter = Counter()

        gate.beginFinishing(hasPartial: true) { counter.inc() }
        try await Task.sleep(for: .milliseconds(45))
        #expect(counter.value == 0)
        // Late partial extends the settle window so trailing words still land.
        gate.recordPartial { counter.inc() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(counter.value == 0, "late partial must extend the settle timer")
        try await Task.sleep(for: .milliseconds(70))
        #expect(counter.value == 1)
    }

    private static func makeTone(seconds: Double, amplitude: Float) -> [Float] {
        let count = Int(seconds * Double(Recording.sampleRate))
        return (0..<count).map { i in
            Float(sin(2.0 * Double.pi * 440.0 * Double(i) / Double(Recording.sampleRate))) * amplitude
        }
    }
}
