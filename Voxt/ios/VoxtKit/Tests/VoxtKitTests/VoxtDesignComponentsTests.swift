import SwiftUI
import Testing
@testable import VoxtDesign

/// Verifies Stage 2 component invariants (touch targets, level clamping, option identity).
@Suite struct VoxtDesignComponentsTests {
    @Test func buttonSizesRespectHIGTouchTargets() {
        #expect(VoxtButtonSize.regular.minHeight >= VoxtSpacing.touchTarget)
        #expect(VoxtButtonSize.large.minHeight >= VoxtSpacing.touchTarget)
        #expect(VoxtButtonSize.compact.minHeight < VoxtButtonSize.regular.minHeight)
    }

    @Test func micOrbClampsAudioLevels() {
        #expect(VoxtMicOrbState.idle.clampedLevel == 0)
        #expect(VoxtMicOrbState.recording(level: -0.5).clampedLevel == 0)
        #expect(VoxtMicOrbState.recording(level: 0.42).clampedLevel == CGFloat(Float(0.42)))
        #expect(VoxtMicOrbState.recording(level: 2.5).clampedLevel == 1)
        #expect(VoxtMicOrbState.recording(level: 0.2).isRecording)
        #expect(!VoxtMicOrbState.busy.isRecording)
        #expect(VoxtMicOrbState.busy.isBusy)
    }

    @Test func segmentOptionUsesValueAsID() {
        let opt = VoxtSegmentOption("transcribe", title: "Transcribe", symbol: "waveform")
        #expect(opt.id == "transcribe")
        #expect(opt.title == "Transcribe")
        #expect(opt.symbol == "waveform")
    }
}
