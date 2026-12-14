import Foundation

/// Abstraction over `NSUbiquitousKeyValueStore` so iCloud settings sync is fully unit-testable.
public protocol CloudKeyValueBacking: Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

/// Live iCloud Key-Value Store backing for syncing non-secret user preferences,
/// dictionary terms, snippets, and model choices across the user's Apple devices.
public final class UbiquitousKVStoreBacking: CloudKeyValueBacking, @unchecked Sendable {
    private let store: NSUbiquitousKeyValueStore

    public init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
    }

    public func data(forKey key: String) -> Data? {
        store.data(forKey: key)
    }

    public func set(_ data: Data?, forKey key: String) {
        if let data {
            store.set(data, forKey: key)
        } else {
            store.removeObject(forKey: key)
        }
    }

    @discardableResult
    public func synchronize() -> Bool {
        store.synchronize()
    }
}

/// Versioned, non-secret settings payload stored in iCloud Key-Value Store.
///
/// Strictly excludes API keys (synced separately via end-to-end encrypted iCloud Keychain)
/// and ephemeral per-device state (keyboard background ready toggle, diagnostics, last feature).
public struct ICloudSettingsPayload: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var updatedAt: Date
    public var general: AppSettings.General
    public var languageModel: AppSettings.LanguageModel
    public var speech: AppSettings.Speech
    public var transcribe: AppSettings.FeatureSettings
    public var translate: AppSettings.Translate
    public var rewrite: AppSettings.FeatureSettings
    public var dictionary: AppSettings.Dictionary
    public var snippets: [Snippet]
    public var transcribeSystemPromptOverride: String
    public var translateSystemPromptOverride: String

    public init(from settings: AppSettings, updatedAt: Date = Date()) {
        self.schemaVersion = 1
        self.updatedAt = updatedAt
        self.general = settings.general
        self.languageModel = settings.languageModel
        self.speech = settings.speech
        self.transcribe = settings.transcribe
        self.translate = settings.translate
        self.rewrite = settings.rewrite
        self.dictionary = settings.dictionary
        self.snippets = settings.snippets
        self.transcribeSystemPromptOverride = settings.developer.transcribeSystemPromptOverride
        self.translateSystemPromptOverride = settings.developer.translateSystemPromptOverride
    }
}

/// Coordinates non-secret settings sync with iCloud Key-Value Store using
/// union-merge for dictionary terms & snippets and timestamp LWW for scalar preferences.
public struct ICloudSettingsSync: Sendable {
    public static let payloadKey = "voxt.icloud.settings.v1"
    public static let enabledDefaultsKey = KeychainStore.syncPreferenceKey
    public static let localTimestampDefaultsKey = "voxt.icloud.localSettingsUpdatedAt"

    private let backing: CloudKeyValueBacking

    public init(backing: CloudKeyValueBacking = UbiquitousKVStoreBacking()) {
        self.backing = backing
    }

    /// Reads the latest remote payload from iCloud KVS if available and decodable.
    public func readRemote() -> ICloudSettingsPayload? {
        backing.synchronize()
        guard let data = backing.data(forKey: Self.payloadKey) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ICloudSettingsPayload.self, from: data)
    }

    /// Writes the current non-secret settings snapshot to iCloud KVS.
    public func push(_ settings: AppSettings, updatedAt: Date = Date()) {
        let payload = ICloudSettingsPayload(from: settings, updatedAt: updatedAt)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload) else { return }
        backing.set(data, forKey: Self.payloadKey)
        backing.synchronize()
    }

    /// Merges remote iCloud settings into local settings:
    /// - Dictionary terms and snippets are union-merged (never silently dropping items learned on another device).
    /// - Scalar preferences use timestamp Last-Write-Wins, while preserving device-local state
    ///   (keyboard background ready flag, diagnostics, and last-used feature).
    public static func merge(
        local: AppSettings,
        localUpdatedAt: Date,
        remote: ICloudSettingsPayload
    ) -> AppSettings {
        var merged = local
        let remoteWinsScalars = remote.updatedAt > localUpdatedAt

        if remoteWinsScalars {
            merged.general = remote.general
            merged.languageModel = remote.languageModel
            merged.speech = remote.speech
            merged.transcribe = remote.transcribe
            merged.translate = remote.translate
            merged.rewrite = remote.rewrite
            merged.developer.transcribeSystemPromptOverride = remote.transcribeSystemPromptOverride
            merged.developer.translateSystemPromptOverride = remote.translateSystemPromptOverride
            merged.dictionary.enabled = remote.dictionary.enabled
            if !remote.dictionary.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || local.dictionary.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merged.dictionary.notes = remote.dictionary.notes
            }
        } else {
            if merged.dictionary.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !remote.dictionary.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merged.dictionary.notes = remote.dictionary.notes
            }
        }

        merged.dictionary.terms = unionTerms(
            primary: remoteWinsScalars ? remote.dictionary.terms : local.dictionary.terms,
            secondary: remoteWinsScalars ? local.dictionary.terms : remote.dictionary.terms
        )
        merged.snippets = unionSnippets(
            primary: remoteWinsScalars ? remote.snippets : local.snippets,
            secondary: remoteWinsScalars ? local.snippets : remote.snippets
        )

        return merged
    }

    private static func unionTerms(primary: [Term], secondary: [Term]) -> [Term] {
        var out = primary
        var seen = Set(primary.map { $0.term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        for item in secondary {
            let key = item.term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(item)
        }
        return out
    }

    private static func unionSnippets(primary: [Snippet], secondary: [Snippet]) -> [Snippet] {
        var out = primary
        var seenIDs = Set(primary.map(\.id))
        var seenTriggers = Set(primary.map { $0.trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        for item in secondary {
            let triggerKey = item.trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !seenIDs.contains(item.id), (triggerKey.isEmpty || !seenTriggers.contains(triggerKey)) else { continue }
            seenIDs.insert(item.id)
            if !triggerKey.isEmpty { seenTriggers.insert(triggerKey) }
            out.append(item)
        }
        return out
    }
}
