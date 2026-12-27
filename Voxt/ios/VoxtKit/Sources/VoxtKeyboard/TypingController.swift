import Foundation
import VoxtBridge
import VoxtDesign
import VoxtIME
#if os(iOS)
import UIKit
#endif

/// Stateful controller for the minimalist offline 26-key typing layer in `VoxtKeyboard`.
/// Lazily loads the `mmap` Chinese lexicon only when typing mode is used, provides native
/// iOS `UITextChecker` English auto-suggestions/corrections, supports spacebar cursor sliding,
/// and releases idle resources on iOS memory warnings.
@MainActor
public final class TypingController: ObservableObject {
    public enum InputLanguage: String, Equatable, Sendable {
        case chinese
        case english
    }

    public enum KeyboardLayer: Equatable, Sendable {
        case letters
        case numbers
        case symbols
    }

    public enum ShiftState: Equatable, Sendable {
        case off
        case once
        case capsLock
    }

    private enum LocalDefaultsKey {
        static let showXiaoheHints = "voxt.keyboard.local.showXiaoheHints"
        static let hapticsEnabled = "voxt.keyboard.local.hapticsEnabled"
    }

    @Published public var inputLanguage: InputLanguage = .chinese
    @Published public var chineseScheme: ChineseInputScheme = .xiaohe
    @Published public var showXiaoheHints: Bool = true
    @Published public var hapticsEnabled: Bool = true
    @Published public var layer: KeyboardLayer = .letters
    @Published public var shift: ShiftState = .off

    @Published public private(set) var preedit: String = ""
    @Published public private(set) var candidates: [IMECandidate] = []
    @Published public private(set) var associations: [String] = []
    @Published public private(set) var englishSuggestions: [String] = []
    @Published public var expandedCandidates: Bool = false

    private let input: TextInput
    private let userFrequencyURL: URL?
    private let providedLexicon: BinaryLexicon?
    private let defaults: UserDefaults
    private var engine: ChineseIMEEngine?
    private var lastShiftTap: Date?
    private var lastSpaceTap: Date?
    public var onPreferenceChange: ((_ showXiaoheHints: Bool, _ hapticsEnabled: Bool) -> Void)?
    #if os(iOS)
    private lazy var textChecker = UITextChecker()
    #endif

    public var isComposing: Bool {
        !(engine?.isEmpty ?? true)
    }

    public init(
        input: TextInput,
        userFrequencyURL: URL? = nil,
        lexicon: BinaryLexicon? = nil,
        preference: KeyboardTypingPreference = KeyboardTypingPreference(),
        hasSharedPreference: Bool = true,
        defaults: UserDefaults = .standard
    ) {
        self.input = input
        self.userFrequencyURL = userFrequencyURL
        self.providedLexicon = lexicon
        self.defaults = defaults
        if hasSharedPreference {
            apply(preference: preference)
        } else {
            let localHints = defaults.object(forKey: LocalDefaultsKey.showXiaoheHints) as? Bool
            let localHaptics = defaults.object(forKey: LocalDefaultsKey.hapticsEnabled) as? Bool
            var effective = preference
            if let localHints { effective.showXiaoheHints = localHints }
            if let localHaptics { effective.hapticsEnabled = localHaptics }
            apply(preference: effective)
        }
    }

    public func apply(preference: KeyboardTypingPreference) {
        let mapped: ChineseInputScheme = preference.chineseScheme == .pinyin ? .pinyin : .xiaohe
        if chineseScheme != mapped {
            chineseScheme = mapped
            engine?.scheme = mapped
            syncComposingState()
        }
        if showXiaoheHints != preference.showXiaoheHints {
            showXiaoheHints = preference.showXiaoheHints
        }
        if hapticsEnabled != preference.hapticsEnabled {
            hapticsEnabled = preference.hapticsEnabled
        }
        VoxtHaptics.isEnabled = preference.hapticsEnabled
    }

    /// Toggles between Xiaohe Shuangpin and Full Pinyin directly from the keyboard bar.
    public func toggleChineseScheme() {
        let next: ChineseInputScheme = chineseScheme == .xiaohe ? .pinyin : .xiaohe
        chineseScheme = next
        engine?.scheme = next
        syncComposingState()
    }

    /// Toggles Xiaohe keycap hints locally (e.g. long-pressing the Xiaohe badge).
    public func toggleXiaoheHints() {
        showXiaoheHints.toggle()
        defaults.set(showXiaoheHints, forKey: LocalDefaultsKey.showXiaoheHints)
        onPreferenceChange?(showXiaoheHints, hapticsEnabled)
    }

    /// Toggles keyboard haptic feedback locally.
    public func toggleHaptics() {
        hapticsEnabled.toggle()
        VoxtHaptics.isEnabled = hapticsEnabled
        defaults.set(hapticsEnabled, forKey: LocalDefaultsKey.hapticsEnabled)
        onPreferenceChange?(showXiaoheHints, hapticsEnabled)
    }

    /// Toggles between Chinese and English typing; commits any active composition first.
    public func toggleInputLanguage() {
        commitPendingRawOrBest(preferRaw: false)
        inputLanguage = (inputLanguage == .chinese) ? .english : .chinese
        layer = .letters
        shift = .off
        associations = []
        englishSuggestions = []
        expandedCandidates = false
        if inputLanguage == .english {
            updateEnglishAutoShift()
            refreshEnglishSuggestions()
        }
    }

    public func setLayer(_ newLayer: KeyboardLayer) {
        if newLayer != .letters {
            commitPendingRawOrBest(preferRaw: false)
        }
        layer = newLayer
        expandedCandidates = false
    }

    public func tapShift() {
        if inputLanguage == .chinese && isComposing {
            if let eng = ensureEngine(), eng.type("'") {
                syncComposingState()
            }
            return
        }
        let now = Date()
        switch shift {
        case .off:
            shift = .once
        case .once:
            if let last = lastShiftTap, now.timeIntervalSince(last) < 0.35 {
                shift = .capsLock
            } else {
                shift = .off
            }
        case .capsLock:
            shift = .off
        }
        lastShiftTap = now
    }

    /// Handles a lowercase ASCII letter key tap (`a`-`z`).
    public func tapLetter(_ lower: String) {
        guard let ch = lower.first else { return }
        lastSpaceTap = nil
        if inputLanguage == .chinese && layer == .letters {
            if let eng = ensureEngine(), eng.type(ch) {
                associations = []
                englishSuggestions = []
                syncComposingState()
                return
            }
        }
        let text = (shift == .off) ? lower : lower.uppercased()
        input.insertText(text)
        if shift == .once {
            shift = .off
        }
        associations = []
        refreshEnglishSuggestions()
    }

    /// Handles a direct symbol, digit, or punctuation key tap.
    public func tapSymbol(_ text: String) {
        lastSpaceTap = nil
        commitPendingRawOrBest(preferRaw: false)
        input.insertText(text)
        associations = []
        englishSuggestions = []
        if layer != .letters && text == " " {
            layer = .letters
        }
        if inputLanguage == .english {
            updateEnglishAutoShift()
        }
    }

    /// Handles Space bar: commits top candidate while composing, supports double-space period in English,
    /// otherwise inserts a space.
    public func tapSpace() {
        if let eng = engine, !eng.isEmpty {
            lastSpaceTap = nil
            let committed = eng.commitBest()
            if !committed.isEmpty {
                input.insertText(committed)
                refreshAssociations(after: committed)
            }
            syncComposingState()
            return
        }
        let now = Date()
        if inputLanguage == .english,
           let prev = lastSpaceTap,
           now.timeIntervalSince(prev) < 0.45,
           let before = input.documentContextBeforeInput,
           before.count >= 2,
           before.hasSuffix(" ") {
            let charBeforeSpace = before[before.index(before.endIndex, offsetBy: -2)]
            if charBeforeSpace.isLetter || charBeforeSpace.isNumber {
                input.deleteBackward()
                input.insertText(". ")
                lastSpaceTap = nil
                englishSuggestions = []
                shift = .once
                return
            }
        }
        lastSpaceTap = now
        input.insertText(" ")
        associations = []
        englishSuggestions = []
        if layer != .letters {
            layer = .letters
        }
        if inputLanguage == .english {
            updateEnglishAutoShift()
        }
    }

    /// Handles Return key: commits raw letters while composing (standard iOS Chinese IME behavior),
    /// otherwise inserts a newline.
    public func tapReturn() {
        lastSpaceTap = nil
        if let eng = engine, !eng.isEmpty {
            let raw = eng.commitRaw()
            if !raw.isEmpty {
                input.insertText(raw)
            }
            associations = []
            syncComposingState()
            return
        }
        input.insertText("\n")
        associations = []
        englishSuggestions = []
        if inputLanguage == .english {
            shift = .once
        }
    }

    /// Handles Backspace: deletes from composing buffer first, otherwise deletes from text field.
    public func tapBackspace() {
        lastSpaceTap = nil
        if let eng = engine, !eng.isEmpty {
            _ = eng.deleteBackward()
            syncComposingState()
            return
        }
        associations = []
        input.deleteBackward()
        if inputLanguage == .english {
            refreshEnglishSuggestions()
            updateEnglishAutoShift()
        }
    }

    /// Moves the caret horizontally (invoked when sliding across the Spacebar).
    public func moveCursor(by offset: Int) {
        guard offset != 0, !isComposing else { return }
        input.adjustTextPosition(byCharacterOffset: offset)
        associations = []
        englishSuggestions = []
    }

    /// Selects a Chinese candidate from the candidate strip or expanded grid.
    public func selectCandidate(_ candidate: IMECandidate) {
        guard let eng = engine else { return }
        let committed = eng.select(candidate)
        if !committed.isEmpty {
            input.insertText(committed)
            if eng.isEmpty {
                refreshAssociations(after: committed)
            }
        }
        syncComposingState()
    }

    /// Inserts a next-word Chinese association suggestion.
    public func selectAssociation(_ text: String) {
        guard !text.isEmpty else { return }
        input.insertText(text)
        refreshAssociations(after: text)
    }

    /// Replaces the current trailing English word with the chosen `UITextChecker` suggestion + space.
    public func selectEnglishSuggestion(_ suggestion: String) {
        guard !suggestion.isEmpty else { return }
        let trailing = currentEnglishToken()
        for _ in 0..<trailing.count {
            input.deleteBackward()
        }
        input.insertText(suggestion + " ")
        englishSuggestions = []
        shift = .off
    }

    /// Clears any active composition when focus moves to another text field or keyboard disappears.
    public func resetComposing() {
        engine?.clear()
        associations = []
        englishSuggestions = []
        lastSpaceTap = nil
        syncComposingState()
        if inputLanguage == .english {
            updateEnglishAutoShift()
        }
    }

    /// Commits any pending composing buffer before switching back to Voice mode.
    public func commitPendingForModeSwitch() {
        commitPendingRawOrBest(preferRaw: false)
    }

    /// Releases idle IME memory when iOS signals memory pressure.
    public func handleMemoryWarning() {
        if !isComposing {
            engine?.userFrequency.flush()
            engine = nil
            associations = []
            englishSuggestions = []
        }
    }

    // MARK: - Helpers

    private func ensureEngine() -> ChineseIMEEngine? {
        if let engine { return engine }
        guard let lexicon = providedLexicon ?? BinaryLexicon.bundled() else { return nil }
        let userStore = UserFrequencyStore(url: userFrequencyURL)
        let created = ChineseIMEEngine(lexicon: lexicon, scheme: chineseScheme, userFrequency: userStore)
        engine = created
        return created
    }

    private func commitPendingRawOrBest(preferRaw: Bool) {
        guard let eng = engine, !eng.isEmpty else { return }
        let text = preferRaw ? eng.commitRaw() : eng.commitBest()
        if !text.isEmpty {
            input.insertText(text)
        }
        syncComposingState()
    }

    private func syncComposingState() {
        guard let eng = engine, !eng.isEmpty else {
            preedit = ""
            candidates = []
            expandedCandidates = false
            return
        }
        preedit = eng.preedit
        candidates = eng.candidates(limit: expandedCandidates ? 60 : 24)
    }

    public func toggleExpandedCandidates() {
        guard isComposing else {
            expandedCandidates = false
            return
        }
        expandedCandidates.toggle()
        if let eng = engine {
            candidates = eng.candidates(limit: expandedCandidates ? 60 : 24)
        }
    }

    private func refreshAssociations(after text: String) {
        guard inputLanguage == .chinese, let eng = engine else {
            associations = []
            return
        }
        associations = eng.associations(after: text, limit: 10)
    }

    private func currentEnglishToken() -> String {
        guard let before = input.documentContextBeforeInput, !before.isEmpty else { return "" }
        var chars: [Character] = []
        for ch in before.reversed() {
            if ch.isASCII && (ch.isLetter || ch == "'") {
                chars.append(ch)
                if chars.count >= 32 { break }
            } else {
                break
            }
        }
        return String(chars.reversed())
    }

    private func updateEnglishAutoShift() {
        guard inputLanguage == .english, shift != .capsLock else { return }
        let before = input.documentContextBeforeInput ?? ""
        if before.isEmpty || before.hasSuffix("\n") {
            shift = .once
            return
        }
        let trimmed = before.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        if before.hasSuffix(" "), let last = trimmed.last, ".!?".contains(last) {
            shift = .once
        }
    }

    private func refreshEnglishSuggestions() {
        guard inputLanguage == .english else {
            englishSuggestions = []
            return
        }
        #if os(iOS)
        let token = currentEnglishToken()
        guard token.count >= 2 else {
            englishSuggestions = []
            return
        }
        let nsRange = NSRange(location: 0, length: (token as NSString).length)
        var results: [String] = []
        var seen: Set<String> = []
        let misspelled = textChecker.rangeOfMisspelledWord(in: token, range: nsRange, startingAt: 0, wrap: false, language: "en_US")
        if misspelled.location != NSNotFound,
           let guesses = textChecker.guesses(forWordRange: misspelled, in: token, language: "en_US") {
            for g in guesses.prefix(3) where seen.insert(g).inserted {
                results.append(g)
            }
        }
        if let completions = textChecker.completions(forPartialWordRange: nsRange, in: token, language: "en_US") {
            for c in completions.prefix(4) where c != token && seen.insert(c).inserted {
                results.append(c)
                if results.count >= 4 { break }
            }
        }
        englishSuggestions = Array(results.prefix(4))
        #else
        englishSuggestions = []
        #endif
    }
}
