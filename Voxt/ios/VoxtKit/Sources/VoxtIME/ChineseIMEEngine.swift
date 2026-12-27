import Foundation

/// A candidate produced by `ChineseIMEEngine`.
public struct IMECandidate: Equatable, Sendable {
    /// Chinese (or fallback ASCII) text to commit when selected.
    public let text: String
    /// Number of raw characters consumed from the start of the composing buffer.
    public let consumed: Int
    /// Canonical space-separated syllables for user-frequency learning (empty for raw fallback).
    public let syllableKey: String

    public init(text: String, consumed: Int, syllableKey: String = "") {
        self.text = text
        self.consumed = consumed
        self.syllableKey = syllableKey
    }
}

/// Pure-Swift offline Chinese IME engine supporting Xiaohe Shuangpin (小鹤双拼) and Full Pinyin (全拼).
///
/// Designed for iOS Keyboard Extensions: zero external dependencies, `mmap`-backed static lexicon,
/// Viterbi best-path phrase decoding, and optional local user frequency learning.
public final class ChineseIMEEngine: @unchecked Sendable {
    public static let maximumBufferLength = 64
    public static let defaultCandidateLimit = 30
    private static let partialPenalty = 1.6
    private static let rawPenalty = 14.0

    public let lexicon: BinaryLexicon
    public let userFrequency: UserFrequencyStore

    private let lock = NSLock()
    private var _scheme: ChineseInputScheme
    private var raw: [UInt8] = []
    private var cached: (scheme: ChineseInputScheme, raw: [UInt8], result: Analysis)?

    public init(lexicon: BinaryLexicon, scheme: ChineseInputScheme = .xiaohe, userFrequency: UserFrequencyStore = UserFrequencyStore()) {
        self.lexicon = lexicon
        self._scheme = scheme
        self.userFrequency = userFrequency
    }

    public var scheme: ChineseInputScheme {
        get { lock.withLock { _scheme } }
        set {
            lock.withLock {
                if _scheme != newValue {
                    _scheme = newValue
                    cached = nil
                }
            }
        }
    }

    public var isEmpty: Bool {
        lock.withLock { raw.isEmpty }
    }

    public var rawBuffer: String {
        lock.withLock { String(decoding: raw, as: UTF8.self) }
    }

    /// Formatted preedit string shown above the candidate bar (e.g. `ni hao` or `xiao he shuang pin`).
    public var preedit: String {
        lock.withLock {
            guard !raw.isEmpty else { return "" }
            switch _scheme {
            case .xiaohe:
                return SyllableMapper.xiaohePreedit(for: raw, in: lexicon)
            case .pinyin:
                let analysis = analyzeLocked()
                return analysis.preedit
            }
        }
    }

    /// Top-1 full conversion for the current buffer.
    public var bestConversion: String {
        lock.withLock {
            guard !raw.isEmpty else { return "" }
            return analyzeLocked().bestText
        }
    }

    /// Appends a single lowercase ASCII letter (`a`–`z`) or syllable delimiter (`'`).
    @discardableResult
    public func type(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        let lower: UInt8
        if ascii >= UInt8(ascii: "A") && ascii <= UInt8(ascii: "Z") {
            lower = ascii + 32
        } else if (ascii >= UInt8(ascii: "a") && ascii <= UInt8(ascii: "z")) || ascii == UInt8(ascii: "'") {
            lower = ascii
        } else {
            return false
        }
        return lock.withLock {
            guard raw.count < Self.maximumBufferLength else { return false }
            if lower == UInt8(ascii: "'") && (raw.isEmpty || raw.last == UInt8(ascii: "'")) {
                return false
            }
            raw.append(lower)
            cached = nil
            return true
        }
    }

    /// Removes the last typed character from the composing buffer.
    @discardableResult
    public func deleteBackward() -> Bool {
        lock.withLock {
            guard !raw.isEmpty else { return false }
            raw.removeLast()
            cached = nil
            return true
        }
    }

    /// Clears the composing buffer.
    public func clear() {
        lock.withLock {
            raw.removeAll(keepingCapacity: true)
            cached = nil
        }
    }

    /// Returns ranked candidates for the current composing buffer.
    public func candidates(limit: Int = defaultCandidateLimit) -> [IMECandidate] {
        lock.withLock {
            guard !raw.isEmpty else { return [] }
            let analysis = analyzeLocked()
            return Array(analysis.candidates.prefix(max(1, limit)))
        }
    }

    /// Selects a candidate (from `candidates(limit:)`) and removes its consumed characters from the buffer.
    public func select(_ candidate: IMECandidate) -> String {
        let now = Date().timeIntervalSince1970
        if !candidate.syllableKey.isEmpty {
            userFrequency.record(syllableKey: candidate.syllableKey, text: candidate.text, now: now)
        }
        lock.withLock {
            let consume = min(candidate.consumed, raw.count)
            if consume > 0 {
                raw.removeFirst(consume)
                while raw.first == UInt8(ascii: "'") {
                    raw.removeFirst()
                }
            }
            cached = nil
        }
        return candidate.text
    }

    /// Commits the top candidate (typically invoked by Space bar).
    public func commitBest() -> String {
        let cands = candidates(limit: 1)
        if let first = cands.first {
            return select(first)
        }
        return commitRaw()
    }

    /// Commits the raw ASCII letters directly and clears the buffer (typically invoked by Return while composing).
    public func commitRaw() -> String {
        lock.withLock {
            let text = String(decoding: raw, as: UTF8.self)
            raw.removeAll(keepingCapacity: true)
            cached = nil
            return text
        }
    }

    /// Returns likely continuation phrases after `committedText`.
    public func associations(after committedText: String, limit: Int = 10) -> [String] {
        lexicon.associations(after: committedText, limit: limit)
    }

    // MARK: - Decoding & Candidate Generation

    private struct Analysis {
        let bestText: String
        let preedit: String
        let candidates: [IMECandidate]
    }

    private struct LatticeEdge {
        let start: Int
        let end: Int // exclusive byte offset in `raw` (including trailing delimiter)
        let syllableIDs: [UInt16]
        let isPartial: Bool
        let display: String
    }

    private func analyzeLocked() -> Analysis {
        if let cached, cached.scheme == _scheme, cached.raw == raw {
            return cached.result
        }
        let result: Analysis
        switch _scheme {
        case .xiaohe:
            result = analyzeXiaohe(raw)
        case .pinyin:
            result = analyzeFullPinyin(raw)
        }
        cached = (_scheme, raw, result)
        return result
    }

    // MARK: Xiaohe Shuangpin Decoder

    private struct XiaoheUnit {
        let byteStart: Int
        let byteEnd: Int // includes trailing delimiter if any
        let syllableIDs: [UInt16]
        let isPartial: Bool
        let rawText: String
    }

    private func analyzeXiaohe(_ bytes: [UInt8]) -> Analysis {
        let now = Date().timeIntervalSince1970
        var units: [XiaoheUnit] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "'") {
                i += 1
                continue
            }
            let start = i
            if i + 1 < bytes.count && bytes[i + 1] != UInt8(ascii: "'") {
                var end = i + 2
                if end < bytes.count && bytes[end] == UInt8(ascii: "'") {
                    end += 1
                }
                let ids = SyllableMapper.xiaohePairSyllables(first: bytes[i], second: bytes[i + 1], in: lexicon)
                let txt = String(decoding: bytes[i..<(i + 2)], as: UTF8.self)
                units.append(XiaoheUnit(byteStart: start, byteEnd: end, syllableIDs: ids, isPartial: false, rawText: txt))
                i = end
            } else {
                var end = i + 1
                if end < bytes.count && bytes[end] == UInt8(ascii: "'") {
                    end += 1
                }
                let ids = SyllableMapper.xiaoheSingleKeySyllables(bytes[i], in: lexicon)
                let txt = String(decoding: bytes[i..<(i + 1)], as: UTF8.self)
                units.append(XiaoheUnit(byteStart: start, byteEnd: end, syllableIDs: ids, isPartial: true, rawText: txt))
                i = end
            }
        }

        let n = units.count
        guard n > 0 else {
            return Analysis(bestText: "", preedit: "", candidates: [])
        }

        // Viterbi DP over Xiaohe units
        var bestScore = [Double](repeating: -1e9, count: n + 1)
        var bestText = [String](repeating: "", count: n + 1)
        var bestSylKeys = [[String]](repeating: [], count: n + 1)
        bestScore[0] = 0

        for start in 0..<n {
            guard bestScore[start] > -1e8 else { continue }
            let maxSpan = min(lexicon.maxPhraseLength, n - start)
            var matchedAny = false

            for span in 1...maxSpan {
                let slice = units[start..<(start + span)]
                let seqs = expandXiaoheSequences(slice)
                guard !seqs.isEmpty else { continue }

                var bestSpanWord: (text: String, score: Double, sylKey: String)?
                let partialCount = slice.filter(\.isPartial).count
                let penalty = Double(partialCount) * Self.partialPenalty

                for seq in seqs {
                    if let hit = bestWordWithUserBoost(seq: seq, now: now) {
                        let adj = hit.score - penalty
                        if bestSpanWord == nil || adj > bestSpanWord!.score {
                            bestSpanWord = (hit.text, adj, hit.sylKey)
                        }
                    }
                }
                if let win = bestSpanWord {
                    matchedAny = true
                    let total = bestScore[start] + win.score
                    if total > bestScore[start + span] {
                        bestScore[start + span] = total
                        bestText[start + span] = bestText[start] + win.text
                        bestSylKeys[start + span] = bestSylKeys[start] + [win.sylKey]
                    }
                }
            }

            // Fallback raw unit if nothing matched (e.g. invalid Xiaohe pair like "yg")
            if !matchedAny || bestScore[start + 1] <= -1e8 {
                let fallback = bestScore[start] - Self.rawPenalty
                if fallback > bestScore[start + 1] {
                    bestScore[start + 1] = fallback
                    bestText[start + 1] = bestText[start] + units[start].rawText
                    bestSylKeys[start + 1] = bestSylKeys[start]
                }
            }
        }

        let fullText = bestText[n]
        let fullConsumed = bytes.count
        let fullKey = bestSylKeys[n].count == 1 ? bestSylKeys[n][0] : bestSylKeys[n].joined(separator: " ")

        // Assemble candidate list:
        // 1. Full-sentence best path
        // 2. Prefix exact matches from longest span down to 1 unit
        var cands: [IMECandidate] = []
        var seen: Set<String> = []

        func push(_ text: String, consumed: Int, key: String) {
            guard !text.isEmpty, seen.insert(text).inserted else { return }
            cands.append(IMECandidate(text: text, consumed: consumed, syllableKey: key))
        }

        if !fullText.isEmpty && fullText != String(decoding: bytes, as: UTF8.self) {
            push(fullText, consumed: fullConsumed, key: fullKey)
        }

        let maxPrefixSpan = min(lexicon.maxPhraseLength, n)
        for span in stride(from: maxPrefixSpan, through: 1, by: -1) {
            let slice = units[0..<span]
            let consumed = units[span - 1].byteEnd
            let seqs = expandXiaoheSequences(slice)
            var spanEntries: [(text: String, score: Double, sylKey: String)] = []
            for seq in seqs {
                let key = canonicalKey(for: seq)
                let entries = rankedWordsWithUserBoost(seq: seq, sylKey: key, limit: span == 1 ? 60 : 12, now: now)
                for e in entries {
                    spanEntries.append((e.text, e.score, key))
                }
            }
            spanEntries.sort { $0.score > $1.score }
            let limit = span == 1 ? 45 : 10
            for item in spanEntries.prefix(limit) {
                push(item.text, consumed: consumed, key: item.sylKey)
                if cands.count >= 60 { break }
            }
            if cands.count >= 60 { break }
        }

        // Always keep raw ASCII at the end so users can pick English letters directly if needed.
        let rawStr = String(decoding: bytes, as: UTF8.self)
        push(rawStr, consumed: bytes.count, key: "")

        let pre = SyllableMapper.xiaohePreedit(for: bytes, in: lexicon)
        return Analysis(bestText: cands.first?.text ?? rawStr, preedit: pre, candidates: cands)
    }

    private func expandXiaoheSequences(_ slice: ArraySlice<XiaoheUnit>) -> [[UInt16]] {
        var seqs: [[UInt16]] = [[]]
        for unit in slice {
            guard !unit.syllableIDs.isEmpty else { return [] }
            let cap = slice.count == 1 ? 12 : (unit.isPartial ? 4 : 3)
            var next: [[UInt16]] = []
            for prefix in seqs {
                for sid in unit.syllableIDs.prefix(cap) {
                    next.append(prefix + [sid])
                    if next.count >= 36 { break }
                }
                if next.count >= 36 { break }
            }
            seqs = next
        }
        return seqs
    }

    // MARK: Full Pinyin Decoder

    private func analyzeFullPinyin(_ bytes: [UInt8]) -> Analysis {
        let now = Date().timeIntervalSince1970
        let n = bytes.count

        // Build syllable edges at every byte offset
        var outgoing = [[LatticeEdge]](repeating: [], count: n)
        for pos in 0..<n {
            if bytes[pos] == UInt8(ascii: "'") { continue }
            var foundFull = false
            // Try full syllables up to length 6
            let maxLen = min(6, n - pos)
            for len in stride(from: maxLen, through: 1, by: -1) {
                if bytes[pos + len - 1] == UInt8(ascii: "'") { continue }
                var slice = String(decoding: bytes[pos..<(pos + len)], as: UTF8.self)
                if slice.contains("'") { continue }
                if slice == "lue" { slice = "lve" }
                if slice == "nue" { slice = "nve" }
                var end = pos + len
                if end < n && bytes[end] == UInt8(ascii: "'") {
                    end += 1
                }
                if let sid = lexicon.syllableID(for: slice) {
                    foundFull = true
                    outgoing[pos].append(LatticeEdge(
                        start: pos, end: end, syllableIDs: [sid], isPartial: false, display: slice
                    ))
                }
            }

            // Initial abbreviations (e.g. `nh` -> 你好, `zg` -> 中国) or trailing prefix (`nih` -> 你好)
            let isAtEndOrDelimiter = { (endPos: Int) -> Bool in
                endPos == n || bytes[endPos] == UInt8(ascii: "'")
            }
            for len in [2, 1] where pos + len <= n {
                let sub = String(decoding: bytes[pos..<(pos + len)], as: UTF8.self)
                if sub.contains("'") { continue }
                var end = pos + len
                if end < n && bytes[end] == UInt8(ascii: "'") { end += 1 }
                if SyllableMapper.pinyinInitials.contains(sub) {
                    let ids = lexicon.syllables(withPrefix: sub, limit: 8)
                    if !ids.isEmpty {
                        outgoing[pos].append(LatticeEdge(
                            start: pos, end: end, syllableIDs: ids, isPartial: true, display: sub
                        ))
                    }
                }
            }
            // Trailing incomplete syllable prefix at the end of buffer (e.g. "zhon")
            if !foundFull {
                let remLen = n - pos
                if remLen >= 2 && remLen <= 5 {
                    let sub = String(decoding: bytes[pos..<n], as: UTF8.self)
                    if !sub.contains("'"), isAtEndOrDelimiter(n) {
                        let ids = lexicon.syllables(withPrefix: sub, limit: 8)
                        if !ids.isEmpty {
                            outgoing[pos].append(LatticeEdge(
                                start: pos, end: n, syllableIDs: ids, isPartial: true, display: sub
                            ))
                        }
                    }
                }
            }
        }

        // First find the best syllable-level segmentation via Viterbi over word spans (1...4 syllables)
        var bestScore = [Double](repeating: -1e9, count: n + 1)
        var bestText = [String](repeating: "", count: n + 1)
        var bestPreedit = [[String]](repeating: [], count: n + 1)
        var bestKeys = [[String]](repeating: [], count: n + 1)
        bestScore[0] = 0

        // Collect paths of length 1..4 edges starting at each `pos`
        func enumerateEdgeChains(from start: Int, maxEdges: Int) -> [[LatticeEdge]] {
            var chains: [[LatticeEdge]] = []
            func dfs(pos: Int, current: [LatticeEdge], partialCount: Int) {
                if !current.isEmpty {
                    chains.append(current)
                }
                guard current.count < maxEdges, pos < n else { return }
                // Prefer full edges over partial when branching to keep search fast;
                // cap partial edges to avoid exponential blowup while preserving 2-letter
                // abbreviations ("zg" -> 中国) and trailing incomplete syllables ("nih" -> 你好).
                let edges = outgoing[pos].prefix(current.isEmpty ? 5 : 3)
                for e in edges {
                    let nextPartial = partialCount + (e.isPartial ? 1 : 0)
                    if nextPartial > 2 { continue }
                    if e.isPartial && current.count >= 2 && e.end < n { continue }
                    dfs(pos: e.end, current: current + [e], partialCount: nextPartial)
                    if chains.count >= 24 { return }
                }
            }
            dfs(pos: start, current: [], partialCount: 0)
            return chains
        }

        for pos in 0..<n {
            if bytes[pos] == UInt8(ascii: "'") {
                if bestScore[pos] > bestScore[pos + 1] {
                    bestScore[pos + 1] = bestScore[pos]
                    bestText[pos + 1] = bestText[pos]
                    bestPreedit[pos + 1] = bestPreedit[pos]
                    bestKeys[pos + 1] = bestKeys[pos]
                }
                continue
            }
            guard bestScore[pos] > -1e8 else { continue }

            let chains = enumerateEdgeChains(from: pos, maxEdges: min(4, lexicon.maxPhraseLength))
            for chain in chains {
                let endPos = chain.last!.end
                let partialCount = chain.filter(\.isPartial).count
                let penalty = Double(partialCount) * Self.partialPenalty

                let seqs = expandPinyinEdges(chain)
                var bestHit: (text: String, score: Double, sylKey: String)?
                for seq in seqs {
                    if let hit = bestWordWithUserBoost(seq: seq, now: now) {
                        let adj = hit.score - penalty
                        if bestHit == nil || adj > bestHit!.score {
                            bestHit = (hit.text, adj, hit.sylKey)
                        }
                    }
                }
                if let hit = bestHit {
                    let total = bestScore[pos] + hit.score
                    if total > bestScore[endPos] {
                        bestScore[endPos] = total
                        bestText[endPos] = bestText[pos] + hit.text
                        bestPreedit[endPos] = bestPreedit[pos] + chain.map(\.display)
                        bestKeys[endPos] = bestKeys[pos] + [hit.sylKey]
                    }
                }
            }

            // Raw byte fallback
            let fallback = bestScore[pos] - Self.rawPenalty
            if fallback > bestScore[pos + 1] {
                let ch = String(UnicodeScalar(bytes[pos]))
                bestScore[pos + 1] = fallback
                bestText[pos + 1] = bestText[pos] + ch
                bestPreedit[pos + 1] = bestPreedit[pos] + [ch]
                bestKeys[pos + 1] = bestKeys[pos]
            }
        }

        var cands: [IMECandidate] = []
        var seen: Set<String> = []
        func push(_ text: String, consumed: Int, key: String) {
            guard !text.isEmpty, seen.insert(text).inserted else { return }
            cands.append(IMECandidate(text: text, consumed: consumed, syllableKey: key))
        }

        let rawStr = String(decoding: bytes, as: UTF8.self)
        if !bestText[n].isEmpty && bestText[n] != rawStr {
            push(bestText[n], consumed: n, key: bestKeys[n].joined(separator: " "))
        }

        // Prefix candidates starting at index 0, longest byte span first
        let prefixChains = enumerateEdgeChains(from: 0, maxEdges: min(4, lexicon.maxPhraseLength))
            .sorted { ($0.last!.end, !$0.contains(where: \.isPartial) ? 1 : 0) > ($1.last!.end, !$1.contains(where: \.isPartial) ? 1 : 0) }

        for chain in prefixChains {
            let consumed = chain.last!.end
            let isSingle = chain.count == 1
            let seqs = expandPinyinEdges(chain)
            var entries: [(text: String, score: Double, key: String)] = []
            for seq in seqs {
                let key = canonicalKey(for: seq)
                for e in rankedWordsWithUserBoost(seq: seq, sylKey: key, limit: isSingle ? 40 : 10, now: now) {
                    entries.append((e.text, e.score, key))
                }
            }
            entries.sort { $0.score > $1.score }
            for item in entries.prefix(isSingle ? 35 : 8) {
                push(item.text, consumed: consumed, key: item.key)
                if cands.count >= 60 { break }
            }
            if cands.count >= 60 { break }
        }

        push(rawStr, consumed: n, key: "")
        let pre = bestPreedit[n].isEmpty ? rawStr : bestPreedit[n].joined(separator: " ")
        return Analysis(bestText: cands.first?.text ?? rawStr, preedit: pre, candidates: cands)
    }

    private func expandPinyinEdges(_ chain: [LatticeEdge]) -> [[UInt16]] {
        var seqs: [[UInt16]] = [[]]
        let isTwoPartAbbrev = chain.count == 2 && chain[0].isPartial && chain[1].isPartial
        let maxTotal = isTwoPartAbbrev ? 36 : (chain.count == 2 ? 16 : 12)
        for edge in chain {
            let cap: Int
            if chain.count == 1 {
                cap = 8
            } else if isTwoPartAbbrev {
                cap = 6
            } else {
                cap = edge.isPartial ? 3 : 2
            }
            var next: [[UInt16]] = []
            for prefix in seqs {
                for sid in edge.syllableIDs.prefix(cap) {
                    next.append(prefix + [sid])
                    if next.count >= maxTotal { break }
                }
                if next.count >= maxTotal { break }
            }
            seqs = next
        }
        return seqs
    }

    // MARK: - Lexicon + User Frequency Merge

    private func canonicalKey(for seq: [UInt16]) -> String {
        seq.map { lexicon.syllables[Int($0)] }.joined(separator: " ")
    }

    private func bestWordWithUserBoost(seq: [UInt16], now: TimeInterval) -> (text: String, score: Double, sylKey: String)? {
        let key = canonicalKey(for: seq)
        let userEntries = userFrequency.entries(forSyllableKey: key, now: now)
        if userEntries.isEmpty {
            guard let top = lexicon.bestEntry(syllables: seq) else { return nil }
            return (top.text, top.score, key)
        }
        let staticEntries = lexicon.lookup(syllables: seq, limit: 12)
        var best: (text: String, score: Double)?
        for e in staticEntries {
            let sc = e.score + userFrequency.boost(forSyllableKey: key, text: e.text, now: now)
            if best == nil || sc > best!.score {
                best = (e.text, sc)
            }
        }
        if let topUser = userEntries.first {
            // Also allow user-learned custom combinations not in top 12 static entries
            let baseScore = staticEntries.last?.score ?? -6.0
            let sc = baseScore + topUser.boost
            if best == nil || sc > best!.score {
                best = (topUser.text, sc)
            }
        }
        guard let win = best else { return nil }
        return (win.text, win.score, key)
    }

    private func rankedWordsWithUserBoost(seq: [UInt16], sylKey: String, limit: Int, now: TimeInterval) -> [LexiconEntry] {
        let staticEntries = lexicon.lookup(syllables: seq, limit: limit)
        let userEntries = userFrequency.entries(forSyllableKey: sylKey, now: now)
        guard !userEntries.isEmpty else { return staticEntries }

        var scoreByWord: [String: Double] = [:]
        scoreByWord.reserveCapacity(staticEntries.count + userEntries.count)
        for e in staticEntries {
            scoreByWord[e.text] = e.score
        }
        let fallbackBase = staticEntries.last?.score ?? -6.0
        for u in userEntries {
            let base = scoreByWord[u.text] ?? fallbackBase
            scoreByWord[u.text] = base + u.boost
        }
        return scoreByWord
            .map { LexiconEntry(text: $0.key, score: $0.value) }
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .map { $0 }
    }
}
