import Foundation

/// Chinese input method scheme supported by VoxtIME.
public enum ChineseInputScheme: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Xiaohe Shuangpin (小鹤双拼): deterministic 2-key-per-syllable scheme.
    case xiaohe
    /// Standard Mandarin Full Pinyin (全拼) with initial abbreviations.
    case pinyin

    public var id: String { rawValue }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ChineseInputScheme(rawValue: raw) ?? .xiaohe
    }
}

/// Maps Xiaohe Shuangpin key pairs and Full Pinyin slices to canonical toneless Mandarin syllables.
public enum SyllableMapper {
    /// Xiaohe initial key -> Mandarin initial.
    public static let xiaoheInitials: [UInt8: String] = [
        UInt8(ascii: "v"): "zh",
        UInt8(ascii: "i"): "ch",
        UInt8(ascii: "u"): "sh",
        UInt8(ascii: "b"): "b", UInt8(ascii: "p"): "p", UInt8(ascii: "m"): "m", UInt8(ascii: "f"): "f",
        UInt8(ascii: "d"): "d", UInt8(ascii: "t"): "t", UInt8(ascii: "n"): "n", UInt8(ascii: "l"): "l",
        UInt8(ascii: "g"): "g", UInt8(ascii: "k"): "k", UInt8(ascii: "h"): "h",
        UInt8(ascii: "j"): "j", UInt8(ascii: "q"): "q", UInt8(ascii: "x"): "x",
        UInt8(ascii: "r"): "r", UInt8(ascii: "z"): "z", UInt8(ascii: "c"): "c", UInt8(ascii: "s"): "s",
        UInt8(ascii: "y"): "y", UInt8(ascii: "w"): "w",
    ]

    /// Xiaohe final key -> candidate Mandarin finals.
    public static let xiaoheFinals: [UInt8: [String]] = [
        UInt8(ascii: "q"): ["iu"],
        UInt8(ascii: "w"): ["ei"],
        UInt8(ascii: "e"): ["e"],
        UInt8(ascii: "r"): ["uan"],
        UInt8(ascii: "t"): ["ue", "ve"],
        UInt8(ascii: "y"): ["un"],
        UInt8(ascii: "u"): ["u"],
        UInt8(ascii: "i"): ["i"],
        UInt8(ascii: "o"): ["o", "uo"],
        UInt8(ascii: "p"): ["ie"],
        UInt8(ascii: "a"): ["a"],
        UInt8(ascii: "s"): ["ong", "iong"],
        UInt8(ascii: "d"): ["ai"],
        UInt8(ascii: "f"): ["en"],
        UInt8(ascii: "g"): ["eng"],
        UInt8(ascii: "h"): ["ang"],
        UInt8(ascii: "j"): ["an"],
        UInt8(ascii: "k"): ["ing", "uai"],
        UInt8(ascii: "l"): ["iang", "uang"],
        UInt8(ascii: "z"): ["ou"],
        UInt8(ascii: "x"): ["ia", "ua"],
        UInt8(ascii: "c"): ["ao"],
        UInt8(ascii: "v"): ["ui", "v"],
        UInt8(ascii: "b"): ["in"],
        UInt8(ascii: "n"): ["iao"],
        UInt8(ascii: "m"): ["ian"],
    ]

    /// Standard Xiaohe zero-initial pairs (including Rime's derived aliases like ad/aj/ac/ew/ef/oz).
    public static let xiaoheZeroInitial: [String: [String]] = [
        "aa": ["a"],
        "oo": ["o"],
        "ee": ["e"],
        "ai": ["ai"], "ad": ["ai"],
        "an": ["an"], "aj": ["an"],
        "ao": ["ao"], "ac": ["ao"],
        "ah": ["ang"],
        "ei": ["ei"], "ew": ["ei"],
        "en": ["en"], "ef": ["en"],
        "eg": ["eng"],
        "er": ["er"],
        "ou": ["ou"], "oz": ["ou"],
    ]

    /// Standard Full Pinyin initials for abbreviation support (e.g. `nh` -> 你好, `zg` -> 中国).
    public static let pinyinInitials: Set<String> = [
        "b", "p", "m", "f", "d", "t", "n", "l",
        "g", "k", "h", "j", "q", "x",
        "zh", "ch", "sh", "r", "z", "c", "s",
        "y", "w",
    ]

    /// Resolves a 2-letter Xiaohe key pair (lowercase ASCII) into canonical syllable IDs present in `lexicon`.
    public static func xiaohePairSyllables(first c1: UInt8, second c2: UInt8, in lexicon: BinaryLexicon) -> [UInt16] {
        var ids: [UInt16] = []
        let pair = String(bytes: [c1, c2], encoding: .ascii) ?? ""

        if let zeroList = xiaoheZeroInitial[pair] {
            for syl in zeroList {
                if let id = lexicon.syllableID(for: syl), !ids.contains(id) {
                    ids.append(id)
                }
            }
        }

        if let initial = xiaoheInitials[c1], let finals = xiaoheFinals[c2] {
            for final in finals {
                var candidate = initial + final
                if candidate == "jve" || candidate == "qve" || candidate == "xve" || candidate == "yve" {
                    candidate = initial + "ue"
                } else if candidate == "lue" || candidate == "nue" {
                    candidate = initial + "ve"
                } else if candidate == "jv" || candidate == "qv" || candidate == "xv" || candidate == "yv" {
                    candidate = initial + "u"
                }
                if let id = lexicon.syllableID(for: candidate), !ids.contains(id) {
                    ids.append(id)
                }
            }
        }
        return ids
    }

    /// Resolves a single trailing Xiaohe key into matching canonical syllable IDs (ordered by single-char frequency).
    public static func xiaoheSingleKeySyllables(_ c1: UInt8, in lexicon: BinaryLexicon) -> [UInt16] {
        var matched: [(UInt16, Int32)] = []
        let initial = xiaoheInitials[c1]
        let singleChar = String(UnicodeScalar(c1))

        for (id, syl) in lexicon.syllables.enumerated() {
            var ok = false
            if let initial {
                if initial.count == 2 {
                    ok = syl.hasPrefix(initial)
                } else if initial == "z" || initial == "c" || initial == "s" {
                    ok = syl.hasPrefix(initial) && !syl.hasPrefix(initial + "h")
                } else {
                    ok = syl.hasPrefix(initial)
                }
            } else if c1 == UInt8(ascii: "a") || c1 == UInt8(ascii: "o") || c1 == UInt8(ascii: "e") {
                ok = syl.hasPrefix(singleChar)
            }
            if ok {
                let sid = UInt16(id)
                let score = lexicon.topSingleCharScoreQ16(for: sid)
                matched.append((sid, score))
            }
        }
        matched.sort { $0.1 > $1.1 }
        return matched.prefix(12).map(\.0)
    }

    /// Formats raw Xiaohe keys into human-readable syllable preedit (e.g. `nihc` -> `ni hao`).
    public static func xiaohePreedit(for raw: [UInt8], in lexicon: BinaryLexicon) -> String {
        var parts: [String] = []
        var i = 0
        while i < raw.count {
            if raw[i] == UInt8(ascii: "'") {
                i += 1
                continue
            }
            if i + 1 < raw.count && raw[i + 1] != UInt8(ascii: "'") {
                let ids = xiaohePairSyllables(first: raw[i], second: raw[i + 1], in: lexicon)
                if let first = ids.first {
                    parts.append(lexicon.syllables[Int(first)])
                } else {
                    parts.append(String(bytes: [raw[i], raw[i + 1]], encoding: .ascii) ?? "")
                }
                i += 2
            } else {
                let c = raw[i]
                if let ini = xiaoheInitials[c] {
                    parts.append(ini)
                } else {
                    parts.append(String(UnicodeScalar(c)))
                }
                i += 1
            }
        }
        return parts.joined(separator: " ")
    }
}
