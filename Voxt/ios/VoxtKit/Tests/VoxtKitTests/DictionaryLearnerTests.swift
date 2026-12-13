import Foundation
import Testing
@testable import VoxtBridge
@testable import VoxtKeyboard
@testable import VoxtKit
@testable import VoxtUI

struct DictionaryLearnerTests {

    // MARK: - Core Correction Extraction

    @Test func detectsChineseBrandCorrection() {
        let suggestion = DictionaryLearner.detectCorrection(
            original: "马克斯语音输入法",
            edited: "Voxt 语音输入法"
        )
        #expect(suggestion == DictionarySuggestion(term: "Voxt", alias: "马克斯"))
    }

    @Test func detectsMixedScriptMiddleCorrection() {
        let suggestion = DictionaryLearner.detectCorrection(
            original: "今天用客来德写代码效率很高",
            edited: "今天用 Claude 写代码效率很高"
        )
        #expect(suggestion == DictionarySuggestion(term: "Claude", alias: "客来德"))
    }

    @Test func detectsEnglishCasingExpansionAcrossWordBoundary() {
        let suggestion = DictionaryLearner.detectCorrection(
            original: "I use voxt every day",
            edited: "I use Voxt every day"
        )
        #expect(suggestion == DictionarySuggestion(term: "Voxt", alias: "voxt"))
    }

    @Test func detectsEnglishTechnicalTermSpellingCorrection() {
        let suggestion = DictionaryLearner.detectCorrection(
            original: "Deploy the service on kuber netes cluster",
            edited: "Deploy the service on Kubernetes cluster"
        )
        #expect(suggestion == DictionarySuggestion(term: "Kubernetes", alias: "kuber netes"))
    }

    @Test func detectsMultiEditInOnePassPreferringBrandTerm() {
        // Real shopping-mall regression: user corrects both "马克斯" -> "Voxt" and "说法" -> "输入法" in one edit.
        let suggestion = DictionaryLearner.detectCorrection(
            original: "马克斯语音说法",
            edited: "Voxt 语音输入法"
        )
        #expect(suggestion == DictionarySuggestion(term: "Voxt", alias: "马克斯"))
    }

    @Test func detectsShortStandaloneTermCorrection() {
        let suggestion = DictionaryLearner.detectCorrection(
            original: "马克斯",
            edited: "Voxt"
        )
        #expect(suggestion == DictionarySuggestion(term: "Voxt", alias: "马克斯"))
    }

    // MARK: - False Positive Guards

    @Test func rejectsFullSentenceRewrite() {
        let suggestion = DictionaryLearner.detectCorrection(
            original: "今天天气非常好我们去公园散步吧顺便买杯咖啡",
            edited: "明天下午三点开项目进度评审会请大家准时参加"
        )
        #expect(suggestion == nil)
    }

    @Test func rejectsPureDeletionOrPureInsertion() {
        #expect(DictionaryLearner.detectCorrection(original: "打开 Voxt 设置", edited: "打开设置") == nil)
        #expect(DictionaryLearner.detectCorrection(original: "打开设置", edited: "打开 Voxt 设置") == nil)
    }

    @Test func rejectsPurePunctuationAndNumbers() {
        #expect(DictionaryLearner.detectCorrection(original: "你好世界。", edited: "你好世界！") == nil)
        #expect(DictionaryLearner.detectCorrection(original: "今天花了 120 元", edited: "今天花了 150 元") == nil)
    }

    @Test func rejectsAlreadyLearnedPairButAllowsNewAliasForExistingTerm() {
        let known = [KnownDictionaryTerm(term: "Voxt", aliases: ["沃克斯"])]

        // Already known (term, alias) -> nil
        #expect(DictionaryLearner.detectCorrection(
            original: "沃克斯语音输入法",
            edited: "Voxt 语音输入法",
            knownTerms: known
        ) == nil)

        // Exact term already saved, casing-only edit -> nil
        #expect(DictionaryLearner.detectCorrection(
            original: "I use voxt daily",
            edited: "I use Voxt daily",
            knownTerms: known
        ) == nil)

        // Brand-new misrecognised alias for existing term -> suggested!
        let suggestion = DictionaryLearner.detectCorrection(
            original: "马克斯语音输入法",
            edited: "Voxt 语音输入法",
            knownTerms: known
        )
        #expect(suggestion == DictionarySuggestion(term: "Voxt", alias: "马克斯"))
    }

    // MARK: - Field / Cross-Keyboard Detection

    @Test func detectsCorrectionAfterSwitchingAwayAndBack() {
        let now = Date()
        let docID = UUID().uuidString
        let tracked = TrackedInsertion(
            text: "马克斯语音输入法",
            prefixAnchor: DictionaryLearner.makePrefixAnchor(from: "我正在测试"),
            documentID: docID,
            insertedAt: now
        )

        let suggestion = DictionaryLearner.detectCorrectionInField(
            tracked: tracked,
            beforeCaret: "我正在测试Voxt 语音输入法",
            afterCaret: "",
            currentDocumentID: docID,
            now: now.addingTimeInterval(15)
        )
        #expect(suggestion == DictionarySuggestion(term: "Voxt", alias: "马克斯"))
    }

    @Test func rejectsExpiredOrDifferentDocumentCorrection() {
        let now = Date()
        let tracked = TrackedInsertion(
            text: "马克斯语音输入法",
            prefixAnchor: "",
            documentID: "doc-A",
            insertedAt: now
        )

        // Different field
        #expect(DictionaryLearner.detectCorrectionInField(
            tracked: tracked,
            beforeCaret: "Voxt 语音输入法",
            afterCaret: "",
            currentDocumentID: "doc-B",
            now: now.addingTimeInterval(10)
        ) == nil)

        // Expired (> 5 minutes)
        #expect(DictionaryLearner.detectCorrectionInField(
            tracked: tracked,
            beforeCaret: "Voxt 语音输入法",
            afterCaret: "",
            currentDocumentID: "doc-A",
            now: now.addingTimeInterval(360)
        ) == nil)
    }

    // MARK: - End-to-End Keyboard -> App Group Channel -> AppModel Learning

    @Test @MainActor func keyboardCrossSwitchEditLearnsIntoAppModelDictionary() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxt-learn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let channel = DictationChannel(directory: dir.appendingPathComponent("Dictation", isDirectory: true), name: "test.learn.\(UUID().uuidString)")
        let docID = UUID()

        final class MockField: TextInput {
            var isReadyForInput = true
            var documentIdentifier: UUID?
            var documentContextBeforeInput: String?
            var documentContextAfterInput: String?
            var selectedText: String?

            func insertText(_ text: String) {
                documentContextBeforeInput = (documentContextBeforeInput ?? "") + text
            }

            func deleteBackward() {
                guard var before = documentContextBeforeInput, !before.isEmpty else { return }
                before.removeLast()
                documentContextBeforeInput = before
            }
        }

        let field = MockField()
        field.documentIdentifier = docID
        field.documentContextBeforeInput = "测试："

        // Seed active host state with a freshly completed result.
        try channel.publish(DictationState(
            phase: .done,
            feature: .transcribe,
            result: "马克斯语音输入法",
            resultID: 1,
            command: 1,
            aliveUntil: Date().addingTimeInterval(30)
        ))

        let keyboard = KeyboardModel(channel: channel, input: field, openApp: { _ in })
        // Reset lastTyped by simulating a new result after keyboard init.
        keyboard.appear()
        try channel.publish(DictationState(
            phase: .done,
            feature: .transcribe,
            result: "马克斯语音输入法",
            resultID: 2,
            command: 2,
            aliveUntil: Date().addingTimeInterval(30)
        ))
        keyboard.refresh(checkLanguage: false)
        #expect(field.documentContextBeforeInput == "测试：马克斯语音输入法")
        #expect(keyboard.dictionarySuggestion == nil)

        // User switches away to Apple's system keyboard, edits "马克斯" -> "Voxt ", and switches back!
        keyboard.disappear()
        field.documentContextBeforeInput = "测试：Voxt 语音输入法"
        keyboard.appear()

        #expect(keyboard.dictionarySuggestion == DictionarySuggestion(term: "Voxt", alias: "马克斯"))

        // User taps "Add to Dictionary" on the keyboard pill.
        keyboard.acceptDictionarySuggestion()
        #expect(keyboard.dictionarySuggestion == nil)
        #expect(keyboard.learnedDictionaryTerm == "Voxt")

        // Container app ingests the queued suggestion and persists Term(term: "Voxt", aliases: ["马克斯"]).
        let app = AppModel(
            core: FakeCore(),
            keys: MemoryKeyStore(),
            recorder: FakeRecorder(),
            directory: dir.appendingPathComponent("App", isDirectory: true),
            channel: channel,
            microphoneAllowed: { true }
        )

        #expect(app.settings.dictionary.enabled == true)
        #expect(app.settings.dictionary.terms.contains(Term(term: "Voxt", aliases: ["马克斯"])))
        #expect(channel.knownTerms().contains(KnownDictionaryTerm(term: "Voxt", aliases: ["马克斯"])))

        // Learning another alias for the same term merges cleanly instead of duplicating "Voxt".
        app.learnDictionarySuggestion(DictionarySuggestion(term: "Voxt", alias: "沃克斯"))
        let voxtTerms = app.settings.dictionary.terms.filter { $0.term == "Voxt" }
        #expect(voxtTerms.count == 1)
        #expect(voxtTerms.first?.aliases == ["马克斯", "沃克斯"])
    }
}
