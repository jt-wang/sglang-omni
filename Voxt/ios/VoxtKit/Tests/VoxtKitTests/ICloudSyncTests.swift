import Foundation
import Testing
@testable import VoxtBridge
@testable import VoxtKit
@testable import VoxtUI

private final class FakeCloudKVBacking: CloudKeyValueBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func data(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    func set(_ data: Data?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let data {
            storage[key] = data
        } else {
            storage.removeValue(forKey: key)
        }
    }

    @discardableResult
    func synchronize() -> Bool { true }
}

private final class RecordingSyncKeyStore: SyncCapableKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    var migrations: [(accounts: Set<String>, synchronizable: Bool)] = []

    init(_ initial: [String: String] = [:]) {
        self.values = initial
    }

    func key(_ account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func setKey(_ key: String?, for account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let key, !key.isEmpty {
            values[account] = key
        } else {
            values.removeValue(forKey: account)
        }
    }

    func migrateKeys(accounts: [String], toSynchronizable synchronizable: Bool) {
        lock.lock()
        defer { lock.unlock() }
        migrations.append((Set(accounts), synchronizable))
    }
}

@MainActor
@Suite struct ICloudSyncTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "voxt.icloud.test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    @Test func mergeUnionsDictionaryAndSnippetsWhileRespectingTimestampsAndDeviceState() {
        var local = AppSettings()
        local.languageModel = .init(preset: "openai", model: "gpt-4.1-mini")
        local.keyboard.ready = true
        local.diagnostics.enabled = true
        local.lastFeature = .rewrite
        local.dictionary.terms = [Term(term: "Voxt"), Term(term: "LocalTerm")]
        local.snippets = [Snippet(trigger: "addr", text: "Tokyo")]

        var remoteSettings = AppSettings()
        remoteSettings.languageModel = .init(preset: "deepseek", model: "deepseek-chat")
        remoteSettings.translate.targetLanguage = "ja"
        remoteSettings.keyboard.ready = false
        remoteSettings.diagnostics.enabled = false
        remoteSettings.lastFeature = .transcribe
        remoteSettings.dictionary.terms = [Term(term: "voxt"), Term(term: "CloudTerm")]
        remoteSettings.snippets = [Snippet(trigger: "sig", text: "Best, Jingtao")]

        let tOld = Date(timeIntervalSince1970: 1_797_000_000)
        let tNew = Date(timeIntervalSince1970: 1_797_001_000)
        let payload = ICloudSettingsPayload(from: remoteSettings, updatedAt: tNew)

        let merged = ICloudSettingsSync.merge(local: local, localUpdatedAt: tOld, remote: payload)

        // Remote newer scalar prefs win.
        #expect(merged.languageModel.preset == "deepseek")
        #expect(merged.translate.targetLanguage == "ja")
        // Device-local state is NEVER clobbered by remote iCloud payload.
        #expect(merged.keyboard.ready == true)
        #expect(merged.diagnostics.enabled == true)
        #expect(merged.lastFeature == .rewrite)
        // Dictionary and snippets union-merge cleanly without case duplicates.
        let termNames = Set(merged.dictionary.terms.map { $0.term.lowercased() })
        #expect(termNames == Set(["voxt", "localterm", "cloudterm"]))
        #expect(merged.dictionary.terms.count == 3)
        let snippetTriggers = Set(merged.snippets.map(\.trigger))
        #expect(snippetTriggers == Set(["addr", "sig"]))
    }

    @Test func appModelRestoresFromICloudPushesUpdatesAndMigratesKeychainOnToggle() throws {
        let backing = FakeCloudKVBacking()
        let cloudSync = ICloudSettingsSync(backing: backing)

        var seed = AppSettings()
        seed.languageModel = .init(preset: "openai", model: "gpt-4.1-mini")
        seed.translate.targetLanguage = "ja"
        seed.dictionary.terms = [Term(term: "SGLang")]
        cloudSync.push(seed, updatedAt: Date(timeIntervalSince1970: 1_797_100_000))

        // Verify raw serialized iCloud payload never contains secret-looking keys.
        let rawPayload = try #require(backing.data(forKey: ICloudSettingsSync.payloadKey))
        let rawJSON = String(decoding: rawPayload, as: UTF8.self)
        #expect(!rawJSON.contains("sk-"))

        let dir = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = RecordingSyncKeyStore([KeyAccount.languageModel("openai"): "sk-synced-123"])
        let defaults = freshDefaults()

        let model = AppModel(
            core: FakeCore(),
            keys: keys,
            recorder: FakeRecorder(),
            directory: dir,
            saveDelay: .zero,
            cloudSync: cloudSync,
            defaults: defaults,
            microphoneAllowed: { true }
        )

        #expect(model.iCloudSyncEnabled == true)
        #expect(model.restoredFromICloud == true)
        #expect(model.settings.translate.targetLanguage == "ja")
        #expect(model.settings.dictionary.terms.contains { $0.term == "SGLang" })

        // Local edits push back to iCloud when enabled.
        model.settings.translate.targetLanguage = "fr"
        model.saveNow()
        #expect(cloudSync.readRemote()?.translate.targetLanguage == "fr")

        // Turning off iCloud sync migrates Keychain to device-only and stops pushing to iCloud KVS.
        model.setICloudSyncEnabled(false)
        #expect(model.iCloudSyncEnabled == false)
        #expect(keys.migrations.last?.synchronizable == false)
        #expect(keys.migrations.last?.accounts.contains(KeyAccount.languageModel("openai")) == true)

        model.settings.translate.targetLanguage = "de"
        model.saveNow()
        #expect(cloudSync.readRemote()?.translate.targetLanguage == "fr")

        // Turning back on migrates Keychain back to synchronizable and pushes latest settings.
        model.setICloudSyncEnabled(true)
        #expect(keys.migrations.last?.synchronizable == true)
        #expect(cloudSync.readRemote()?.translate.targetLanguage == "de")
    }
}
