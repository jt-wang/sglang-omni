import SwiftUI
import VoxtBridge
import VoxtDesign
import VoxtKit

/// Settings: concise ASR -> LLM -> Keyboard hierarchy with collapsible personalisation,
/// native search, and a desktop sync extension slot.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""
    @State private var showDictionary = false
    @State private var copiedVersion = false
    @State private var includeExportKeys = false
    @State private var exportedLibraryURL: URL?
    @State private var exportLibraryError: String?
    @State private var versionTapCount = 0
    @State private var lastVersionTap = Date.distantPast
    @State private var developerUnlockedNotice = false
    @State private var confirmResetStep1 = false
    @State private var confirmResetStep2 = false
    @State private var resetCompletedNotice = false
    @Environment(\.voxtTheme) private var theme

    private var query: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matches(_ terms: String...) -> Bool {
        guard !query.isEmpty else { return true }
        return terms.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private var showPipelineSection: Bool {
        matches(L("Speech models"), L("Turns your voice into text"), model.speechDisplayName, "asr", "whisper")
            || matches(L("Language models"), L("Cleans up, translates, and rewrites text"), llmRowValue, "llm", "api", "key")
            || matches(L("Voxt keyboard"), L("Speak in any app"), L("Keyboard"))
    }

    private var showFeaturesSection: Bool {
        matches(L("Transcribe"), transcribeSummary)
            || matches(L("Translate"), model.languageName(model.settings.translate.targetLanguage))
            || matches(L("Rewrite"), L("Clean up speech"), L("Raw"))
    }

    private var showLanguagesSection: Bool {
        matches(L("Languages"), L("App language"), L("Main language"), L("Other languages I speak"))
    }

    private var showDictionarySection: Bool {
        matches(L("Dictionary"), L("Snippets"), L("Terms"), L("Notes"))
    }

    private var showICloudSection: Bool {
        matches(
            L("iCloud sync"),
            L("Import settings…"),
            L("Export & share settings…"),
            "icloud", "keychain", "sync", "backup", "mac", "airdrop", "import", "export", "library",
            "钥匙串", "同步", "备份", "云", "电脑", "导入", "导出", "迁移"
        )
    }

    private var showDeveloperSection: Bool {
        matches(L("Developer options"), "developer", "prompt", "streaming", "headstart", "开发者", "提示词")
    }

    private var showDiagnosticsSection: Bool {
        matches(L("Debug diagnostics"), L("Diagnostics"), "debug", "log", "telemetry", "trace")
    }

    private var showAboutSection: Bool {
        matches(L("Open source licenses"), L("Version"), "license", "open source", "acknowledgements", "version", "开源", "协议", "致谢", "版本")
    }

    private var showResetSection: Bool {
        matches(
            L("Reset all data…"),
            L("Clear history, recordings, and lifetime voice milestones"),
            "reset", "clear", "erase", "wipe", "milestone", "stats", "insights", "data",
            "重置", "清空", "清零", "战绩", "里程碑", "数据"
        )
    }

    private var hasAnyMatch: Bool {
        showPipelineSection || showFeaturesSection || showLanguagesSection || showDictionarySection || showICloudSection || showDeveloperSection || showDiagnosticsSection || showResetSection || showAboutSection
    }

    var body: some View {
        Form {
            if !hasAnyMatch {
                Section {
                    VoxtEmptyState(symbol: "magnifyingglass", title: L("No matching settings."))
                        .listRowBackground(Color.clear)
                }
            }

            if showPipelineSection {
                Section {
                    if matches(L("Speech models"), L("Turns your voice into text"), model.speechDisplayName, "asr", "whisper") {
                        NavigationLink {
                            SpeechSettings(model: model)
                        } label: {
                            VoxtSettingRow(
                                title: L("Speech models"),
                                subtitle: L("Turns your voice into text"),
                                value: model.speechDisplayName,
                                statusActive: true
                            )
                        }
                        .accessibilityIdentifier("settings.speechModels")
                    }

                    if matches(L("Language models"), L("Cleans up, translates, and rewrites text"), llmRowValue, "llm", "api", "key") {
                        NavigationLink {
                            LanguageModelSettings(model: model)
                        } label: {
                            VoxtSettingRow(
                                title: L("Language models"),
                                subtitle: L("Cleans up, translates, and rewrites text"),
                                value: llmRowValue,
                                statusActive: model.llmReady,
                                valueLineLimit: nil
                            )
                        }
                        .accessibilityIdentifier("settings.languageModels")
                    }

                    if matches(L("Voxt keyboard"), L("Speak in any app"), L("Keyboard")) {
                        NavigationLink {
                            KeyboardSettings(model: model)
                        } label: {
                            VoxtSettingRow(
                                title: L("Voxt keyboard"),
                                subtitle: L("Speak in any app"),
                                value: model.keyboardActive ? L("Ready") : L("Guide"),
                                statusActive: model.keyboardActive ? true : nil
                            )
                        }
                        .accessibilityIdentifier("settings.keyboard")
                    }
                } header: {
                    VoxtSectionHeader(L("Models"))
                        .textCase(nil)
                }
            }

            if showFeaturesSection {
                Section {
                    if matches(L("Transcribe"), transcribeSummary) {
                        NavigationLink {
                            FeatureSettingsView(title: L("Transcribe"), feature: $model.settings.transcribe, structure: true)
                        } label: {
                            VoxtSettingRow(
                                title: L("Transcribe"),
                                value: transcribeSummary
                            )
                        }
                    }

                    if matches(L("Translate"), model.languageName(model.settings.translate.targetLanguage)) {
                        NavigationLink {
                            TranslateSettings(model: model)
                        } label: {
                            VoxtSettingRow(
                                title: L("Translate"),
                                value: model.languageName(model.settings.translate.targetLanguage)
                            )
                        }
                    }

                    if matches(L("Rewrite"), L("Clean up speech"), L("Raw")) {
                        NavigationLink {
                            FeatureSettingsView(title: L("Rewrite"), feature: $model.settings.rewrite, structure: false)
                        } label: {
                            VoxtSettingRow(
                                title: L("Rewrite"),
                                value: model.settings.rewrite.cleanup ? L("Clean up speech") : L("Raw")
                            )
                        }
                    }
                } header: {
                    VoxtSectionHeader(L("Features"))
                        .textCase(nil)
                }
            }

            if showLanguagesSection || showDictionarySection {
                Section {
                    if showLanguagesSection {
                        Picker(L("App language"), selection: $model.settings.general.language) {
                            Text(L("Same as this iPhone")).tag("")
                            ForEach(AppLocalization.supported, id: \.self) { tag in
                                Text(AppLocalization.displayName(tag)).tag(tag)
                            }
                        }
                        .accessibilityIdentifier("settings.appLanguage")

                        LanguagePicker(
                            model: model,
                            title: L("Main language"),
                            code: $model.settings.general.mainLanguage,
                            automatic: true
                        )

                        NavigationLink {
                            OtherLanguages(model: model)
                        } label: {
                            VoxtSettingRow(
                                title: L("Other languages I speak"),
                                value: model.settings.general.otherLanguages.isEmpty
                                    ? nil
                                    : "\(model.settings.general.otherLanguages.count)"
                            )
                        }
                    }

                    if showDictionarySection {
                        DisclosureGroup(isExpanded: Binding(
                            get: { !query.isEmpty || showDictionary },
                            set: { showDictionary = $0 }
                        )) {
                            NavigationLink {
                                DictionarySettings(model: model)
                            } label: {
                                VoxtSettingRow(
                                    title: L("Dictionary"),
                                    value: dictionarySummary
                                )
                            }

                            NavigationLink {
                                SnippetSettings(model: model)
                            } label: {
                                VoxtSettingRow(
                                    title: L("Snippets"),
                                    value: model.settings.snippets.isEmpty ? nil : "\(model.settings.snippets.count)"
                                )
                            }
                        } label: {
                            VoxtSettingRow(
                                title: L("Dictionary"),
                                value: dictionarySummary
                            )
                        }
                    }
                } header: {
                    VoxtSectionHeader(L("Languages & dictionary"))
                        .textCase(nil)
                }
            }

            if let syncProvider = model.syncProvider, query.isEmpty {
                Section {
                    HStack {
                        VoxtSettingRow(
                            title: L("Desktop sync"),
                            subtitle: syncProvider.displayName,
                            statusActive: model.syncStatus != .localOnly
                        )
                        Button(model.syncStatus == .syncing ? L("Syncing…") : L("Sync now")) {
                            Task { await model.syncWithDesktop() }
                        }
                        .buttonStyle(.voxt(.secondary, size: .compact))
                        .disabled(model.syncStatus == .syncing)
                    }
                }
            }

            if showICloudSection {
                Section {
                    Toggle(
                        isOn: Binding(
                            get: { model.iCloudSyncEnabled },
                            set: { model.setICloudSyncEnabled($0) }
                        )
                    ) {
                        VoxtSettingRow(
                            title: L("iCloud sync"),
                            subtitle: model.iCloudSyncEnabled
                                ? L("Keys in iCloud Keychain, settings in iCloud")
                                : L("Stored only on this iPhone")
                        )
                    }
                    .accessibilityIdentifier("settings.icloudSync")

                    Button {
                        model.choosingLibrary = true
                    } label: {
                        HStack {
                            VoxtSettingRow(
                                title: L("Import settings…"),
                                subtitle: L("From Mac or another iPhone (.voxtlibrary)")
                            )
                            Spacer()
                            if model.readingLibrary {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(theme.colors.textSecondary.color)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.readingLibrary)
                    .accessibilityIdentifier("settings.library.import")

                    Button {
                        exportLibraryError = nil
                        Task {
                            do {
                                exportedLibraryURL = try await model.exportLibrary(includeKeys: includeExportKeys)
                            } catch {
                                exportLibraryError = error.localizedDescription
                            }
                        }
                    } label: {
                        HStack {
                            VoxtSettingRow(
                                title: L("Export & share settings…"),
                                subtitle: L("Set up Mac or back up as .voxtlibrary")
                            )
                            Spacer()
                            if model.exportingLibrary {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(theme.colors.textSecondary.color)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.exportingLibrary)
                    .accessibilityIdentifier("settings.library.export")

                    Toggle(isOn: $includeExportKeys) {
                        VoxtSettingRow(
                            title: L("Include API keys in export"),
                            subtitle: L("Off by default; resets after sharing")
                        )
                    }
                    .disabled(model.exportingLibrary)
                    .accessibilityIdentifier("settings.library.keys")

                    if includeExportKeys {
                        Text(L("The exported file will hold your API keys in plain text. Send it only to your own devices via AirDrop, and delete it once imported."))
                            .voxtText(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let exportLibraryError {
                        Text(L("Could not export the settings: %@", exportLibraryError))
                            .voxtText(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    VoxtSectionHeader(L("Sync & backup"))
                        .textCase(nil)
                } footer: {
                    Text(
                        model.iCloudSyncEnabled
                            ? L("API keys sync end-to-end encrypted through iCloud Keychain, and settings sync via iCloud across your iPhone and iPad. Use .voxtlibrary files to transfer settings both ways with Voxt on Mac (Settings → Storage) or keep a local backup.")
                            : L("API keys and settings stay strictly on this iPhone. Use .voxtlibrary files to transfer settings both ways with Voxt on Mac (Settings → Storage) or keep a local backup.")
                    )
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if showDeveloperSection || showDiagnosticsSection {
                Section {
                    if showDeveloperSection {
                        NavigationLink {
                            DeveloperSettings(model: model)
                        } label: {
                            VoxtSettingRow(
                                title: L("Developer options"),
                                subtitle: L("Latency tuning and prompt overrides")
                            )
                        }
                        .accessibilityIdentifier("settings.developer")
                    }

                    if showDiagnosticsSection {
                        NavigationLink {
                            DiagnosticsSettings(model: model)
                        } label: {
                            VoxtSettingRow(
                                title: L("Debug diagnostics"),
                                value: model.settings.diagnostics.enabled ? L("On") : L("Off")
                            )
                        }
                        .accessibilityIdentifier("settings.diagnostics")
                    }
                }
            }

            if query.isEmpty {
                Section {
                    // The keys' home follows the iCloud sync switch (KeychainStore, synchronizable when on).
                    Text(model.iCloudSyncEnabled
                        ? L("With \"Only on this iPhone\" on, your speech stays on this device; turning it off lets Apple's servers help recognise it, and a remote speech model sends audio to that service. Text goes only to the language model you set up; API keys sync through iCloud Keychain, end-to-end encrypted by Apple.")
                        : L("With \"Only on this iPhone\" on, your speech stays on this device; turning it off lets Apple's servers help recognise it, and a remote speech model sends audio to that service. Text goes only to the language model you set up; API keys stay only on this iPhone."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 2)
                }
            }

            if showResetSection {
                Section {
                    Button(role: .destructive) {
                        VoxtHaptics.selection()
                        confirmResetStep1 = true
                    } label: {
                        HStack(spacing: VoxtSpacing.sp3) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Reset all data…"))
                                    .voxtText(.body)
                                    .foregroundStyle(.red)
                                Text(resetCompletedNotice
                                     ? L("Reset complete")
                                     : L("Clear history, recordings, and lifetime voice milestones"))
                                    .voxtText(.caption)
                                    .foregroundStyle(theme.colors.textSecondary.color)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("settings.resetAllData")
                } footer: {
                    Text(L("Clearing history keeps your lifetime voice milestones. Only this reset zeroes your milestones too. Model settings and API keys are kept."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if showAboutSection {
                Section {
                    if query.isEmpty || matches(L("Open source licenses"), "license", "open source", "acknowledgements", "开源", "协议", "致谢") {
                        NavigationLink {
                            OpenSourceLicensesView()
                        } label: {
                            VoxtSettingRow(
                                title: L("Open source licenses")
                            )
                        }
                        .accessibilityIdentifier("settings.openSourceLicenses")
                    }

                    if query.isEmpty || matches(L("Version"), "version", "版本") {
                        Button {
                            Clipboard.copy("Voxt \(AppBuildInfo.currentDisplay)")
                            VoxtHaptics.lightImpact()
                            copiedVersion = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copiedVersion = false
                            }
                        } label: {
                            VoxtSettingRow(
                                title: L("Version"),
                                value: copiedVersion ? L("Copied") : AppBuildInfo.currentDisplay
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.version")
                    }
                }
            }

            if query.isEmpty {
                #if DEBUG
                Section {
                    NavigationLink {
                        VoxtDesignCatalogView()
                    } label: {
                        VoxtSettingRow(
                            title: "VoxtDesign",
                            value: "Catalog"
                        )
                    }
                }
                #endif
            }
        }
        .voxtGroupedSurface()
        .searchable(text: $search, prompt: L("Search settings"))
        .navigationTitle(L("Settings"))
        .onDisappear { AppModel.removeExports() }
        .confirmationDialog(
            L("Reset all voice data and milestones?"),
            isPresented: $confirmResetStep1,
            titleVisibility: .visible
        ) {
            Button(L("Continue…"), role: .destructive) {
                confirmResetStep2 = true
            }
        } message: {
            Text(L("This permanently deletes all transcripts, saved audio recordings, diagnostic logs, and your lifetime voice milestones. Model settings and API keys are kept."))
        }
        .alert(L("Permanently reset everything?"), isPresented: $confirmResetStep2) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Reset everything"), role: .destructive) {
                model.resetAllData()
                VoxtHaptics.lightImpact()
                resetCompletedNotice = true
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    resetCompletedNotice = false
                }
            }
        } message: {
            Text(L("All transcripts, audio recordings, and lifetime voice milestones will be permanently wiped to zero. This cannot be undone."))
        }
        #if os(iOS)
        .sheet(isPresented: Binding(
            get: { exportedLibraryURL != nil },
            set: { if !$0 {
                exportedLibraryURL = nil
                includeExportKeys = false
                AppModel.removeExports()
            } }
        )) {
            if let url = exportedLibraryURL {
                LibraryShareSheet(url: url) {
                    exportedLibraryURL = nil
                    includeExportKeys = false
                    AppModel.removeExports()
                }
                .presentationDetents([.medium, .large])
            }
        }
        #endif
    }

    private var llmRowValue: String {
        let modelID = model.settings.languageModel.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !modelID.isEmpty {
            return model.llmDisplayName + "\n" + modelID // own line, so a long service name never splits the model
        }
        return model.llmDisplayName
    }

    private var transcribeSummary: String {
        if !model.settings.transcribe.cleanup { return L("Raw") }
        return model.settings.transcribe.structure ? L("Lists and paragraphs") : L("Clean up speech")
    }

    private var dictionarySummary: String {
        if !model.settings.dictionary.enabled { return L("Off") }
        let count = model.settings.dictionary.terms.count
        return count == 0 ? L("On") : "\(count)"
    }

    private func handleVersionTap() {
        let now = Date()
        if now.timeIntervalSince(lastVersionTap) > 3 {
            versionTapCount = 0
        }
        lastVersionTap = now
        versionTapCount += 1

        if !model.settings.developer.enabled && versionTapCount >= 5 {
            versionTapCount = 0
            model.settings.developer.enabled = true
            VoxtHaptics.success()
            developerUnlockedNotice = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                developerUnlockedNotice = false
            }
            return
        }

        Clipboard.copy("Voxt \(AppBuildInfo.currentDisplay)")
        VoxtHaptics.lightImpact()
        copiedVersion = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedVersion = false
        }
    }
}

struct DeveloperSettings: View {
    @ObservedObject var model: AppModel
    @State private var resetDone = false
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Form {
            Section {
                Toggle(L("Live streaming recognition"), isOn: $model.settings.developer.liveStreamingEnabled)
                Toggle(L("Speculative pre-cleanup"), isOn: $model.settings.developer.speculativeHeadStartEnabled)
                Toggle(L("Predicted outputs (OpenAI)"), isOn: $model.settings.developer.predictedOutputsEnabled)
            } header: {
                VoxtSectionHeader(L("Latency & pipeline"))
                    .textCase(nil)
            } footer: {
                Text(L("Streams audio while you speak, pre-runs cleanup on pauses, and uses OpenAI Predicted Outputs on supported models to accelerate cleanup."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }

            Section {
                Toggle(L("In-keyboard mic (experimental)"), isOn: $model.settings.developer.experimentalInKeyboardMic)
                    .accessibilityIdentifier("developer.experimentalInKeyboardMic")
            } header: {
                VoxtSectionHeader(L("Experimental"))
                    .textCase(nil)
            } footer: {
                Text(L("Captures audio directly in the keyboard via an isolated WebKit bridge so the mic indicator only lights while speaking. Works standalone with OpenAI-compatible remote speech services and falls back to the Voxt app automatically if unavailable."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }

            Section {
                NavigationLink {
                    DeveloperPromptOverrideView(
                        model: model,
                        title: L("Transcribe system prompt"),
                        isTranslate: false,
                        overrideText: $model.settings.developer.transcribeSystemPromptOverride
                    )
                } label: {
                    VoxtSettingRow(
                        title: L("Transcribe system prompt"),
                        value: model.settings.developer.transcribeSystemPromptOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? L("Built-in")
                            : L("Overridden")
                    )
                }

                NavigationLink {
                    DeveloperPromptOverrideView(
                        model: model,
                        title: L("Translate system prompt"),
                        isTranslate: true,
                        overrideText: $model.settings.developer.translateSystemPromptOverride
                    )
                } label: {
                    VoxtSettingRow(
                        title: L("Translate system prompt"),
                        value: model.settings.developer.translateSystemPromptOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? L("Built-in")
                            : L("Overridden")
                    )
                }
            } header: {
                VoxtSectionHeader(L("Built-in system prompts"))
                    .textCase(nil)
            } footer: {
                Text(L("Inspect the exact shared system prompts built into Voxt or override them completely. Leave empty to use the built-in template."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }

            Section {
                NavigationLink {
                    FeatureSettingsView(title: L("Transcribe"), feature: $model.settings.transcribe, structure: true)
                } label: {
                    VoxtSettingRow(
                        title: L("Transcribe"),
                        value: model.settings.transcribe.prompt.isEmpty ? L("Default") : L("Custom")
                    )
                }

                NavigationLink {
                    TranslateSettings(model: model)
                } label: {
                    VoxtSettingRow(
                        title: L("Translate"),
                        value: model.settings.translate.prompt.isEmpty ? L("Default") : L("Custom")
                    )
                }

                NavigationLink {
                    FeatureSettingsView(title: L("Rewrite"), feature: $model.settings.rewrite, structure: false)
                } label: {
                    VoxtSettingRow(
                        title: L("Rewrite"),
                        value: model.settings.rewrite.prompt.isEmpty ? L("Default") : L("Custom")
                    )
                }
            } header: {
                VoxtSectionHeader(L("Prompt rules"))
                    .textCase(nil)
            }

            Section {
                Button {
                    model.settings.resetDeveloperDefaults()
                    VoxtHaptics.success()
                    resetDone = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        resetDone = false
                    }
                } label: {
                    VoxtSettingRow(
                        title: resetDone ? L("Defaults restored") : L("Reset developer options to defaults")
                    )
                }
                .accessibilityIdentifier("developer.reset")
            }
        }
        .voxtGroupedSurface()
        .navigationTitle(L("Developer options"))
    }
}

private struct DeveloperPromptOverrideView: View {
    @ObservedObject var model: AppModel
    let title: String
    let isTranslate: Bool
    @Binding var overrideText: String

    @State private var builtIn = ComposePromptsResult()
    @State private var previewChinese = true
    @State private var copiedBuiltIn = false
    @Environment(\.voxtTheme) private var theme

    private var activeBuiltInPrompt: String {
        if isTranslate {
            return previewChinese ? builtIn.translateZH : builtIn.translateEN
        }
        return previewChinese ? builtIn.transcribeZH : builtIn.transcribeEN
    }

    private var hasOverride: Bool {
        !overrideText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $overrideText)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(minHeight: 170)

                if !hasOverride {
                    Button {
                        overrideText = activeBuiltInPrompt
                        VoxtHaptics.lightImpact()
                    } label: {
                        VoxtSettingRow(title: L("Copy built-in template into editor"))
                    }
                    .disabled(activeBuiltInPrompt.isEmpty)
                } else {
                    Button(role: .destructive) {
                        overrideText = ""
                        VoxtHaptics.lightImpact()
                    } label: {
                        Text(L("Restore built-in template"))
                    }
                }
            } header: {
                VoxtSectionHeader(L("Custom system prompt override"))
                    .textCase(nil)
            } footer: {
                Text(L("When non-empty, this replaces the entire built-in system prompt for both the app and keyboard."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }

            Section {
                Picker(L("Template language"), selection: $previewChinese) {
                    Text(L("Simplified Chinese")).tag(true)
                    Text(L("English")).tag(false)
                }
                .pickerStyle(.segmented)

                if activeBuiltInPrompt.isEmpty {
                    ProgressView()
                } else {
                    Text(activeBuiltInPrompt)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .textSelection(.enabled)
                        .padding(.vertical, 4)

                    Button {
                        Clipboard.copy(activeBuiltInPrompt)
                        VoxtHaptics.lightImpact()
                        copiedBuiltIn = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedBuiltIn = false
                        }
                    } label: {
                        VoxtSettingRow(title: copiedBuiltIn ? L("Copied") : L("Copy built-in template"))
                    }
                }
            } header: {
                VoxtSectionHeader(L("Active built-in template"))
                    .textCase(nil)
            }
        }
        .voxtGroupedSurface()
        .navigationTitle(title)
        .task {
            previewChinese = AppLocalization.isChinese(model.settings.general.language) || model.settings.mainLanguage().hasPrefix("zh")
            builtIn = await model.loadDefaultComposePrompts()
        }
    }
}

struct DiagnosticsSettings: View {
    @ObservedObject var model: AppModel
    @State private var copied = false
    @State private var pendingOptIn: OptInKind?
    @State private var eventCount = DiagnosticsLog.shared.count
    @State private var timeRange: DiagnosticsTimeRange = .last30Minutes
    @AppStorage("voxt.diagnostics.anonymizeBeforeShare") private var anonymizeBeforeShare = false
    @State private var exportingBundle = false
    @State private var shareItem: ShareBundleItem?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.voxtTheme) private var theme

    private struct ShareBundleItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    private enum OptInKind: Identifiable {
        case text
        case prompts
        case audio

        var id: Self { self }
    }

    var body: some View {
        Form {
            Section {
                Toggle(L("Enable debug logging"), isOn: $model.settings.diagnostics.enabled)
                    .accessibilityIdentifier("diagnostics.enabled")
            } footer: {
                Text(L("Default debug logging records only timings, character counts, and error codes—never your text, prompts, or audio."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }

            if model.settings.diagnostics.enabled {
                Section {
                    Toggle(
                        L("Include text content"),
                        isOn: Binding(
                            get: { model.settings.diagnostics.includeTextContent },
                            set: { next in
                                if next { pendingOptIn = .text } else { model.settings.diagnostics.includeTextContent = false }
                            }
                        )
                    )
                    Toggle(
                        L("Include prompt rules"),
                        isOn: Binding(
                            get: { model.settings.diagnostics.includePrompts },
                            set: { next in
                                if next { pendingOptIn = .prompts } else { model.settings.diagnostics.includePrompts = false }
                            }
                        )
                    )
                    Toggle(
                        L("Include audio diagnostics"),
                        isOn: Binding(
                            get: { model.settings.diagnostics.includeAudioDiagnostics },
                            set: { next in
                                if next { pendingOptIn = .audio } else { model.settings.diagnostics.includeAudioDiagnostics = false }
                            }
                        )
                    )
                } header: {
                    VoxtSectionHeader(L("Sensitive capture (opt-in)"))
                        .textCase(nil)
                } footer: {
                    Text(L("API keys and auth tokens are always stripped even when sensitive capture is enabled."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                }

                Section {
                    VoxtSettingRow(title: L("Recorded events"), value: "\(eventCount)")

                    Picker(L("Time range"), selection: $timeRange) {
                        Text(L("Last 5 min")).tag(DiagnosticsTimeRange.last5Minutes)
                        Text(L("Last 30 min")).tag(DiagnosticsTimeRange.last30Minutes)
                        Text(L("Last 2 hours")).tag(DiagnosticsTimeRange.last2Hours)
                        Text(L("Today")).tag(DiagnosticsTimeRange.today)
                        Text(L("All")).tag(DiagnosticsTimeRange.all)
                    }

                    Toggle(L("Anonymize personal info"), isOn: $anonymizeBeforeShare)
                        .accessibilityIdentifier("diagnostics.anonymize")

                    Button {
                        guard !exportingBundle else { return }
                        exportingBundle = true
                        Task {
                            defer { exportingBundle = false }
                            if let url = await model.exportDiagnosticBundle(
                                timeRange: timeRange,
                                anonymize: anonymizeBeforeShare
                            ) {
                                eventCount = model.totalDiagnosticEventCount
                                VoxtHaptics.selection()
                                shareItem = ShareBundleItem(url: url)
                            }
                        }
                    } label: {
                        HStack(spacing: VoxtSpacing.sp2) {
                            if exportingBundle {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            Text(L("Share debug bundle (.zip)"))
                        }
                    }
                    .buttonStyle(.voxt(.primary, size: .regular, fullWidth: true))
                    .disabled(exportingBundle)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("diagnostics.exportBundle")

                    Button {
                        Task {
                            model.ingestPendingKeyboardHistory()
                            let prompts = model.settings.diagnostics.includePrompts ? await model.loadDefaultComposePrompts() : nil
                            Clipboard.copy(model.diagnosticReport(
                                timeRange: timeRange,
                                prompts: prompts,
                                anonymize: anonymizeBeforeShare,
                                compactPrompts: true
                            ))
                            eventCount = model.totalDiagnosticEventCount
                            VoxtHaptics.success()
                            copied = true
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        VoxtSettingRow(title: copied ? L("Copied") : L("Copy compact log"))
                    }
                    .accessibilityIdentifier("diagnostics.copy")

                    Button(role: .destructive) {
                        model.clearDiagnostics()
                        eventCount = 0
                        shareItem = nil
                    } label: {
                        Text(L("Clear logs"))
                    }
                    .accessibilityIdentifier("diagnostics.clear")
                } footer: {
                    Text(L("One tap shares a single .zip with logs, settings, structured eval data, and recent audio (if opted in)—no manual copy or file picking needed."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                }
            }
        }
        .voxtGroupedSurface()
        .navigationTitle(L("Debug diagnostics"))
        .onAppear {
            model.ingestPendingKeyboardHistory()
            eventCount = model.totalDiagnosticEventCount
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.ingestPendingKeyboardHistory()
                eventCount = model.totalDiagnosticEventCount
            }
        }
        .onChange(of: model.settings.diagnostics.enabled) { _, _ in
            eventCount = model.totalDiagnosticEventCount
        }
        #if os(iOS)
        .sheet(item: $shareItem) { item in
            LibraryShareSheet(url: item.url) {
                shareItem = nil
            }
            .ignoresSafeArea()
        }
        #endif
        .alert(item: $pendingOptIn) { kind in
            Alert(
                title: Text(alertTitle(for: kind)),
                message: Text(alertMessage(for: kind)),
                primaryButton: .default(Text(L("Enable"))) {
                    switch kind {
                    case .text: model.settings.diagnostics.includeTextContent = true
                    case .prompts: model.settings.diagnostics.includePrompts = true
                    case .audio: model.settings.diagnostics.includeAudioDiagnostics = true
                    }
                },
                secondaryButton: .cancel(Text(L("Cancel")))
            )
        }
    }

    private func alertTitle(for kind: OptInKind) -> String {
        switch kind {
        case .text: return L("Include text content in logs?")
        case .prompts: return L("Include prompt rules in logs?")
        case .audio: return L("Include audio diagnostics?")
        }
    }

    private func alertMessage(for kind: OptInKind) -> String {
        switch kind {
        case .text:
            return L("Copied diagnostic logs will contain your recognized and cleaned text. Only turn this on when sharing a reproduction you are comfortable disclosing.")
        case .prompts:
            return L("Copied diagnostic logs will contain your custom prompt rules. Only turn this on when debugging formatting behavior.")
        case .audio:
            return L("Allows attaching recent recordings when troubleshooting speech recognition issues. Turn off when finished.")
        }
    }
}

struct LanguageModelSettings: View {
    @ObservedObject var model: AppModel
    @State private var testing = false
    @State private var testResult: String?
    @State private var testSucceeded = false
    @State private var testTask: Task<Void, Never>?
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        let lm = $model.settings.languageModel
        let preset = model.preset
        Form {
            Section {
                Picker(L("Service"), selection: lm.preset) {
                    ForEach(model.presets) { Text($0.name).tag($0.id) }
                }
                .accessibilityIdentifier("lm.service")

                VoxtLabeledField(
                    label: L("API address"),
                    placeholder: preset?.baseURL ?? L("API address, https://…/v1"),
                    text: lm.baseURL,
                    identifier: "lm.baseURL"
                )

                VoxtLabeledField(
                    label: L("Model"),
                    placeholder: preset?.defaultModel ?? L("Model"),
                    text: lm.model,
                    identifier: "lm.model"
                )

                if let models = preset?.models, !models.isEmpty {
                    Picker(L("Suggested models"), selection: lm.model) {
                        Text(L("Default")).tag("")
                        ForEach(models, id: \.self) { Text($0).tag($0) }
                    }
                }
            } footer: {
                Text(L("Leave the address and the model empty to use the service's defaults."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }

            Section {
                KeyField(
                    model: model,
                    title: preset?.keyOptional == true ? L("API key (optional)") : L("API key"),
                    account: KeyAccount.languageModel(model.settings.languageModel.preset),
                    identifier: "lm.key"
                )
                if let url = preset?.keyURL.flatMap(URL.init(string:)) {
                    Link(destination: url) {
                        HStack {
                            Text(L("Get an API key"))
                                .voxtText(.callout)
                                .foregroundStyle(theme.colors.textPrimary.color)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.colors.textSecondary.color)
                        }
                    }
                }
            }

            Section {
                VStack(alignment: .leading, spacing: VoxtSpacing.sp3) {
                    Button {
                        testTask?.cancel()
                        testTask = Task { await test() }
                    } label: {
                        HStack(spacing: VoxtSpacing.sp2) {
                            if testing {
                                ProgressView().controlSize(.small)
                            }
                            Text(testing ? L("Testing…") : L("Test connection"))
                        }
                    }
                    .buttonStyle(.voxt(.secondary, size: .regular, fullWidth: true))
                    .disabled(testing)
                    .accessibilityIdentifier("lm.test")

                    if let testResult {
                        VoxtNotice(
                            tone: testSucceeded ? .neutral : .error,
                            message: testResult,
                            messageIdentifier: "lm.result"
                        )
                    }
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 2, bottom: 10, trailing: 2))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        }
        .voxtGroupedSurface()
        .navigationTitle(L("Language models"))
        .onChange(of: model.settings.languageModel.preset) { _, _ in
            testTask?.cancel()
            testTask = nil
            testing = false
            model.settings.languageModel.baseURL = ""
            model.settings.languageModel.model = ""
            testResult = nil
            testSucceeded = false
        }
        .onDisappear {
            testTask?.cancel()
            testTask = nil
            testing = false
        }
    }

    private func test() async {
        testing = true
        defer {
            if !Task.isCancelled {
                testing = false
            }
        }
        do {
            let result = try await model.core.testProvider(model.settings.languageModel.provider(keys: model.keys))
            guard !Task.isCancelled else { return }
            testSucceeded = true
            testResult = L("Connected in %d ms.", result.latencyMillis)
        } catch {
            guard !Task.isCancelled else { return }
            testSucceeded = false
            testResult = L("Not connected: %@", error.localizedDescription)
        }
    }
}

/// An API key field backed by Keychain with monochrome saved indicator and reveal toggle.
struct KeyField: View {
    var model: AppModel
    var title: String
    var account: String
    var identifier: String
    @State private var key = ""
    @State private var saved = ""
    @State private var loadedAccount = ""
    @State private var refused: OSStatus?

    var body: some View {
        VoxtSecretField(
            label: title,
            placeholder: title,
            text: $key,
            savedLabel: L("Saved"),
            isSaved: !saved.isEmpty && refused == nil,
            identifier: identifier
        )
        .task(id: account) {
            loadedAccount = account
            key = model.keys.key(account) ?? ""
            saved = key
            refused = nil
        }
        .onChange(of: key) { _, value in
            guard loadedAccount == account else { return }
            guard value != saved else {
                refused = nil
                return
            }
            refused = model.saveKey(value, for: account)
            if refused == nil {
                saved = value
            }
        }
        if let refused {
            VoxtNotice(
                tone: .warning,
                message: L("The key could not be saved in this iPhone's Keychain (error %d).", Int(refused))
            )
        }
    }
}

struct SpeechSettings: View {
    @ObservedObject var model: AppModel
    @State private var testing = false
    @State private var testResult: String?
    @State private var testSucceeded = false
    @State private var testTask: Task<Void, Never>?
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        let speech = $model.settings.speech
        let preset = model.speechPreset
        Form {
            Section {
                Picker(L("Speech model"), selection: speech.engine) {
                    Text(L("On this iPhone")).tag(SpeechEngineKind.onDevice)
                        .accessibilityIdentifier("speech.onDevice")
                    Text(L("Remote speech service")).tag(SpeechEngineKind.remote)
                        .accessibilityIdentifier("speech.remote")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section {
                LanguagePicker(
                    model: model,
                    title: L("Main language"),
                    code: $model.settings.general.mainLanguage,
                    automatic: true
                )
            }
            switch model.settings.speech.engine {
            case .onDevice:
                Section {
                    Toggle(L("Only on this iPhone"), isOn: speech.requireOffline)
                } footer: {
                    Text(L("Uses Apple's speech recognition. With \"Only on this iPhone\" the audio never leaves the device; a language the iPhone cannot recognise offline then fails instead. Voxt's own speech models on the iPhone come in a later version."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                }
            case .remote:
                Section {
                    if !model.speechPresets.isEmpty {
                        Picker(L("Service"), selection: speech.preset) {
                            ForEach(model.speechPresets) { Text($0.name).tag($0.id) }
                        }
                        .accessibilityIdentifier("speech.service")
                    }

                    VoxtLabeledField(
                        label: L("API address"),
                        placeholder: preset?.endpoint ?? L("Address, default https://api.openai.com/v1"),
                        text: speech.endpoint,
                        identifier: "speech.endpoint"
                    )

                    VoxtLabeledField(
                        label: L("Model"),
                        placeholder: preset?.defaultModel ?? L("Model, default gpt-4o-mini-transcribe"),
                        text: speech.model,
                        identifier: "speech.model"
                    )

                    if let models = preset?.models, !models.isEmpty {
                        Picker(L("Suggested models"), selection: speech.model) {
                            Text(L("Default")).tag("")
                            ForEach(models, id: \.self) { Text($0).tag($0) }
                        }
                    }

                    if preset?.appID == true {
                        VoxtLabeledField(
                            label: L("App ID (optional)"),
                            placeholder: L("App ID (optional)"),
                            text: speech.appID
                        )
                    }
                } footer: {
                    Text(L("Leave the address and the model empty to use the service's defaults."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                }

                Section {
                    KeyField(
                        model: model,
                        title: L("API key"),
                        account: KeyAccount.speech(model.settings.speech.preset),
                        identifier: "speech.key"
                    )
                    if let url = preset?.keyURL.flatMap(URL.init(string:)) {
                        Link(destination: url) {
                            HStack {
                                Text(L("Get an API key"))
                                    .voxtText(.callout)
                                    .foregroundStyle(theme.colors.textPrimary.color)
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(theme.colors.textSecondary.color)
                            }
                        }
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: VoxtSpacing.sp3) {
                        Button {
                            testTask?.cancel()
                            testTask = Task { await test() }
                        } label: {
                            HStack(spacing: VoxtSpacing.sp2) {
                                if testing {
                                    ProgressView().controlSize(.small)
                                }
                                Text(testing ? L("Testing…") : L("Test connection"))
                            }
                        }
                        .buttonStyle(.voxt(.secondary, size: .regular, fullWidth: true))
                        .disabled(testing)
                        .accessibilityIdentifier("speech.test")

                        if let testResult {
                            VoxtNotice(
                                tone: testSucceeded ? .neutral : .error,
                                message: testResult,
                                messageIdentifier: "speech.result"
                            )
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 2, bottom: 10, trailing: 2))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        }
        .voxtGroupedSurface()
        .navigationTitle(L("Speech models"))
        .onChange(of: model.settings.speech.preset) { _, _ in
            resetTest()
            model.settings.speech.endpoint = ""
            model.settings.speech.model = ""
            model.settings.speech.appID = ""
        }
        .onChange(of: model.settings.speech.engine) { _, _ in
            resetTest()
        }
        .onDisappear {
            resetTest(clearResult: false)
        }
    }

    private func resetTest(clearResult: Bool = true) {
        testTask?.cancel()
        testTask = nil
        testing = false
        if clearResult {
            testResult = nil
            testSucceeded = false
        }
    }

    private func test() async {
        testing = true
        defer {
            if !Task.isCancelled {
                testing = false
            }
        }
        do {
            let result = try await model.core.testSpeech(model.settings.speech.provider(keys: model.keys))
            guard !Task.isCancelled else { return }
            testSucceeded = true
            testResult = L("Connected in %d ms.", result.latencyMillis)
        } catch {
            guard !Task.isCancelled else { return }
            testSucceeded = false
            testResult = L("Not connected: %@", error.localizedDescription)
        }
    }
}

struct FeatureSettingsView: View {
    var title: String
    @Binding var feature: AppSettings.FeatureSettings
    var structure: Bool
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Form {
            Section {
                Toggle(L("Clean up speech"), isOn: $feature.cleanup)
                if structure {
                    Toggle(L("Lists and paragraphs"), isOn: $feature.structure)
                        .disabled(!feature.cleanup)
                }
            } footer: {
                Text(L("The language model removes fillers and false starts and fixes punctuation, without changing what you said."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }
            PromptSection(prompt: $feature.prompt)
        }
        .voxtGroupedSurface()
        .navigationTitle(title)
    }
}

struct TranslateSettings: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                LanguagePicker(model: model, title: L("Translate into"), code: $model.settings.translate.targetLanguage, automatic: false)
                Toggle(L("Clean up speech"), isOn: $model.settings.translate.cleanup)
            }
            PromptSection(prompt: $model.settings.translate.prompt)
        }
        .voxtGroupedSurface()
        .navigationTitle(L("Translate"))
    }
}

struct PromptSection: View {
    @Binding var prompt: String
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Section {
            VoxtTextArea(
                text: $prompt,
                placeholder: L("Added to Voxt's rules for this feature, for example \"Write numbers as digits\"."),
                minHeight: 112
            )
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
        } header: {
            VoxtSectionHeader(L("Your rules"))
                .textCase(nil)
        }
    }
}

/// Reads and formats the app's semantic version and build number (e.g. `"2.0.0 (35)"`).
public enum AppBuildInfo {
    public static func format(shortVersion: String?, build: String?) -> String {
        let short = shortVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let num = build?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (short.isEmpty, num.isEmpty) {
        case (false, false): return "\(short) (\(num))"
        case (false, true): return short
        case (true, false): return "Build \(num)"
        case (true, true): return "—"
        }
    }

    public static func currentDisplay(in bundle: Bundle = .main) -> String {
        format(
            shortVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }

    public static var currentDisplay: String {
        currentDisplay(in: .main)
    }
}

/// Multilingual search matcher for the ~100 supported languages (English, Chinese, native, ISO code).
public enum LanguageSearch {
    public static func matches(_ language: Language, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return language.name.localizedCaseInsensitiveContains(q)
            || language.chinese.localizedCaseInsensitiveContains(q)
            || (language.native?.localizedCaseInsensitiveContains(q) ?? false)
            || language.code.localizedCaseInsensitiveContains(q)
    }
}

struct LanguagePicker: View {
    @ObservedObject var model: AppModel
    var title: String
    @Binding var code: String
    var automatic: Bool

    var body: some View {
        NavigationLink {
            LanguagePickerList(model: model, title: title, code: $code, automatic: automatic)
        } label: {
            VoxtSettingRow(title: title, value: selectedLabel)
        }
    }

    private var selectedLabel: String {
        if code.isEmpty && automatic {
            return L("Same as this iPhone")
        }
        return model.languageName(code)
    }
}

struct LanguagePickerList: View {
    @ObservedObject var model: AppModel
    var title: String
    @Binding var code: String
    var automatic: Bool
    var showDoneButton: Bool = false
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.voxtTheme) private var theme

    private var filtered: [Language] {
        model.languages.filter { LanguageSearch.matches($0, query: search) }
    }

    var body: some View {
        List {
            if automatic && (search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             || L("Same as this iPhone").localizedCaseInsensitiveContains(search)) {
                Button {
                    code = ""
                    VoxtHaptics.selection()
                    dismiss()
                } label: {
                    HStack {
                        Text(L("Same as this iPhone"))
                            .voxtText(.body)
                            .foregroundStyle(theme.colors.textPrimary.color)
                        Spacer()
                        if code.isEmpty {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(theme.colors.ink.color)
                        }
                    }
                }
            }
            ForEach(filtered) { language in
                Button {
                    code = language.code
                    VoxtHaptics.selection()
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(language.displayName(chinese: showsChinese))
                                .voxtText(.body)
                                .foregroundStyle(theme.colors.textPrimary.color)
                            if let native = language.native, !native.isEmpty,
                               native != language.displayName(chinese: showsChinese) {
                                Text(native)
                                    .voxtText(.caption)
                                    .foregroundStyle(theme.colors.textSecondary.color)
                            }
                        }
                        Spacer()
                        if code == language.code {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(theme.colors.ink.color)
                        }
                    }
                }
            }
        }
        .voxtGroupedSurface()
        #if os(iOS)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: L("Search languages"))
        #else
        .searchable(text: $search, prompt: L("Search languages"))
        #endif
        .navigationTitle(title)
        .toolbar {
            if showDoneButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

struct OtherLanguages: View {
    @ObservedObject var model: AppModel
    @State private var search = ""
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        let chosen = Set(model.settings.general.otherLanguages)
        List(model.languages.filter { LanguageSearch.matches($0, query: search) }) { language in
            Button {
                if chosen.contains(language.code) {
                    model.settings.general.otherLanguages.removeAll { $0 == language.code }
                } else {
                    model.settings.general.otherLanguages.append(language.code)
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(language.displayName(chinese: showsChinese))
                            .voxtText(.body)
                            .foregroundStyle(theme.colors.textPrimary.color)
                        if let native = language.native, !native.isEmpty,
                           native != language.displayName(chinese: showsChinese) {
                            Text(native)
                                .voxtText(.caption)
                                .foregroundStyle(theme.colors.textSecondary.color)
                        }
                    }
                    Spacer()
                    if chosen.contains(language.code) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.colors.ink.color)
                    }
                }
            }
        }
        .voxtGroupedSurface()
        #if os(iOS)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: L("Search languages"))
        #else
        .searchable(text: $search, prompt: L("Search languages"))
        #endif
        .navigationTitle(L("Other languages I speak"))
    }
}
