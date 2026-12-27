import Foundation

/// Lightweight local user frequency learning persisted in the App Group container (or memory).
/// Boosts words and phrases the user actually picks so the keyboard adapts to personal vocabulary.
public final class UserFrequencyStore: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var count: Int
        public var lastUsed: TimeInterval
    }

    private static let maxKeys = 2000
    private static let maxEntriesPerKey = 8

    private let url: URL?
    private let lock = NSLock()
    /// Maps canonical space-separated syllable string (e.g. "xiao he shuang pin") -> [text: Entry].
    private var table: [String: [String: Entry]] = [:]
    private var dirty = false

    public init(url: URL? = nil) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: [String: Entry]].self, from: data) {
            self.table = decoded
        }
    }

    /// Returns user-learned entries for a canonical syllable key (e.g. "shuang pin"), sorted by boost descending.
    public func entries(forSyllableKey key: String, now: TimeInterval = Date().timeIntervalSince1970) -> [(text: String, boost: Double)] {
        lock.lock()
        let map = table[key]
        lock.unlock()
        guard let map, !map.isEmpty else { return [] }
        return map.map { (text, entry) in
            (text: text, boost: Self.boost(for: entry, now: now))
        }.sorted { $0.boost > $1.boost }
    }

    /// Returns a score boost (in log10 units, typically +0.4 to +2.8) for a specific `(syllableKey, text)` pair.
    public func boost(forSyllableKey key: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) -> Double {
        lock.lock()
        let entry = table[key]?[text]
        lock.unlock()
        guard let entry else { return 0 }
        return Self.boost(for: entry, now: now)
    }

    /// Records a committed word for the given canonical syllable sequence and saves atomically.
    public func record(syllableKey: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        guard !syllableKey.isEmpty, !text.isEmpty else { return }
        lock.lock()
        var bucket = table[syllableKey] ?? [:]
        var item = bucket[text] ?? Entry(count: 0, lastUsed: now)
        item.count = min(item.count + 1, 1000)
        item.lastUsed = now
        bucket[text] = item

        if bucket.count > Self.maxEntriesPerKey {
            let trimmed = bucket.sorted { lhs, rhs in
                Self.boost(for: lhs.value, now: now) > Self.boost(for: rhs.value, now: now)
            }.prefix(Self.maxEntriesPerKey)
            bucket = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        table[syllableKey] = bucket

        if table.count > Self.maxKeys {
            let ranked = table.sorted { lhs, rhs in
                let lt = lhs.value.values.map(\.lastUsed).max() ?? 0
                let rt = rhs.value.values.map(\.lastUsed).max() ?? 0
                return lt > rt
            }.prefix(Self.maxKeys)
            table = Dictionary(uniqueKeysWithValues: ranked.map { ($0.key, $0.value) })
        }
        dirty = true
        let snapshot = table
        lock.unlock()

        persist(snapshot)
    }

    public func flush() {
        lock.lock()
        guard dirty else { lock.unlock(); return }
        dirty = false
        let snapshot = table
        lock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [String: [String: Entry]]) {
        guard let url else { return }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        #endif
    }

    private static func boost(for entry: Entry, now: TimeInterval) -> Double {
        let ageDays = max(0.0, (now - entry.lastUsed) / 86400.0)
        // Gentle half-life (~45 days) plus log count so repeated choices reliably climb to top-1.
        let recency = exp(-ageDays / 60.0)
        let freqBoost = 0.65 + 0.55 * log2(Double(entry.count) + 1.0)
        return min(3.2, freqBoost * (0.45 + 0.55 * recency))
    }
}
