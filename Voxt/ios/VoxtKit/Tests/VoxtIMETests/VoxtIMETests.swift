import Foundation
import Testing
import VoxtBridge
import VoxtDesign
import VoxtIME
import VoxtKeyboard

@Suite struct VoxtIMETests {
    @MainActor
    private final class FakeInput: TextInput {
        var documentIdentifier: UUID? = UUID()
        var buffer = ""
        var cursorOffset = 0
        var lastCursorAdjustment = 0
        var totalCursorAdjustments: [Int] = []

        var documentContextBeforeInput: String? {
            buffer.isEmpty ? nil : buffer
        }
        var documentContextAfterInput: String? { nil }
        var selectedText: String? { nil }

        func insertText(_ text: String) {
            buffer += text
            cursorOffset += text.count
        }

        func deleteBackward() {
            if !buffer.isEmpty {
                buffer.removeLast()
                cursorOffset = max(0, cursorOffset - 1)
            }
        }

        func adjustTextPosition(byCharacterOffset offset: Int) {
            lastCursorAdjustment = offset
            totalCursorAdjustments.append(offset)
            cursorOffset = max(0, min(buffer.count, cursorOffset + offset))
        }
    }

    private static func makeEngine(scheme: ChineseInputScheme = .xiaohe) throws -> ChineseIMEEngine {
        let lexicon = try #require(BinaryLexicon.bundled(), "voxt-ime-zh.dat must be generated/bundled in VoxtIME")
        return ChineseIMEEngine(lexicon: lexicon, scheme: scheme)
    }

    @Test func bundledLexiconLoadsAndHasExpectedScale() throws {
        let lexicon = try #require(BinaryLexicon.bundled())
        #expect(lexicon.syllables.count >= 400)
        #expect(lexicon.keyCount > 50_000)
        #expect(lexicon.entryCount > 80_000)
        #expect(lexicon.assocKeyCount > 5_000)
    }

    @Test func xiaoheShuangpinDecodesEverydaySentences() throws {
        let engine = try Self.makeEngine(scheme: .xiaohe)
        let cases: [(String, String)] = [
            ("nihc", "你好"),
            ("womfjbtmquiifj", "我们今天去吃饭"),
            ("jbtmtmqivfhc", "今天天气真好"),
            ("bwjkuhhd", "北京上海"),
            ("ulpb", "双拼"),
            ("woxlgwvegexlmutige", "我想给这个项目提个"),
            ("wovgzduhbj", "我正在上班"),
            ("womfyiqiquxtxi", "我们一起去学习"),
            ("qkwfvegejmpjhcysma", "请问这个键盘好用吗"),
            ("yuybuuru", "语音输入"),
            ("uurufaybqk", "输入法引擎"),
            ("rfgsving", "人工智能"),
            ("lvyz", "旅游"),
            ("aihc", "爱好"),
            ("adhc", "爱好"),
            ("ahgv", "昂贵"),
            ("xpxp", "谢谢"),
            ("mktm", "明天"),
            ("uijm", "时间"),
            ("gszo", "工作"),
        ]
        for (keys, expected) in cases {
            engine.clear()
            for ch in keys {
                #expect(engine.type(ch))
            }
            #expect(engine.bestConversion == expected, "Xiaohe \(keys) -> \(engine.bestConversion), expected \(expected)")
        }
    }

    @Test func fullPinyinDecodesPhrasesAndAbbreviations() throws {
        let engine = try Self.makeEngine(scheme: .pinyin)
        let cases: [(String, String)] = [
            ("nihao", "你好"),
            ("shuangpin", "双拼"),
            ("zhongguo", "中国"),
            ("jintian", "今天"),
            ("xi'an", "西安"),
            ("beijing", "北京"),
            ("jianpan", "键盘"),
        ]
        for (keys, expected) in cases {
            engine.clear()
            for ch in keys {
                #expect(engine.type(ch))
            }
            #expect(engine.bestConversion == expected, "Pinyin \(keys) -> \(engine.bestConversion), expected \(expected)")
        }

        // Initial abbreviation: "zg" should include "中国"
        engine.clear()
        _ = engine.type("z")
        _ = engine.type("g")
        let texts = engine.candidates(limit: 15).map(\.text)
        #expect(texts.contains("中国"), "Abbreviation zg candidates: \(texts)")
    }

    @Test func partialCandidateSelectionAndUserFrequencyLearning() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let freqURL = dir.appendingPathComponent("freq.json")
        let lexicon = try #require(BinaryLexicon.bundled())
        let store = UserFrequencyStore(url: freqURL)
        let engine = ChineseIMEEngine(lexicon: lexicon, scheme: .xiaohe, userFrequency: store)

        for ch in "xnhe" { _ = engine.type(ch) }
        let cands = engine.candidates(limit: 30)
        if let xiaohe = cands.first(where: { $0.text == "小鹤" }) {
            _ = engine.select(xiaohe)
            #expect(engine.isEmpty)
            for ch in "xnhe" { _ = engine.type(ch) }
            _ = engine.select(xiaohe)
            for ch in "xnhe" { _ = engine.type(ch) }
            #expect(engine.bestConversion == "小鹤")
        }

        let reloaded = UserFrequencyStore(url: freqURL)
        let boosted = reloaded.entries(forSyllableKey: "xiao he")
        #expect(!boosted.isEmpty)
    }

    @Test func associationsReturnRelevantContinuations() throws {
        let engine = try Self.makeEngine(scheme: .xiaohe)
        let next = engine.associations(after: "今天", limit: 8)
        #expect(!next.isEmpty)
    }

    @Test @MainActor func typingControllerHandlesXiaoheEnglishAndAutoFeatures() throws {
        let fake = FakeInput()
        let controller = TypingController(
            input: fake,
            preference: KeyboardTypingPreference(defaultMode: .typing, chineseScheme: .xiaohe)
        )

        // Xiaohe compose + commit
        for ch in ["n", "i", "h", "c"] { controller.tapLetter(ch) }
        #expect(controller.isComposing)
        #expect(controller.candidates.first?.text == "你好")
        controller.tapSpace()
        #expect(fake.buffer == "你好")
        #expect(!controller.isComposing)

        // Switch to English: non-empty Chinese buffer keeps shift off; manual shift capitalizes one letter
        controller.toggleInputLanguage()
        #expect(controller.shift == .off)
        controller.tapShift()
        controller.tapLetter("a")
        controller.tapLetter("b")
        #expect(fake.buffer == "你好Ab")

        // Double-space inserts ". " and enables sentence auto-capitalization
        controller.tapSpace()
        controller.tapSpace()
        #expect(fake.buffer == "你好Ab. ")
        #expect(controller.shift == .once)
        controller.tapLetter("h")
        controller.tapLetter("i")
        #expect(fake.buffer == "你好Ab. Hi")

        // Backspace deletes committed text when not composing
        controller.tapBackspace()
        #expect(fake.buffer == "你好Ab. H")

        // Spacebar cursor sliding delegates to TextInput
        controller.moveCursor(by: -2)
        controller.moveCursor(by: 1)
        #expect(fake.totalCursorAdjustments == [-2, 1])
    }

    @Test @MainActor func cursorSlidingIgnoredWhileComposing() {
        let fake = FakeInput()
        let controller = TypingController(
            input: fake,
            preference: KeyboardTypingPreference(defaultMode: .typing, chineseScheme: .xiaohe)
        )
        controller.tapLetter("n")
        controller.tapLetter("i")
        #expect(controller.isComposing)
        controller.moveCursor(by: -1)
        #expect(fake.totalCursorAdjustments.isEmpty)
    }

    @Test @MainActor func preferenceSyncControlsXiaoheHintsAndHaptics() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let channel = DictationChannel(directory: dir, name: "test.\(UUID().uuidString)")
        try channel.setTypingPreference(
            KeyboardTypingPreference(
                defaultMode: .typing,
                chineseScheme: .xiaohe,
                showXiaoheHints: false,
                hapticsEnabled: false
            )
        )

        let fake = FakeInput()
        let model = KeyboardModel(channel: channel, input: fake, openApp: { _ in })
        #expect(model.surfaceMode == .typing)
        #expect(model.typing.showXiaoheHints == false)
        #expect(model.typing.hapticsEnabled == false)
        #expect(VoxtHaptics.isEnabled == false)

        // Updating preference in channel syncs immediately on appear()
        try channel.setTypingPreference(
            KeyboardTypingPreference(
                defaultMode: .typing,
                chineseScheme: .xiaohe,
                showXiaoheHints: true,
                hapticsEnabled: true
            )
        )
        model.appear()
        #expect(model.typing.showXiaoheHints == true)
        #expect(model.typing.hapticsEnabled == true)
        #expect(VoxtHaptics.isEnabled == true)

        // Direct keyboard toggle updates both controller and channel without reverting on refresh
        model.typing.toggleXiaoheHints()
        #expect(model.typing.showXiaoheHints == false)
        #expect(channel.typingPreference().showXiaoheHints == false)
        model.appear()
        #expect(model.typing.showXiaoheHints == false)

        // Restore global haptics flag for other tests
        VoxtHaptics.isEnabled = true
    }

    @Test @MainActor func memoryWarningReleasesIdleEngineAndPreservesActiveComposition() {
        let fake = FakeInput()
        let controller = TypingController(
            input: fake,
            preference: KeyboardTypingPreference(defaultMode: .typing, chineseScheme: .xiaohe)
        )

        // Active composition must survive memory warning
        controller.tapLetter("n")
        controller.tapLetter("i")
        controller.handleMemoryWarning()
        #expect(controller.isComposing)
        controller.tapLetter("h")
        controller.tapLetter("c")
        #expect(controller.candidates.first?.text == "你好")

        // Commit, then release idle engine, then verify seamless lazy reload
        controller.tapSpace()
        #expect(fake.buffer == "你好")
        controller.handleMemoryWarning()
        controller.tapLetter("u")
        controller.tapLetter("l")
        controller.tapLetter("p")
        controller.tapLetter("b")
        #expect(controller.candidates.first?.text == "双拼")
    }

    @Test func typingPreferenceBackwardCompatibleDecoding() throws {
        // Older persisted JSON without hapticsEnabled should decode cleanly with hapticsEnabled == true
        let legacyJSON = #"{"defaultMode":"typing","chineseScheme":"xiaohe","showXiaoheHints":false}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(KeyboardTypingPreference.self, from: legacyJSON)
        #expect(decoded.defaultMode == .typing)
        #expect(decoded.chineseScheme == .xiaohe)
        #expect(decoded.showXiaoheHints == false)
        #expect(decoded.hapticsEnabled == true)
    }
}
