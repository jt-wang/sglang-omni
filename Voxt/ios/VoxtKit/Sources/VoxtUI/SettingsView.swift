import SwiftUI
import VoxtBridge
import VoxtDesign
import VoxtKit

/// Settings: compact live readiness overview, then icon-badged rows with live
/// current-value previews so the user never has to drill blindly into subpages.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Form {
            Section {
                HStack(spacing: VoxtSpacing.sp2) {
                    VoxtSummaryTile(
                        label: L("Models"),
                        value: model.llmDisplayName,
                        active: model.llmReady
                    )
                    VoxtSummaryTile(
                        label: L("Speech model"),
                        value: model.speechDisplayName,
                        active: true
                    )
                    VoxtSummaryTile(
                        label: L("Keyboard"),
                        value: model.keyboardActive ? L("Ready") : L("Off"),
                        active: model.keyboardActive
                    )
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section {
                NavigationLink {
                    LanguageModelSettings(model: model)
                } label: {
                    VoxtSettingRow(
                        symbol: "sparkles",
                        title: L("Language models"),
                        value: llmRowValue,
                        statusActive: model.llmReady
                    )
                }
                .accessibilityIdentifier("settings.languageModels")

                NavigationLink {
                    SpeechSettings(model: model)
                } label: {
                    VoxtSettingRow(
                        symbol: "waveform",
                        title: L("Speech models"),
                        value: model.speechDisplayName,
                        statusActive: true
                    )
                }
                .accessibilityIdentifier("settings.speechModels")
            } header: {
                VoxtSectionHeader(L("Models"))
                    .textCase(nil)
            }

            Section {
                NavigationLink {
                    FeatureSettingsView(title: L("Transcribe"), feature: $model.settings.transcribe, structure: true)
                } label: {
                    VoxtSettingRow(
                        symbol: "text.bubble",
                        title: L("Transcribe"),
                        value: transcribeSummary
                    )
                }

                NavigationLink {
                    TranslateSettings(model: model)
                } label: {
                    VoxtSettingRow(
                        symbol: "globe",
                        title: L("Translate"),
                        value: model.languageName(model.settings.translate.targetLanguage)
                    )
                }

                NavigationLink {
                    FeatureSettingsView(title: L("Rewrite"), feature: $model.settings.rewrite, structure: false)
                } label: {
                    VoxtSettingRow(
                        symbol: "wand.and.stars",
                        title: L("Rewrite"),
                        value: model.settings.rewrite.cleanup ? L("Clean up speech") : L("Raw")
                    )
                }
            } header: {
                VoxtSectionHeader(L("Features"))
                    .textCase(nil)
            }

            Section {
                Picker(selection: $model.settings.general.language) {
                    Text(L("Same as this iPhone")).tag("")
                    ForEach(AppLocalization.supported, id: \.self) { tag in
                        Text(AppLocalization.displayName(tag)).tag(tag)
                    }
                } label: {
                    HStack(spacing: VoxtSpacing.sp3) {
                        VoxtIconBadge("character.book.closed")
                        Text(L("App language"))
                            .voxtText(.body)
                            .foregroundStyle(theme.colors.textPrimary.color)
                    }
                }
                .accessibilityIdentifier("settings.appLanguage")

                LanguagePicker(
                    model: model,
                    symbol: "globe.asia.australia",
                    title: L("Main language"),
                    code: $model.settings.general.mainLanguage,
                    automatic: true
                )

                NavigationLink {
                    OtherLanguages(model: model)
                } label: {
                    VoxtSettingRow(
                        symbol: "textformat.abc",
                        title: L("Other languages I speak"),
                        value: model.settings.general.otherLanguages.isEmpty
                            ? nil
                            : "\(model.settings.general.otherLanguages.count)"
                    )
                }
            } header: {
                VoxtSectionHeader(L("Languages"))
                    .textCase(nil)
            }

            Section {
                NavigationLink {
                    DictionarySettings(model: model)
                } label: {
                    VoxtSettingRow(
                        symbol: "book.closed",
                        title: L("Dictionary"),
                        value: dictionarySummary
                    )
                }

                NavigationLink {
                    SnippetSettings(model: model)
                } label: {
                    VoxtSettingRow(
                        symbol: "text.quote",
                        title: L("Snippets"),
                        value: model.settings.snippets.isEmpty ? nil : "\(model.settings.snippets.count)"
                    )
                }
            } header: {
                VoxtSectionHeader(L("Dictionary"))
                    .textCase(nil)
            }

            Section {
                NavigationLink {
                    KeyboardSettings(model: model)
                } label: {
                    VoxtSettingRow(
                        symbol: "keyboard",
                        title: L("Voxt keyboard"),
                        value: model.keyboardActive ? L("Ready") : (model.settings.keyboard.ready ? L("Auto") : L("Off")),
                        statusActive: model.keyboardActive
                    )
                }
                .accessibilityIdentifier("settings.keyboard")
            } header: {
                VoxtSectionHeader(L("Keyboard"))
                    .textCase(nil)
            }

            Section {
                HStack(alignment: .top, spacing: VoxtSpacing.sp3) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .padding(.top, 2)
                        .accessibilityHidden(true)

                    Text(L("With \"Only on this iPhone\" on, your speech stays on this device; turning it off lets Apple's servers help recognise it, and a remote speech model sends audio to that service. Text goes only to the language model you set up; API keys stay in this iPhone's Keychain."))
                        .voxtText(.footnote)
                        .foregroundStyle(theme.colors.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }

            #if DEBUG
            Section {
                NavigationLink {
                    VoxtDesignCatalogView()
                } label: {
                    VoxtSettingRow(
                        symbol: "square.grid.2x2",
                        title: "VoxtDesign",
                        value: "Catalog"
                    )
                }
            }
            #endif
        }
        .voxtGroupedSurface()
        .navigationTitle(L("Settings"))
    }

    private var llmRowValue: String {
        let modelID = model.settings.languageModel.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !modelID.isEmpty {
            return "\(model.llmDisplayName) · \(modelID)"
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
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)

                if let testResult {
                    VoxtNotice(
                        tone: testSucceeded ? .neutral : .error,
                        message: testResult,
                        messageIdentifier: "lm.result"
                    )
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                }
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
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)

                    if let testResult {
                        VoxtNotice(
                            tone: testSucceeded ? .neutral : .error,
                            message: testResult,
                            messageIdentifier: "speech.result"
                        )
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                    }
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
                LanguagePicker(model: model, symbol: nil, title: L("Translate into"), code: $model.settings.translate.targetLanguage, automatic: false)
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

struct LanguagePicker: View {
    @ObservedObject var model: AppModel
    var symbol: String?
    var title: String
    @Binding var code: String
    var automatic: Bool
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Picker(selection: $code) {
            if automatic {
                Text(L("Same as this iPhone")).tag("")
            }
            ForEach(model.languages) { Text($0.displayName(chinese: showsChinese)).tag($0.code) }
        } label: {
            if let symbol {
                HStack(spacing: VoxtSpacing.sp3) {
                    VoxtIconBadge(symbol)
                    Text(title)
                        .voxtText(.body)
                        .foregroundStyle(theme.colors.textPrimary.color)
                }
            } else {
                Text(title)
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
        List(model.languages.filter { search.isEmpty || $0.displayName(chinese: showsChinese).localizedCaseInsensitiveContains(search) }) { language in
            Button {
                if chosen.contains(language.code) {
                    model.settings.general.otherLanguages.removeAll { $0 == language.code }
                } else {
                    model.settings.general.otherLanguages.append(language.code)
                }
            } label: {
                HStack {
                    Text(language.displayName(chinese: showsChinese))
                        .voxtText(.body)
                        .foregroundStyle(theme.colors.textPrimary.color)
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
        .searchable(text: $search)
        .navigationTitle(L("Other languages I speak"))
    }
}
