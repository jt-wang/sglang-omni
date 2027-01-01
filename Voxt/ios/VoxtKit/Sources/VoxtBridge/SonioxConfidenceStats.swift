import Foundation

/// Bounded, O(1)-memory summary of Soniox final token confidence scores for diagnostics
/// and offline falsification analysis (safe for the 48 MB keyboard extension budget).
public struct SonioxConfidenceStats: Codable, Equatable, Sendable {
    public static let maxLowTokens = 20
    public static let maxDiagnosticDetailLength = 500
    public static let maxTokenTextLength = 24

    public struct TokenEntry: Codable, Equatable, Sendable {
        public var text: String
        public var confidence: Double
        public var startMs: Int?
        public var endMs: Int?

        public init(
            text: String,
            confidence: Double,
            startMs: Int? = nil,
            endMs: Int? = nil
        ) {
            self.text = text
            self.confidence = confidence
            self.startMs = startMs
            self.endMs = endMs
        }
    }

    public var tokenCount: Int
    public var minConfidence: Double
    public var meanConfidence: Double
    public var lowConfidenceTokens: [TokenEntry]

    public init(
        tokenCount: Int,
        minConfidence: Double,
        meanConfidence: Double,
        lowConfidenceTokens: [TokenEntry] = []
    ) {
        self.tokenCount = max(0, tokenCount)
        self.minConfidence = minConfidence
        self.meanConfidence = meanConfidence
        self.lowConfidenceTokens = Array(lowConfidenceTokens.prefix(Self.maxLowTokens))
    }

    private struct CompactToken: Codable {
        let t: String?
        let c: Double
        let s: Int?
        let e: Int?
    }

    /// Serializes a compact single-line diagnostic payload that always stays strictly
    /// within `DictationChannel.appendKeyboardDiagnostic`'s 500-character ceiling without
    /// producing truncated/invalid JSON. Omits token text unless `includeText` is `true`.
    public func compactDiagnosticDetail(includeText: Bool) -> String {
        let header = String(
            format: "n=%d min=%.4f mean=%.4f",
            tokenCount,
            Self.round4(minConfidence),
            Self.round4(meanConfidence)
        )
        let sorted = lowConfidenceTokens
            .sorted(by: SonioxConfidenceAccumulator.isLower)
            .prefix(Self.maxLowTokens)
        guard !sorted.isEmpty else { return header }

        let compactAll = sorted.map { entry in
            CompactToken(
                t: includeText ? String(entry.text.prefix(Self.maxTokenTextLength)) : nil,
                c: Self.round4(entry.confidence),
                s: entry.startMs,
                e: entry.endMs
            )
        }

        let encoder = JSONEncoder()
        var keep = compactAll.count
        while keep > 0 {
            if let data = try? encoder.encode(Array(compactAll.prefix(keep))),
               let json = String(data: data, encoding: .utf8) {
                let candidate = "\(header) low=\(json)"
                if candidate.count <= Self.maxDiagnosticDetailLength {
                    return candidate
                }
            }
            keep -= 1
        }
        return header
    }

    /// Parses a `kb.webkit.soniox_conf` detail string emitted by `compactDiagnosticDetail`.
    public static func parseDiagnosticDetail(_ detail: String) -> SonioxConfidenceStats? {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let headerPart: String
        let lowJSONPart: String?
        if let lowRange = trimmed.range(of: " low=") {
            headerPart = String(trimmed[..<lowRange.lowerBound])
            lowJSONPart = String(trimmed[lowRange.upperBound...])
        } else {
            headerPart = trimmed
            lowJSONPart = nil
        }

        var kv: [String: String] = [:]
        for pair in headerPart.split(separator: " ") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            kv[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
        }

        guard let n = kv["n"].flatMap(Int.init), n > 0,
              let minC = kv["min"].flatMap(Double.init), minC.isFinite,
              let meanC = kv["mean"].flatMap(Double.init), meanC.isFinite else {
            return nil
        }

        var lowTokens: [TokenEntry] = []
        if let lowJSONPart,
           let data = lowJSONPart.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([CompactToken].self, from: data) {
            lowTokens = decoded.prefix(maxLowTokens).compactMap { item in
                guard item.c.isFinite else { return nil }
                return TokenEntry(
                    text: item.t ?? "",
                    confidence: Self.clamp01(item.c),
                    startMs: item.s,
                    endMs: item.e
                )
            }
        }

        return SonioxConfidenceStats(
            tokenCount: n,
            minConfidence: Self.clamp01(minC),
            meanConfidence: Self.clamp01(meanC),
            lowConfidenceTokens: lowTokens
        )
    }

    static func clamp01(_ value: Double) -> Double {
        min(1.0, max(0.0, value))
    }

    private static func round4(_ value: Double) -> Double {
        (clamp01(value) * 10_000.0).rounded() / 10_000.0
    }
}

/// Strict O(1)-memory accumulator that keeps running token count/sum/min and at most
/// `SonioxConfidenceStats.maxLowTokens` (20) lowest-confidence final tokens.
public struct SonioxConfidenceAccumulator: Sendable {
    public private(set) var tokenCount: Int = 0
    private var confidenceSum: Double = 0
    private var minConfidence: Double = .infinity
    private var lowTokens: [SonioxConfidenceStats.TokenEntry] = []

    public init() {}

    public mutating func record(
        text: String,
        confidence: Double?,
        startMs: Int?,
        endMs: Int?
    ) {
        guard let rawConfidence = confidence, rawConfidence.isFinite else { return }
        if text == "<end>" || text == "<fin>" { return }

        let clamped = SonioxConfidenceStats.clamp01(rawConfidence)
        tokenCount += 1
        confidenceSum += clamped
        if clamped < minConfidence {
            minConfidence = clamped
        }

        let entry = SonioxConfidenceStats.TokenEntry(
            text: String(text.prefix(SonioxConfidenceStats.maxTokenTextLength)),
            confidence: clamped,
            startMs: startMs,
            endMs: endMs
        )
        if lowTokens.count < SonioxConfidenceStats.maxLowTokens {
            lowTokens.append(entry)
            return
        }
        // Replace the highest-confidence (or latest on tie) tracked entry only if the new token is lower.
        var worstIdx = 0
        for i in 1..<lowTokens.count where Self.isLower(lowTokens[worstIdx], lowTokens[i]) {
            worstIdx = i
        }
        if Self.isLower(entry, lowTokens[worstIdx]) {
            lowTokens[worstIdx] = entry
        }
    }

    public func snapshot() -> SonioxConfidenceStats? {
        guard tokenCount > 0 else { return nil }
        return SonioxConfidenceStats(
            tokenCount: tokenCount,
            minConfidence: minConfidence,
            meanConfidence: confidenceSum / Double(tokenCount),
            lowConfidenceTokens: lowTokens.sorted(by: Self.isLower)
        )
    }

    static func isLower(
        _ lhs: SonioxConfidenceStats.TokenEntry,
        _ rhs: SonioxConfidenceStats.TokenEntry
    ) -> Bool {
        if lhs.confidence != rhs.confidence {
            return lhs.confidence < rhs.confidence
        }
        let lStart = lhs.startMs ?? Int.max
        let rStart = rhs.startMs ?? Int.max
        if lStart != rStart {
            return lStart < rStart
        }
        return lhs.text < rhs.text
    }
}
