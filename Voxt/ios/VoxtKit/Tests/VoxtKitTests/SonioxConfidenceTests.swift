import Foundation
import Testing
import VoxtBridge
@testable import VoxtKeyboard
@testable import VoxtKit

@Suite("Soniox Token Confidence Diagnostics")
struct SonioxConfidenceTests {
    private func makeSonioxStreamer() throws -> KeyboardRealtimeStreamer {
        let cfg = ExperimentalKeyboardMicConfig(
            enabled: true,
            speechEngine: "remote",
            speechPreset: "soniox",
            speechEndpoint: "wss://stt-rt.soniox.com/transcribe-websocket",
            speechModel: "stt-rt-v6",
            liveStreamingEnabled: true
        )
        let streamer = KeyboardRealtimeStreamer(
            config: cfg,
            apiKey: "test-placeholder",
            overrideURL: URL(string: "ws://127.0.0.1:1/ws")!,
            onPartial: { _, _ in }
        )
        return try #require(streamer)
    }

    @Test func parsesConfidenceAndTimestampsFromFinalSonioxTokens() throws {
        let streamer = try makeSonioxStreamer()
        let frame = """
        {
          "tokens": [
            {"text": "今", "is_final": true, "confidence": 0.98, "start_ms": 100, "end_ms": 240},
            {"text": "天", "is_final": true, "confidence": 0.54, "start_ms": 240, "end_ms": 380},
            {"text": "生", "is_final": true, "confidence": 0.91, "start_ms": 400, "end_ms": 520},
            {"text": "意", "is_final": true, "confidence": 0.61, "start_ms": 520, "end_ms": 680}
          ],
          "finished": true
        }
        """
        streamer.ingestServerEventForTesting(Data(frame.utf8))

        #expect(streamer.latestText == "今天生意")
        let stats = try #require(streamer.sonioxConfidenceStats)
        #expect(stats.tokenCount == 4)
        #expect(abs(stats.minConfidence - 0.54) < 0.0001)
        #expect(abs(stats.meanConfidence - ((0.98 + 0.54 + 0.91 + 0.61) / 4.0)) < 0.0001)
        #expect(stats.lowConfidenceTokens.count == 4)
        #expect(stats.lowConfidenceTokens[0].text == "天")
        #expect(stats.lowConfidenceTokens[0].startMs == 240)
        #expect(stats.lowConfidenceTokens[0].endMs == 380)
        #expect(stats.lowConfidenceTokens[1].text == "意")
        #expect(stats.lowConfidenceTokens[1].startMs == 520)
        #expect(stats.lowConfidenceTokens[1].endMs == 680)
        #expect(stats.lowConfidenceTokens[2].text == "生")
        #expect(stats.lowConfidenceTokens[3].text == "今")
    }

    @Test func ignoresMarkersAndNonFinalTokens() throws {
        let streamer = try makeSonioxStreamer()
        let frame1 = """
        {
          "tokens": [
            {"text": "声", "is_final": false, "confidence": 0.05, "start_ms": 100, "end_ms": 200},
            {"text": "音", "confidence": 0.08, "start_ms": 200, "end_ms": 300},
            {"text": "<end>", "is_final": true, "confidence": 0.01, "start_ms": 300, "end_ms": 310},
            {"text": "<fin>", "is_final": true, "confidence": 0.02, "start_ms": 310, "end_ms": 320}
          ]
        }
        """
        streamer.ingestServerEventForTesting(Data(frame1.utf8))
        #expect(streamer.sonioxConfidenceStats == nil)

        let frame2 = """
        {
          "tokens": [
            {"text": "好", "is_final": true, "confidence": 0.95, "start_ms": 400, "end_ms": 500},
            {"text": "<end>", "is_final": true, "confidence": 0.01}
          ],
          "finished": true
        }
        """
        streamer.ingestServerEventForTesting(Data(frame2.utf8))
        let stats = try #require(streamer.sonioxConfidenceStats)
        #expect(stats.tokenCount == 1)
        #expect(abs(stats.minConfidence - 0.95) < 0.0001)
        #expect(abs(stats.meanConfidence - 0.95) < 0.0001)
        #expect(stats.lowConfidenceTokens.map(\.text) == ["好"])
    }

    @Test func handlesMissingConfidenceGracefully() throws {
        let streamer = try makeSonioxStreamer()
        let noConf = """
        {
          "tokens": [
            {"text": "你", "is_final": true},
            {"text": "好", "is_final": true, "start_ms": 100, "end_ms": 200}
          ]
        }
        """
        streamer.ingestServerEventForTesting(Data(noConf.utf8))
        #expect(streamer.latestText == "你好")
        #expect(streamer.sonioxConfidenceStats == nil)

        let mixed = """
        {
          "tokens": [
            {"text": "世", "is_final": true, "confidence": 0.80, "start_ms": 200, "end_ms": 300},
            {"text": "界", "is_final": true}
          ],
          "finished": true
        }
        """
        streamer.ingestServerEventForTesting(Data(mixed.utf8))
        #expect(streamer.latestText == "你好世界")
        let stats = try #require(streamer.sonioxConfidenceStats)
        #expect(stats.tokenCount == 1)
        #expect(abs(stats.minConfidence - 0.80) < 0.0001)
        #expect(abs(stats.meanConfidence - 0.80) < 0.0001)
        #expect(stats.lowConfidenceTokens.map(\.text) == ["世"])
    }

    @Test func enforcesTwentyTokenLowConfidenceCapWithDeterministicOrder() throws {
        let streamer = try makeSonioxStreamer()
        // 50 tokens with descending confidence from 0.99 down to 0.50 (0.01 step),
        // plus two tied lowest entries to assert deterministic ordering by start_ms.
        var tokensJSON: [String] = []
        var sum = 0.0
        for i in 0..<50 {
            let conf: Double
            if i == 10 {
                conf = 0.40
            } else if i == 30 {
                conf = 0.40
            } else {
                conf = Double(99 - i) / 100.0
            }
            sum += conf
            let start = i * 100
            let end = start + 80
            tokensJSON.append(
                "{\"text\":\"w\(i)\",\"is_final\":true,\"confidence\":\(String(format: "%.2f", conf)),\"start_ms\":\(start),\"end_ms\":\(end)}"
            )
        }
        let payload = "{\"tokens\":[\(tokensJSON.joined(separator: ","))],\"finished\":true}"
        streamer.ingestServerEventForTesting(Data(payload.utf8))

        let stats = try #require(streamer.sonioxConfidenceStats)
        #expect(stats.tokenCount == 50)
        #expect(abs(stats.minConfidence - 0.40) < 0.0001)
        #expect(abs(stats.meanConfidence - (sum / 50.0)) < 0.0001)
        #expect(stats.lowConfidenceTokens.count == 20)
        #expect(stats.lowConfidenceTokens[0].text == "w10")
        #expect(stats.lowConfidenceTokens[0].startMs == 1000)
        #expect(stats.lowConfidenceTokens[1].text == "w30")
        #expect(stats.lowConfidenceTokens[1].startMs == 3000)
        // Verify strictly non-decreasing confidence order across all 20 entries.
        for i in 1..<stats.lowConfidenceTokens.count {
            #expect(stats.lowConfidenceTokens[i - 1].confidence <= stats.lowConfidenceTokens[i].confidence)
        }
    }

    @Test func compactDiagnosticDetailRespects500CharLimitAndTextPrivacyFlag() throws {
        var acc = SonioxConfidenceAccumulator()
        for i in 0..<25 {
            acc.record(
                text: "segment_\(i)_longword",
                confidence: Double(50 + i) / 100.0,
                startMs: i * 250,
                endMs: i * 250 + 200
            )
        }
        let stats = try #require(acc.snapshot())
        #expect(stats.lowConfidenceTokens.count == 20)

        let redacted = stats.compactDiagnosticDetail(includeText: false)
        #expect(redacted.count <= 500)
        #expect(!redacted.contains("segment_"))
        let parsedRedacted = try #require(SonioxConfidenceStats.parseDiagnosticDetail(redacted))
        #expect(parsedRedacted.tokenCount == 25)
        #expect(abs(parsedRedacted.minConfidence - 0.50) < 0.001)
        #expect(!parsedRedacted.lowConfidenceTokens.isEmpty)
        #expect(parsedRedacted.lowConfidenceTokens.allSatisfy { $0.text.isEmpty })

        let detailed = stats.compactDiagnosticDetail(includeText: true)
        #expect(detailed.count <= 500)
        let parsedDetailed = try #require(SonioxConfidenceStats.parseDiagnosticDetail(detailed))
        #expect(parsedDetailed.tokenCount == 25)
        #expect(abs(parsedDetailed.minConfidence - 0.50) < 0.001)
        #expect(parsedDetailed.lowConfidenceTokens.first?.text == "segment_0_longword")
        #expect(parsedDetailed.lowConfidenceTokens.count <= 20)
    }

    @Test func exportBundleIncludesSonioxConfidenceInEvalSampleAndAnonymizes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxt-soniox-conf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var acc = SonioxConfidenceAccumulator()
        acc.record(text: "声", confidence: 0.58, startMs: 100, endMs: 220)
        acc.record(text: "user@example.com", confidence: 0.62, startMs: 300, endMs: 500)
        acc.record(text: "好", confidence: 0.96, startMs: 520, endMs: 650)
        let stats = try #require(acc.snapshot())
        let detail = stats.compactDiagnosticDetail(includeText: true)

        let base = Date(timeIntervalSince1970: 1_765_020_000)
        let kb: [DictationChannel.KeyboardDiagnosticEntry] = [
            .init(timestamp: base.addingTimeInterval(-3), event: "kb.webkit.start", detail: ""),
            .init(timestamp: base, event: "kb.webkit.audio", detail: "rawMs=3000 p10=-60.0 p90=-25.0 snr=35.0 clipped=0"),
            .init(timestamp: base, event: "kb.webkit.timing", detail: "path=realtime codec=stream wsMs=120 turns=1 headStart=miss stopToAudioMs=40 wavKB=0 asrMs=310 llmMs=0 llmStatus=off llmModel=none totalStopMs=350"),
            .init(timestamp: base, event: "kb.webkit.soniox_conf", detail: detail),
            .init(timestamp: base, event: "kb.webkit.text", detail: "raw=声 user@example.com 好 | out=声 user@example.com 好"),
        ]

        let log = DiagnosticsLog(maxEvents: 50, audioComparisonDir: root.appendingPathComponent("audio"))
        log.setConfig(DiagnosticsConfig(enabled: true, includeTextContent: true, includeAudioDiagnostics: false))

        let zipURL = try log.exportBundle(
            appVersion: "1.0.0",
            build: "167",
            speechSummary: "Soniox",
            llmSummary: "none",
            keyboardEvents: kb,
            anonymize: true,
            now: base.addingTimeInterval(10),
            to: root.appendingPathComponent("out")
        )

        let evalJSON = try readZipEntry(named: "eval_samples.json", from: zipURL)
        let bundle = try JSONDecoder().decode(DiagnosticsEvalBundle.self, from: evalJSON)
        #expect(bundle.samples.count == 1)
        let exported = try #require(bundle.samples[0].sonioxConfidence)
        #expect(exported.tokenCount == 3)
        #expect(abs(exported.minConfidence - 0.58) < 0.001)
        #expect(exported.lowConfidenceTokens.count == 3)
        #expect(exported.lowConfidenceTokens[0].text == "声")
        #expect(exported.lowConfidenceTokens[1].text == "[EMAIL]")

        let reportText = String(decoding: try readZipEntry(named: "report.txt", from: zipURL), as: UTF8.self)
        #expect(reportText.contains("kb.webkit.soniox_conf"))
        #expect(!reportText.contains("user@example.com"))
    }

    private func readZipEntry(named target: String, from url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        func u16(_ o: Int) -> UInt16 { UInt16(data[o]) | (UInt16(data[o + 1]) << 8) }
        func u32(_ o: Int) -> UInt32 {
            UInt32(data[o]) | (UInt32(data[o + 1]) << 8) | (UInt32(data[o + 2]) << 16) | (UInt32(data[o + 3]) << 24)
        }
        let eocd = data.count - 22
        let count = Int(u16(eocd + 10))
        var cursor = Int(u32(eocd + 16))
        for _ in 0..<count {
            let compSize = Int(u32(cursor + 20))
            let nameLen = Int(u16(cursor + 28))
            let extraLen = Int(u16(cursor + 30))
            let commentLen = Int(u16(cursor + 32))
            let localOffset = Int(u32(cursor + 42))
            let name = String(decoding: data.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen)), as: UTF8.self)
            cursor += 46 + nameLen + extraLen + commentLen
            if name == target {
                let lNameLen = Int(u16(localOffset + 26))
                let lExtraLen = Int(u16(localOffset + 28))
                let start = localOffset + 30 + lNameLen + lExtraLen
                return data.subdata(in: start..<(start + compSize))
            }
        }
        throw CocoaError(.fileReadNoSuchFile)
    }
}
