import Foundation

public enum DiagnosticsCategory: String, Codable, Sendable {
    case app
    case audio
    case asr
    case headstart
    case llm
    case keyboard
    case session
}

public struct DiagnosticsConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var includeTextContent: Bool
    public var includePrompts: Bool
    public var includeAudioDiagnostics: Bool

    public init(
        enabled: Bool = false,
        includeTextContent: Bool = false,
        includePrompts: Bool = false,
        includeAudioDiagnostics: Bool = false
    ) {
        self.enabled = enabled
        self.includeTextContent = includeTextContent
        self.includePrompts = includePrompts
        self.includeAudioDiagnostics = includeAudioDiagnostics
    }
}

public struct DiagnosticsEvent: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let category: DiagnosticsCategory
    public let name: String
    public let durationMs: Int?
    public let fields: [String: String]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: DiagnosticsCategory,
        name: String,
        durationMs: Int? = nil,
        fields: [String: String] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.name = name
        self.durationMs = durationMs
        self.fields = fields
    }
}

/// Thread-safe, privacy-tiered ring-buffer diagnostics logger for troubleshooting.
/// Off by default (zero overhead); when enabled, redacts text/prompts unless
/// explicitly opted in and always strips API keys / auth tokens.
public final class DiagnosticsLog: @unchecked Sendable {
    public static let shared = DiagnosticsLog()

    private static let textKeys: Set<String> = ["speech", "result", "partial", "source", "text"]
    private static let promptKeys: Set<String> = ["prompt", "rules", "system"]
    private static let secretFragments: [String] = ["key", "token", "secret", "auth", "password"]

    private let maxEvents: Int
    private let lock = NSLock()
    private var config = DiagnosticsConfig()
    private var buffer: [DiagnosticsEvent] = []
    private let audioComparisonDir: URL

    public init(maxEvents: Int = 400, audioComparisonDir: URL? = nil) {
        self.maxEvents = max(1, maxEvents)
        self.audioComparisonDir = audioComparisonDir ?? FileManager.default.temporaryDirectory.appendingPathComponent("voxt-diag-audio", isDirectory: true)
    }

    public func currentConfig() -> DiagnosticsConfig {
        lock.withLock { config }
    }

    public func setConfig(_ newConfig: DiagnosticsConfig) {
        let shouldPurgeAudio: Bool = lock.withLock {
            let wasEnabled = config.enabled
            let hadAudio = config.includeAudioDiagnostics
            config = newConfig
            if wasEnabled && !newConfig.enabled {
                buffer.removeAll(keepingCapacity: false)
            }
            return (!newConfig.enabled || !newConfig.includeAudioDiagnostics) && (wasEnabled || hadAudio)
        }
        if shouldPurgeAudio {
            removeAudioComparisonFiles()
        }
    }

    public func record(
        _ category: DiagnosticsCategory,
        _ name: String,
        durationMs: Int? = nil,
        fields: [String: String] = [:]
    ) {
        let cfg: DiagnosticsConfig = lock.withLock { config }
        guard cfg.enabled else { return }

        var sanitized: [String: String] = [:]
        sanitized.reserveCapacity(fields.count)
        for (rawKey, rawValue) in fields {
            let key = rawKey.lowercased()
            if Self.isSecretField(key: key, value: rawValue) {
                sanitized[rawKey] = "[REDACTED]"
            } else if Self.textKeys.contains(key) {
                sanitized[rawKey] = cfg.includeTextContent ? rawValue : "<redacted len=\(rawValue.count)>"
            } else if Self.promptKeys.contains(key) {
                sanitized[rawKey] = cfg.includePrompts ? rawValue : "<redacted len=\(rawValue.count)>"
            } else {
                sanitized[rawKey] = rawValue
            }
        }

        let event = DiagnosticsEvent(
            category: category,
            name: name,
            durationMs: durationMs,
            fields: sanitized
        )
        lock.withLock {
            guard config.enabled else { return }
            if buffer.count >= maxEvents {
                buffer.removeFirst(buffer.count - maxEvents + 1)
            }
            buffer.append(event)
        }
    }

    public func events() -> [DiagnosticsEvent] {
        lock.withLock { buffer }
    }

    public var count: Int {
        lock.withLock { buffer.count }
    }

    public func clear() {
        lock.withLock {
            buffer.removeAll(keepingCapacity: false)
        }
        removeAudioComparisonFiles()
    }

    /// Opt-in A/B audio snapshot paths (only populated when both `enabled` and
    /// `includeAudioDiagnostics` are true).
    public struct AudioComparison: Equatable, Sendable {
        public let rawURL: URL
        public let cleanedURL: URL?
        public let capturedAt: Date
    }

    /// Saves the most recent raw recording WAV for opt-in audio diagnostics.
    /// No-op unless both debug logging and `includeAudioDiagnostics` are enabled.
    public func saveRawAudioSnapshot(samples: [Float], sampleRate: Int = Recording.sampleRate) {
        let cfg = currentConfig()
        guard cfg.enabled, cfg.includeAudioDiagnostics, !samples.isEmpty else { return }
        let wav = WAV.encode(samples, sampleRate: sampleRate)
        let dir = audioComparisonDir
        let rawURL = dir.appendingPathComponent("voxt-last-raw.wav")
        let cleanedURL = dir.appendingPathComponent("voxt-last-cleaned.wav")
        lock.withLock {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: cleanedURL)
            try? wav.write(to: rawURL, options: .atomic)
        }
    }

    /// Saves the denoised/leveled WAV paired with the latest raw audio snapshot.
    public func saveCleanedAudioSnapshot(samples: [Float], sampleRate: Int = Recording.sampleRate) {
        let cfg = currentConfig()
        guard cfg.enabled, cfg.includeAudioDiagnostics, !samples.isEmpty else { return }
        let wav = WAV.encode(samples, sampleRate: sampleRate)
        let dir = audioComparisonDir
        let cleanedURL = dir.appendingPathComponent("voxt-last-cleaned.wav")
        lock.withLock {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? wav.write(to: cleanedURL, options: .atomic)
        }
    }

    /// Returns the last saved raw (and optional denoised) WAV URLs when opt-in
    /// audio diagnostics are enabled.
    public func latestAudioComparison() -> AudioComparison? {
        let cfg = currentConfig()
        guard cfg.enabled, cfg.includeAudioDiagnostics else { return nil }
        return lock.withLock {
            let rawURL = audioComparisonDir.appendingPathComponent("voxt-last-raw.wav")
            guard FileManager.default.fileExists(atPath: rawURL.path) else { return nil }
            let cleanedURL = audioComparisonDir.appendingPathComponent("voxt-last-cleaned.wav")
            let hasCleaned = FileManager.default.fileExists(atPath: cleanedURL.path)
            let mtime = (try? FileManager.default.attributesOfItem(atPath: rawURL.path)[.modificationDate] as? Date) ?? Date()
            return AudioComparison(rawURL: rawURL, cleanedURL: hasCleaned ? cleanedURL : nil, capturedAt: mtime)
        }
    }

    private func removeAudioComparisonFiles() {
        lock.withLock {
            try? FileManager.default.removeItem(at: audioComparisonDir)
        }
    }

    /// Computes non-sensitive raw capture acoustic metrics over 16 kHz mono samples
    /// so every dictation records floor, speech level, SNR, silence ratios, and
    /// clipping/low-volume warnings without storing any voice content.
    public static func analyzeRawAudio(_ samples: [Float], sampleRate: Int = Recording.sampleRate) -> [String: String] {
        guard !samples.isEmpty, sampleRate > 0 else { return ["samples": "0"] }
        let minDB = -120.0
        let frameSamples = max(sampleRate * 20 / 1000, 1)
        var totalSq = 0.0
        var maxAbs = 0.0
        var clipped = 0
        for s in samples {
            let v = Double(s)
            totalSq += v * v
            let a = abs(v)
            if a > maxAbs { maxAbs = a }
            if a >= 0.99 { clipped += 1 }
        }
        let rms = sqrt(totalSq / Double(samples.count))
        let rmsDB = rms > 0 ? max(20.0 * log10(rms), minDB) : minDB
        let peakDB = maxAbs > 0 ? max(20.0 * log10(maxAbs), minDB) : minDB

        let frameCount = max(samples.count / frameSamples, 1)
        var frameDBs: [Double] = []
        frameDBs.reserveCapacity(frameCount)
        for f in 0..<frameCount {
            let start = f * frameSamples
            let end = min(start + frameSamples, samples.count)
            var sq = 0.0
            for i in start..<end {
                let v = Double(samples[i])
                sq += v * v
            }
            let r = sqrt(sq / Double(max(end - start, 1)))
            frameDBs.append(r > 0 ? max(20.0 * log10(r), minDB) : minDB)
        }
        let sorted = frameDBs.sorted()
        func pct(_ p: Double) -> Double {
            let idx = min(max(Int((Double(sorted.count - 1) * p).rounded()), 0), sorted.count - 1)
            return sorted[idx]
        }
        let p10 = pct(0.10)
        let p90 = pct(0.90)
        let snr = max(0.0, p90 - p10)
        let speechThresh = max(p10 + 6.0, -58.0)
        let silentFrames = frameDBs.filter { $0 < speechThresh }.count
        let silencePct = Int((Double(silentFrames) / Double(frameDBs.count) * 100.0).rounded())

        let firstSpeech = frameDBs.firstIndex(where: { $0 >= speechThresh }) ?? frameDBs.count
        let lastSpeech = frameDBs.lastIndex(where: { $0 >= speechThresh }) ?? -1
        let leadSilMs = firstSpeech * 20
        let trailSilMs = lastSpeech >= 0 ? (frameDBs.count - 1 - lastSpeech) * 20 : frameDBs.count * 20

        var warnings: [String] = []
        if p90 < -42.0 { warnings.append("lowVolume") }
        if p10 > -36.0 { warnings.append("highNoiseFloor") }
        if snr < 10.0 && p90 > -55.0 { warnings.append("lowSNR") }
        if clipped > 0 { warnings.append("clipping") }

        var fields: [String: String] = [
            "durMs": "\(samples.count * 1000 / sampleRate)",
            "rmsDB": String(format: "%.1f", rmsDB),
            "peakDB": String(format: "%.1f", peakDB),
            "p10FloorDB": String(format: "%.1f", p10),
            "p90SpeechDB": String(format: "%.1f", p90),
            "estSNRDB": String(format: "%.1f", snr),
            "silencePct": "\(silencePct)%",
            "leadSilMs": "\(leadSilMs)",
            "trailSilMs": "\(trailSilMs)",
            "clipped": "\(clipped)",
        ]
        if !warnings.isEmpty {
            fields["warn"] = warnings.joined(separator: ",")
        }
        return fields
    }

    public func exportReport(
        appVersion: String,
        osVersion: String,
        speechEngine: String,
        llmPreset: String
    ) -> String {
        let (cfg, snapshot) = lock.withLock { (config, buffer) }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = [
            "Voxt iOS Diagnostics Report",
            "App: \(appVersion)",
            "OS: \(osVersion)",
            "Speech: \(speechEngine) | LLM: \(llmPreset)",
            "Privacy: text=\(cfg.includeTextContent ? "on" : "redacted") prompts=\(cfg.includePrompts ? "on" : "redacted") audio=\(cfg.includeAudioDiagnostics ? "on" : "off")",
            "Events (\(snapshot.count)):",
        ]
        for event in snapshot {
            var line = "[\(iso.string(from: event.timestamp))] [\(event.category.rawValue)] \(event.name)"
            if let ms = event.durationMs {
                line += " (\(ms)ms)"
            }
            if !event.fields.isEmpty {
                let pairs = event.fields.keys.sorted().map { "\($0)=\(event.fields[$0] ?? "")" }.joined(separator: " ")
                line += " | \(pairs)"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func isSecretField(key: String, value: String) -> Bool {
        if secretFragments.contains(where: { key.contains($0) }) {
            return true
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("sk-") || trimmed.hasPrefix("Bearer ") || trimmed.hasPrefix("bearer ") {
            return true
        }
        return false
    }
}
