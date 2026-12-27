import Foundation

/// A single word entry returned by `BinaryLexicon`.
public struct LexiconEntry: Equatable, Sendable {
    public let text: String
    /// Calibrated log10 unigram probability (negative; closer to 0 is more frequent).
    public let score: Double
}

/// Zero-copy, `mmap`-backed reader for the `VXIM` v1 binary Chinese lexicon.
public final class BinaryLexicon: @unchecked Sendable {
    private static let magic: UInt32 = 0x4D495856 // "VXIM" little-endian
    private static let supportedVersion: UInt32 = 1

    private let data: Data
    public let syllables: [String]
    private let syllableToID: [String: UInt16]
    private let singleCharTopScore: [Int32]

    public let keyCount: Int
    public let entryCount: Int
    public let assocKeyCount: Int
    public let assocEntryCount: Int
    public let maxPhraseLength: Int

    private let keyIndexOff: Int
    private let seqPoolOff: Int
    private let entryTableOff: Int
    private let assocKeyOff: Int
    private let assocEntryOff: Int
    private let stringPoolOff: Int
    private let stringPoolSize: Int

    /// Loads the bundled simplified Chinese lexicon (`voxt-ime-zh.dat`) from `VoxtIME`'s
    /// SwiftPM resource bundle or the hosting app/extension bundle (when generated at build time).
    public static func bundled() -> BinaryLexicon? {
        guard let url = Bundle.module.url(forResource: "voxt-ime-zh", withExtension: "dat")
            ?? Bundle.main.url(forResource: "voxt-ime-zh", withExtension: "dat")
        else {
            return nil
        }
        return BinaryLexicon(url: url)
    }

    public convenience init?(url: URL) {
        guard let mapped = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        self.init(data: mapped)
    }

    public init?(data: Data) {
        guard data.count >= 64 else { return nil }
        let magicVal = Self.readUInt32(data, at: 0)
        let version = Self.readUInt32(data, at: 4)
        guard magicVal == Self.magic, version == Self.supportedVersion else { return nil }

        let sylCount = Int(Self.readUInt32(data, at: 8))
        let keyCnt = Int(Self.readUInt32(data, at: 12))
        let entCnt = Int(Self.readUInt32(data, at: 16))
        let aKeyCnt = Int(Self.readUInt32(data, at: 20))
        let aEntCnt = Int(Self.readUInt32(data, at: 24))
        let maxLen = Int(Self.readUInt32(data, at: 28))

        let offSyl = Int(Self.readUInt32(data, at: 32))
        let offKey = Int(Self.readUInt32(data, at: 36))
        let offSeq = Int(Self.readUInt32(data, at: 40))
        let offEnt = Int(Self.readUInt32(data, at: 44))
        let offAKey = Int(Self.readUInt32(data, at: 48))
        let offAEnt = Int(Self.readUInt32(data, at: 52))
        let offPool = Int(Self.readUInt32(data, at: 56))
        let poolSz = Int(Self.readUInt32(data, at: 60))

        guard offPool + poolSz <= data.count,
              offSyl + sylCount * 4 <= data.count,
              offKey + keyCnt * 16 <= data.count,
              offEnt + entCnt * 8 <= data.count,
              offAKey + aKeyCnt * 12 <= data.count,
              offAEnt + aEntCnt * 8 <= data.count
        else { return nil }

        self.data = data
        self.keyCount = keyCnt
        self.entryCount = entCnt
        self.assocKeyCount = aKeyCnt
        self.assocEntryCount = aEntCnt
        self.maxPhraseLength = max(1, maxLen)
        self.keyIndexOff = offKey
        self.seqPoolOff = offSeq
        self.entryTableOff = offEnt
        self.assocKeyOff = offAKey
        self.assocEntryOff = offAEnt
        self.stringPoolOff = offPool
        self.stringPoolSize = poolSz

        var syls: [String] = []
        syls.reserveCapacity(sylCount)
        var map: [String: UInt16] = [:]
        map.reserveCapacity(sylCount)
        for i in 0..<sylCount {
            let relOff = Int(Self.readUInt32(data, at: offSyl + i * 4))
            let absOff = offPool + relOff
            guard absOff < data.count else { return nil }
            var end = absOff
            while end < data.count && data[end] != 0 {
                end += 1
            }
            let s = String(decoding: data[absOff..<end], as: UTF8.self)
            syls.append(s)
            map[s] = UInt16(i)
        }
        self.syllables = syls
        self.syllableToID = map

        // Precompute top single-character score per syllable ID for fast prefix ranking.
        var topScores = [Int32](repeating: -12000, count: sylCount)
        for i in 0..<sylCount {
            let sid = UInt16(i)
            if let score = Self.lookupTopScoreQ16(
                data: data, keyCount: keyCnt, keyIndexOff: offKey, seqPoolOff: offSeq, seq: [sid]
            ) {
                topScores[i] = score
            }
        }
        self.singleCharTopScore = topScores
    }

    public func syllableID(for canonical: String) -> UInt16? {
        syllableToID[canonical]
    }

    public func topSingleCharScoreQ16(for syllableID: UInt16) -> Int32 {
        let idx = Int(syllableID)
        guard idx >= 0 && idx < singleCharTopScore.count else { return -12000 }
        return singleCharTopScore[idx]
    }

    /// Returns all syllable IDs starting with `prefix` (ordered by single-character frequency).
    public func syllables(withPrefix prefix: String, limit: Int = 12) -> [UInt16] {
        guard !prefix.isEmpty else { return [] }
        var matched: [(UInt16, Int32)] = []
        for (i, s) in syllables.enumerated() where s.hasPrefix(prefix) {
            matched.append((UInt16(i), singleCharTopScore[i]))
        }
        matched.sort { $0.1 > $1.1 }
        return matched.prefix(limit).map(\.0)
    }

    /// Looks up exact syllable sequence matches, sorted descending by score.
    public func lookup(syllables seq: [UInt16], limit: Int = 60) -> [LexiconEntry] {
        guard !seq.isEmpty, let record = findKeyRecord(seq) else { return [] }
        let count = min(record.entryCount, limit)
        var out: [LexiconEntry] = []
        out.reserveCapacity(count)
        for j in 0..<count {
            let off = entryTableOff + (record.firstEntry + j) * 8
            let strOff = Int(Self.readUInt32(data, at: off))
            let strLen = Int(Self.readUInt16(data, at: off + 4))
            let scoreQ16 = Self.readInt16(data, at: off + 6)
            let absStart = stringPoolOff + strOff
            let absEnd = absStart + strLen
            guard absEnd <= data.count else { continue }
            let word = String(decoding: data[absStart..<absEnd], as: UTF8.self)
            out.append(LexiconEntry(text: word, score: Double(scoreQ16) / 1000.0))
        }
        return out
    }

    /// Fast lookup returning only the top candidate and score for Viterbi DP inner loops.
    public func bestEntry(syllables seq: [UInt16]) -> LexiconEntry? {
        guard !seq.isEmpty, let record = findKeyRecord(seq), record.entryCount > 0 else { return nil }
        let off = entryTableOff + record.firstEntry * 8
        let strOff = Int(Self.readUInt32(data, at: off))
        let strLen = Int(Self.readUInt16(data, at: off + 4))
        let scoreQ16 = Self.readInt16(data, at: off + 6)
        let absStart = stringPoolOff + strOff
        let absEnd = absStart + strLen
        guard absEnd <= data.count else { return nil }
        let word = String(decoding: data[absStart..<absEnd], as: UTF8.self)
        return LexiconEntry(text: word, score: Double(scoreQ16) / 1000.0)
    }

    /// Returns likely continuation phrases following `committedText` (checks trailing 2 chars, then trailing 1 char).
    public func associations(after committedText: String, limit: Int = 10) -> [String] {
        guard !committedText.isEmpty, assocKeyCount > 0 else { return [] }
        var seen: Set<String> = []
        var out: [String] = []
        let chars = Array(committedText)
        let probes: [String] = chars.count >= 2
            ? [String(chars.suffix(2)), String(chars.suffix(1))]
            : [String(chars.suffix(1))]

        for probe in probes {
            for item in lookupAssociations(exact: probe) {
                if seen.insert(item).inserted {
                    out.append(item)
                    if out.count >= limit { return out }
                }
            }
        }
        return out
    }

    private func lookupAssociations(exact lead: String) -> [String] {
        let target = Array(lead.utf8)
        var lo = 0
        var hi = assocKeyCount - 1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let base = assocKeyOff + mid * 12
            let sOff = Int(Self.readUInt32(data, at: base))
            let sLen = Int(Self.readUInt16(data, at: base + 4))
            let cmp = compareBytes(at: stringPoolOff + sOff, length: sLen, with: target)
            if cmp == 0 {
                let cnt = Int(Self.readUInt16(data, at: base + 6))
                let first = Int(Self.readUInt32(data, at: base + 8))
                var res: [String] = []
                res.reserveCapacity(cnt)
                for j in 0..<cnt {
                    let eOff = assocEntryOff + (first + j) * 8
                    let cOff = Int(Self.readUInt32(data, at: eOff))
                    let cLen = Int(Self.readUInt16(data, at: eOff + 4))
                    let start = stringPoolOff + cOff
                    let end = start + cLen
                    if end <= data.count {
                        res.append(String(decoding: data[start..<end], as: UTF8.self))
                    }
                }
                return res
            } else if cmp < 0 {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return []
    }

    private struct KeyRecord {
        let entryCount: Int
        let firstEntry: Int
        let maxScoreQ16: Int32
    }

    private func findKeyRecord(_ seq: [UInt16]) -> KeyRecord? {
        var lo = 0
        var hi = keyCount - 1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let base = keyIndexOff + mid * 16
            let seqOff = Int(Self.readUInt32(data, at: base))
            let seqLen = Int(Self.readUInt16(data, at: base + 4))
            let cmp = Self.compareSeq(data: data, seqPoolOff: seqPoolOff, seqOff: seqOff, seqLen: seqLen, target: seq)
            if cmp == 0 {
                let cnt = Int(Self.readUInt16(data, at: base + 6))
                let first = Int(Self.readUInt32(data, at: base + 8))
                let maxSc = Self.readInt32(data, at: base + 12)
                return KeyRecord(entryCount: cnt, firstEntry: first, maxScoreQ16: maxSc)
            } else if cmp < 0 {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return nil
    }

    private static func lookupTopScoreQ16(
        data: Data, keyCount: Int, keyIndexOff: Int, seqPoolOff: Int, seq: [UInt16]
    ) -> Int32? {
        var lo = 0
        var hi = keyCount - 1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let base = keyIndexOff + mid * 16
            let seqOff = Int(readUInt32(data, at: base))
            let seqLen = Int(readUInt16(data, at: base + 4))
            let cmp = compareSeq(data: data, seqPoolOff: seqPoolOff, seqOff: seqOff, seqLen: seqLen, target: seq)
            if cmp == 0 {
                return readInt32(data, at: base + 12)
            } else if cmp < 0 {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return nil
    }

    private static func compareSeq(data: Data, seqPoolOff: Int, seqOff: Int, seqLen: Int, target: [UInt16]) -> Int {
        let minLen = min(seqLen, target.count)
        let byteBase = seqPoolOff + seqOff * 2
        for i in 0..<minLen {
            let v = readUInt16(data, at: byteBase + i * 2)
            let t = target[i]
            if v != t { return v < t ? -1 : 1 }
        }
        if seqLen == target.count { return 0 }
        return seqLen < target.count ? -1 : 1
    }

    private func compareBytes(at offset: Int, length: Int, with target: [UInt8]) -> Int {
        let minLen = min(length, target.count)
        for i in 0..<minLen {
            let b = data[offset + i]
            let t = target[i]
            if b != t { return b < t ? -1 : 1 }
        }
        if length == target.count { return 0 }
        return length < target.count ? -1 : 1
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readInt16(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16(data, at: offset))
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readInt32(_ data: Data, at offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32(data, at: offset))
    }
}
