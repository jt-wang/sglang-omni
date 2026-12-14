import Foundation
import VoxtBridge

/// Optional pluggable in-keyboard voice capture & transcription backend
/// (e.g. an isolated experimental WebKit bridge).
///
/// `KeyboardModel` depends ONLY on this minimal protocol and defaults to `nil`
/// (100% Route A via the container app). If the backend is unavailable, fails
/// to start, or fails mid-capture, `KeyboardModel` automatically falls back
/// to the standard container-app dictation session so dictation never gets stuck.
@MainActor
public protocol InKeyboardVoiceBackend: AnyObject {
    /// True only when the developer option is enabled and the current ASR
    /// configuration supports standalone in-keyboard capture.
    var isAvailable: Bool { get }

    /// Starts capturing audio directly in the keyboard extension.
    /// Returns `false` if unavailable so the caller immediately falls back to Route A.
    /// If capture fails asynchronously after returning `true` (e.g. permission denied
    /// or iOS blocking capture), invokes `onFailure` so the caller falls back cleanly.
    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool

    /// Stops capture immediately (releasing the microphone hardware), processes
    /// the recorded audio for `feature`, and delivers the final text or an error.
    func finish(
        feature: DictationFeature,
        onComplete: @escaping @MainActor (Result<String, Error>) -> Void
    )

    /// Immediately stops capture and discards any in-flight work.
    func cancel()

    /// Tears down any lazily allocated resources (e.g. when the toggle is turned off).
    func teardown()

    /// Optional live transcript updates while capturing in-keyboard.
    func setPartialHandler(_ handler: (@MainActor (String) -> Void)?)

    /// Synchronously returns any 16 kHz mono PCM16 audio buffered so far during an
    /// active capture (used to preserve audio seamlessly across keyboard dismiss/resume).
    func snapshotCapturedPCM() -> Data

    /// Prepends previously captured 16 kHz mono PCM16 audio onto the next recording
    /// so resuming after a brief keyboard dismiss loses zero speech.
    func prependPrefixPCM(_ pcm: Data)

    /// Prepends already-streamed ASR transcript from before a brief keyboard dismiss
    /// so resuming stays on the fast realtime streaming path instead of re-uploading
    /// multi-megabyte WAV audio.
    func prependPrefixTranscript(_ text: String)
}

public extension InKeyboardVoiceBackend {
    func setPartialHandler(_ handler: (@MainActor (String) -> Void)?) {}
    func snapshotCapturedPCM() -> Data { Data() }
    func prependPrefixPCM(_ pcm: Data) {}
    func prependPrefixTranscript(_ text: String) {}
}
