import SwiftUI
import Testing
@testable import VoxtDesign

/// Verifies all 8 selectable component families in `VoxtDesign`.
@Suite struct VoxtDesignComponentsTests {
    @Test func buttonRolesAndSizesCoverCatalogAndHIGTouchTargets() {
        #expect(VoxtButtonRole.allCases.contains(.glass))
        #expect(VoxtButtonRole.allCases.contains(.glassProminent))
        #expect(VoxtButtonSize.regular.minHeight >= VoxtSpacing.touchTarget)
        #expect(VoxtButtonSize.large.minHeight >= VoxtSpacing.touchTarget)
        #expect(VoxtButtonSize.compact.minHeight < VoxtButtonSize.regular.minHeight)
    }

    @Test func surfaceAndControlVariantsAreComplete() {
        #expect(VoxtCardSurface.allCases == [.filled, .outlined, .elevated, .glass])
        #expect(VoxtSegmentedStyle.allCases == [.pill, .glass])
        #expect(VoxtChipStyle.allCases == [.glass, .subtle, .outlined])
        #expect(VoxtIconButtonStyle.allCases == [.glass, .subtle, .elevated, .ink])
        #expect(VoxtMicOrbStyle.allCases == [.monochrome, .glassRing, .compact])
        #expect(VoxtWaveformVariant.allCases == [.bars, .mini])
        #expect(VoxtKeyStyle.allCases == [.standard, .prominent, .ink])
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
