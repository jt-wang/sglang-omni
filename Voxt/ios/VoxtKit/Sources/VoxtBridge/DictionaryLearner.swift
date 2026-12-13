import Foundation

/// A candidate correction detected when the user edits freshly dictated text,
/// pairing the user's intended `term` with the misrecognised `alias` it replaced.
public struct DictionarySuggestion: Codable, Equatable, Hashable, Sendable {
    public let term: String
    public let alias: String

    public init(term: String, alias: String) {
        self.term = term
        self.alias = alias
    }
}

/// Lightweight dictionary term summary synced to the App Group so the keyboard
/// extension never prompts to add a term/alias pair that is already learned.
public struct KnownDictionaryTerm: Codable, Equatable, Hashable, Sendable {
    public let term: String
    public let aliases: [String]

    public init(term: String, aliases: [String] = []) {
        self.term = term
        self.aliases = aliases
    }
}

/// Snapshot of the most recent keyboard insertion so edits made after switching
/// away to another keyboard and back can still be detected safely.
public struct TrackedInsertion: Codable, Equatable, Sendable {
    public let text: String
    public let prefixAnchor: String
    public let documentID: String?
    public let insertedAt: Date

    public init(text: String, prefixAnchor: String, documentID: String?, insertedAt: Date = Date()) {
        self.text = text
        self.prefixAnchor = prefixAnchor
        self.documentID = documentID
        self.insertedAt = insertedAt
    }
}

/// Pure, cross-platform edit-to-dictionary detector for Chinese, English, and
/// mixed-script dictations. Extracts concise word/phrase replacements while
/// rejecting full-sentence rewrites, pure deletions, pure numbers, and punctuation edits.
public enum DictionaryLearner {
    private static let maxSpanCharacters = 32
    private static let maxLatinWords = 3
    private static let anchorLength = 24

    /// Extracts a trailing anchor from the text preceding an insertion point.
    public static func makePrefixAnchor(from beforeInsertion: String?) -> String {
        guard let before = beforeInsertion, !before.isEmpty else { return "" }
        return String(before.suffix(anchorLength))
    }

    /// Detects a focused word/phrase replacement between `original` and `edited`.
    public static func detectCorrection(
        original: String,
        edited: String,
        knownTerms: [KnownDictionaryTerm] = []
    ) -> DictionarySuggestion? {
        let origTrimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let editTrimmed = edited.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !origTrimmed.isEmpty, !editTrimmed.isEmpty, origTrimmed != editTrimmed else {
            return nil
        }

        let origChars = Array(origTrimmed)
        let editChars = Array(editTrimmed)

        // 1. Common prefix length.
        var prefix = 0
        while prefix < origChars.count && prefix < editChars.count && origChars[prefix] == editChars[prefix] {
            prefix += 1
        }

        // 2. Common suffix length (without overlapping prefix).
        var suffix = 0
        while suffix < (origChars.count - prefix) &&
              suffix < (editChars.count - prefix) &&
              origChars[origChars.count - 1 - suffix] == editChars[editChars.count - 1 - suffix] {
            suffix += 1
        }

        // 3. Expand across partial Latin/ASCII word boundaries so "voxt" -> "Voxt"
        //    yields ("voxt", "Voxt") instead of ("v", "V"), while leaving CJK
        //    character boundaries crisp ("马克斯语音" -> "Voxt语音" yields "马克斯" -> "Voxt").
        while prefix > 0 && isASCIIWordChar(origChars[prefix - 1]) {
            let origNext = prefix < origChars.count ? origChars[prefix] : nil
            let editNext = prefix < editChars.count ? editChars[prefix] : nil
            if (origNext.map(isASCIIWordChar) ?? false) || (editNext.map(isASCIIWordChar) ?? false) {
                prefix -= 1
            } else {
                break
            }
        }
        while suffix > 0 && isASCIIWordChar(origChars[origChars.count - suffix]) {
            let origEnd = origChars.count - suffix
            let editEnd = editChars.count - suffix
            let origPrev = origEnd > prefix ? origChars[origEnd - 1] : nil
            let editPrev = editEnd > prefix ? editChars[editEnd - 1] : nil
            if (origPrev.map(isASCIIWordChar) ?? false) || (editPrev.map(isASCIIWordChar) ?? false) {
                suffix -= 1
            } else {
                break
            }
        }

        let origEnd = max(prefix, origChars.count - suffix)
        let editEnd = max(prefix, editChars.count - suffix)
        let rawAlias = String(origChars[prefix..<origEnd])
        let rawTerm = String(editChars[prefix..<editEnd])

        // If the user fixed two separate spans in one pass (e.g. "马克斯语音说法" -> "Voxt 语音输入法"),
        // split on the longest unchanged interior anchor and pick the strongest single-term edit.
        if let split = bestCandidateAcrossInteriorAnchor(rawAlias: rawAlias, rawTerm: rawTerm, knownTerms: knownTerms) {
            return split
        }

        // Require preserved surrounding context unless the whole dictated snippet
        // itself was a short single term/phrase (<= 14 chars).
        let preserved = prefix + suffix
        if preserved < 2 && origChars.count > 14 {
            return nil
        }

        let alias = cleanSpan(rawAlias)
        let term = cleanSpan(rawTerm)
        return validatedSuggestion(term: term, alias: alias, knownTerms: knownTerms)
    }

    /// Detects a correction inside a host text field using a previously saved `TrackedInsertion`.
    /// Works seamlessly even when the user switched to another keyboard to edit and switched back.
    public static func detectCorrectionInField(
        tracked: TrackedInsertion,
        beforeCaret: String?,
        afterCaret: String?,
        currentDocumentID: String?,
        now: Date = Date(),
        maxAge: TimeInterval = 300,
        knownTerms: [KnownDictionaryTerm] = []
    ) -> DictionarySuggestion? {
        guard now.timeIntervalSince(tracked.insertedAt) <= maxAge else { return nil }
        if let trackedDoc = tracked.documentID, let currentDoc = currentDocumentID, trackedDoc != currentDoc {
            return nil
        }
        let combined = (beforeCaret ?? "") + (afterCaret ?? "")
        guard !combined.isEmpty else { return nil }

        let candidate: String
        if !tracked.prefixAnchor.isEmpty, let range = combined.range(of: tracked.prefixAnchor, options: .backwards) {
            candidate = String(combined[range.upperBound...])
        } else {
            // Host text field may start at the dictation itself or only expose the current line.
            let maxWindow = tracked.text.count + maxSpanCharacters
            candidate = combined.count > maxWindow ? String(combined.suffix(maxWindow)) : combined
        }

        guard candidate != tracked.text else { return nil }
        return detectCorrection(original: tracked.text, edited: candidate, knownTerms: knownTerms)
    }

    // MARK: - Helpers

    private static let trimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".,!?;:()[]\"'“”‘’、，。！？；：（）【】"))

    private static let sentenceBoundarySet = CharacterSet(charactersIn: "\n\r。！？.!?")

    private static func cleanSpan(_ raw: String) -> String {
        raw.trimmingCharacters(in: trimSet)
    }

    private static func validatedSuggestion(
        term: String,
        alias: String,
        knownTerms: [KnownDictionaryTerm]
    ) -> DictionarySuggestion? {
        guard isValidCandidate(term: term, alias: alias) else {
            return nil
        }
        guard !isAlreadyLearned(term: term, alias: alias, knownTerms: knownTerms) else {
            return nil
        }
        return DictionarySuggestion(term: term, alias: alias)
    }

    private static func isAlreadyLearned(
        term: String,
        alias: String,
        knownTerms: [KnownDictionaryTerm]
    ) -> Bool {
        let lowerTerm = term.lowercased()
        let lowerAlias = alias.lowercased()
        for entry in knownTerms {
            let entryTerm = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard entryTerm.lowercased() == lowerTerm else { continue }
            // Exact term already exists and the edit was casing-only (e.g. "voxt" -> "Voxt").
            if lowerAlias == lowerTerm && entryTerm == term {
                return true
            }
            // Exact (term, alias) pair is already saved.
            if entry.aliases.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowerAlias }) {
                return true
            }
        }
        return false
    }

    /// When a single edit pass touches two non-adjacent words (separated by an unchanged
    /// interior anchor like "语音" or " the "), split on the longest shared anchor and
    /// return the highest-signal term suggestion (preferring proper nouns / Latin terms).
    private static func bestCandidateAcrossInteriorAnchor(
        rawAlias: String,
        rawTerm: String,
        knownTerms: [KnownDictionaryTerm]
    ) -> DictionarySuggestion? {
        let a = Array(rawAlias)
        let b = Array(rawTerm)
        guard a.count >= 4, b.count >= 4, a.count <= 96, b.count <= 96 else { return nil }

        // Dynamic programming for longest common contiguous substring.
        var bestLen = 0
        var bestAEnd = 0
        var bestBEnd = 0
        var prev = Array(repeating: 0, count: b.count + 1)
        var curr = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            for j in 1...b.count {
                if a[i - 1] == b[j - 1] {
                    let len = prev[j - 1] + 1
                    curr[j] = len
                    if len > bestLen {
                        bestLen = len
                        bestAEnd = i
                        bestBEnd = j
                    }
                } else {
                    curr[j] = 0
                }
            }
            swap(&prev, &curr)
            curr.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        }

        guard bestLen >= 2 else { return nil }
        let anchor = String(a[(bestAEnd - bestLen)..<bestAEnd])
        let trimmedAnchor = anchor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAnchor.isEmpty else { return nil }

        let anchorHasCJK = trimmedAnchor.unicodeScalars.contains(where: isCJKScalar)
        let minAnchorLen = anchorHasCJK ? 2 : 4
        guard trimmedAnchor.count >= minAnchorLen else { return nil }

        // Do not split inside an ASCII word.
        let aStart = bestAEnd - bestLen
        let bStart = bestBEnd - bestLen
        if aStart > 0 && isASCIIWordChar(a[aStart - 1]) && isASCIIWordChar(a[aStart]) { return nil }
        if bestAEnd < a.count && isASCIIWordChar(a[bestAEnd - 1]) && isASCIIWordChar(a[bestAEnd]) { return nil }
        if bStart > 0 && isASCIIWordChar(b[bStart - 1]) && isASCIIWordChar(b[bStart]) { return nil }
        if bestBEnd < b.count && isASCIIWordChar(b[bestBEnd - 1]) && isASCIIWordChar(b[bestBEnd]) { return nil }

        let leftAlias = cleanSpan(String(a[0..<aStart]))
        let leftTerm = cleanSpan(String(b[0..<bStart]))
        let rightAlias = cleanSpan(String(a[bestAEnd..<a.count]))
        let rightTerm = cleanSpan(String(b[bestBEnd..<b.count]))

        let candidates = [
            validatedSuggestion(term: leftTerm, alias: leftAlias, knownTerms: knownTerms),
            validatedSuggestion(term: rightTerm, alias: rightAlias, knownTerms: knownTerms),
        ].compactMap { $0 }

        guard !candidates.isEmpty else { return nil }
        return candidates.max { score($0) < score($1) }
    }

    private static func score(_ s: DictionarySuggestion) -> Int {
        var value = 0
        // Strongly prefer proper nouns / Latin / mixed-case brand & technical terms (e.g. "Voxt", "Claude", "Kubernetes").
        if s.term.unicodeScalars.contains(where: { $0.value >= 0x41 && $0.value <= 0x5A }) {
            value += 40
        }
        if s.term.unicodeScalars.contains(where: { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }) {
            value += 20
        }
        // Prefer multi-character terms over single-character edits.
        if s.term.count >= 2 && s.alias.count >= 2 {
            value += 15
        }
        // Slightly prefer shorter, crisper dictionary terms.
        value -= min(s.term.count, 16)
        return value
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) || (v >= 0x3040 && v <= 0x30FF) || (v >= 0xAC00 && v <= 0xD7AF)
    }

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || v == 0x2D || v == 0x5F
    }

    private static func isValidCandidate(term: String, alias: String) -> Bool {
        guard !term.isEmpty, !alias.isEmpty, term != alias else { return false }
        guard term.count <= maxSpanCharacters, alias.count <= maxSpanCharacters else { return false }
        guard term.rangeOfCharacter(from: sentenceBoundarySet) == nil,
              alias.rangeOfCharacter(from: sentenceBoundarySet) == nil else {
            return false
        }
        // Reject pure digits / punctuation / symbols.
        guard term.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }),
              alias.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
            return false
        }
        // Reject multi-word prose rewrites (allow up to 3 whitespace-separated tokens).
        let termWords = term.split(whereSeparator: { $0.isWhitespace })
        let aliasWords = alias.split(whereSeparator: { $0.isWhitespace })
        guard termWords.count <= maxLatinWords, aliasWords.count <= maxLatinWords else {
            return false
        }
        return true
    }
}
