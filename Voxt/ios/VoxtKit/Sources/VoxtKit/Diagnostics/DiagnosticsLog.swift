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

    public init(maxEvents: Int = 400) {
        self.maxEvents = max(1, maxEvents)
    }

    public func currentConfig() -> DiagnosticsConfig {
        lock.withLock { config }
    }

    public func setConfig(_ newConfig: DiagnosticsConfig) {
        lock.withLock {
            let wasEnabled = config.enabled
            config = newConfig
            if wasEnabled && !newConfig.enabled {
                buffer.removeAll(keepingCapacity: false)
            }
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
