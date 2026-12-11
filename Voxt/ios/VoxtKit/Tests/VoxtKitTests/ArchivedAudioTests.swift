import Foundation
import Testing
@testable import VoxtKit
@testable import VoxtUI

@Suite("Archived Audio & History Re-run")
struct ArchivedAudioTests {
    @MainActor
    @Test func archivedAudioSurvivesDeliveryExportsWAVSupportsRerunAndDeletesWithHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxt-pr7-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let core = FakeCore()
        core.answer = ProcessResult(text: "First pass", latencyMillis: 5)
        let recorder = FakeRecorder()
        recorder.seconds = 1.0
        let keys = MemoryKeyStore()
        let model = AppModel(core: core, keys: keys, recorder: recorder, directory: dir,
                             saveDelay: .milliseconds(5), microphoneAllowed: { true })
        let history = HistoryStore(directory: dir)
        var env = SessionEnvironment(core: core, recorder: recorder, keys: keys, history: history,
                                     speech: { _, _ in FakeSpeech("raw speech") }, microphoneAllowed: { true })
        env.takes = model.takes
        env.archiveDeliveredAudio = true
        let session = VoiceSession(environment: env) { AppSettings() }
        await session.start()
        session.stop()
        for _ in 0..<80 where session.state != SessionState.done {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.state == SessionState.done)
        model.reloadHistory()

        let saved = try #require(model.history.first)
        let audioID = try #require(saved.audioID)
        #expect(model.hasAudio(for: saved))
        #expect(model.unsent.isEmpty, "archived recordings must not appear as unsent failures")
        let wavURL = try #require(model.exportAudioWAV(for: saved))
        let wavData = try Data(contentsOf: wavURL)
        #expect(wavData.prefix(4) == Data("RIFF".utf8))

        core.answer = ProcessResult(text: "Re-polished with stronger model", latencyMillis: 5)
        let rerun = try await model.reprocessHistoryText(saved)
        #expect(rerun.result == "Re-polished with stronger model")

        model.deleteHistory([saved.id])
        #expect(!model.takes.hasAudio(audioID), "deleting history entry removes its archived audio")
    }
}
