import Foundation
import Security
import UIKit
import VoxtBridge
import VoxtKeyboard

/// Isolated experimental in-keyboard voice backend combining `WebKitAudioCapture`
/// with a lightweight pure-Swift `URLSession` client for OpenAI-compatible remote
/// ASR and optional LLM cleanup/translation.
///
/// Zero Go runtime in the keyboard extension (< 3 MB RAM overhead).
/// Automatically reports `isAvailable == false` whenever the developer toggle is OFF
/// or the active speech engine is unsupported (e.g. Apple On-Device Speech, Doubao,
/// Aliyun, or missing API key), causing `KeyboardModel` to fall back seamlessly
/// to Route A (the container app).
@MainActor
final class KeyboardDirectPipeline: InKeyboardVoiceBackend {
    private let channel: DictationChannel?
    private let capture: WebKitAudioCapture
    private var inFlight: Task<Void, Never>?

    init(channel: DictationChannel?, hostView: UIView?) {
        self.channel = channel
        self.capture = WebKitAudioCapture(hostView: hostView)
    }

    var isAvailable: Bool {
        guard let config = channel?.experimentalMicConfig(), config.supportsStandaloneCapture else {
            return false
        }
        if config.speechKeyOptional {
            return true
        }
        let key = Self.readKeychainKey(account: config.speechKeyAccount)
        return !(key?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard isAvailable else { return false }
        inFlight?.cancel()
        inFlight = nil
        return capture.start(onLevel: onLevel, onFailure: onFailure)
    }

    func finish(
        feature: DictationFeature,
        onComplete: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        guard let config = channel?.experimentalMicConfig(), config.supportsStandaloneCapture else {
            capture.cancel()
            onComplete(.failure(PipelineError.unavailable))
            return
        }
        let speechKey = Self.readKeychainKey(account: config.speechKeyAccount) ?? ""
        let llmKey = Self.readKeychainKey(account: config.llmKeyAccount) ?? ""
        capture.stop { [weak self] audioResult in
            guard let self else { return }
            switch audioResult {
            case .failure(let error):
                onComplete(.failure(error))
            case .success(let pcm16):
                self.inFlight?.cancel()
                self.inFlight = Task {
                    do {
                        let wav = Self.wrapWAV(pcm16: pcm16, sampleRate: 16_000)
                        let transcript = try await Self.transcribe(wav: wav, config: config, apiKey: speechKey)
                        try Task.checkCancellation()
                        let cleaned = await Self.maybeProcessLLM(
                            speech: transcript,
                            feature: feature,
                            config: config,
                            apiKey: llmKey
                        )
                        try Task.checkCancellation()
                        await MainActor.run { onComplete(.success(cleaned)) }
                    } catch is CancellationError {
                        return
                    } catch {
                        await MainActor.run { onComplete(.failure(error)) }
                    }
                }
            }
        }
    }

    func cancel() {
        inFlight?.cancel()
        inFlight = nil
        capture.cancel()
    }

    func teardown() {
        inFlight?.cancel()
        inFlight = nil
        capture.teardown()
    }

    // MARK: - Lightweight Shared Keychain Reader (zero VoxtKit dependency)

    private static func readKeychainKey(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Voxt",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Lightweight WAV + OpenAI-Compatible ASR / LLM Client

    private enum PipelineError: LocalizedError {
        case unavailable
        case badEndpoint
        case httpStatus(Int, String)
        case emptyTranscript

        var errorDescription: String? {
            switch self {
            case .unavailable: return "In-keyboard capture is not configured."
            case .badEndpoint: return "Invalid speech service endpoint."
            case .httpStatus(let code, let detail): return "Speech service error (\(code)): \(detail)"
            case .emptyTranscript: return "No speech was heard."
            }
        }
    }

    private static func wrapWAV(pcm16: Data, sampleRate: UInt32) -> Data {
        let dataSize = UInt32(pcm16.count)
        var out = Data(capacity: 44 + pcm16.count)
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        out.append(contentsOf: "RIFF".utf8)
        le32(36 + dataSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        le32(16)
        le16(1)
        le16(1)
        le32(sampleRate)
        le32(sampleRate * 2)
        le16(2)
        le16(16)
        out.append(contentsOf: "data".utf8)
        le32(dataSize)
        out.append(pcm16)
        return out
    }

    private static func transcribe(wav: Data, config: ExperimentalKeyboardMicConfig, apiKey: String) async throws -> String {
        guard let url = URL(string: config.speechEndpoint) else { throw PipelineError.badEndpoint }
        let boundary = "VoxtBoundary-\(UUID().uuidString)"
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\r\n".utf8)
            body.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8)
            body.append(contentsOf: "\(value)\r\n".utf8)
        }
        let model = config.speechModel.isEmpty ? "whisper-1" : config.speechModel
        addField("model", model)
        addField("response_format", "json")
        if let lang = config.speechLanguage, !lang.isEmpty {
            addField("language", lang)
        }
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(wav)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data.prefix(160), encoding: .utf8) ?? ""
            throw PipelineError.httpStatus(status, msg)
        }
        struct ASRReply: Decodable { var text: String? }
        let decoded = try JSONDecoder().decode(ASRReply.self, from: data)
        let text = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { throw PipelineError.emptyTranscript }
        return text
    }

    private static func maybeProcessLLM(
        speech: String,
        feature: DictationFeature,
        config: ExperimentalKeyboardMicConfig,
        apiKey: String
    ) async -> String {
        let shouldRun = (feature == .translate) || config.transcribeCleanup
        guard shouldRun else { return speech }
        guard config.llmKeyOptional || !apiKey.isEmpty else { return speech }
        let base = config.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = config.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !model.isEmpty else { return speech }

        let systemPrompt = buildSystemPrompt(feature: feature, config: config)
        do {
            if config.llmPreset.lowercased() == "anthropic" || base.lowercased().contains("anthropic.com") {
                return try await callAnthropic(baseURL: base, model: model, apiKey: apiKey, system: systemPrompt, user: speech)
            }
            return try await callOpenAICompatible(baseURL: base, model: model, apiKey: apiKey, system: systemPrompt, user: speech)
        } catch {
            // Never lose dictated speech if the optional cleanup step fails.
            return speech
        }
    }

    private static func buildSystemPrompt(feature: DictationFeature, config: ExperimentalKeyboardMicConfig) -> String {
        if feature == .translate {
            if !config.translatePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return config.translatePrompt
            }
            return "Translate the user's dictated speech naturally into \(config.translateTargetLanguage). Output only the translated text with clean punctuation."
        }
        if !config.transcribePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return config.transcribePrompt
        }
        if config.transcribeStructure {
            return "Clean up the dictated speech by removing filler words, fixing punctuation, and organizing longer thoughts into natural paragraphs while preserving the speaker's exact tone and meaning. Keep short single thoughts as one paragraph. Output only the cleaned text."
        }
        return "Clean up the dictated speech by removing filler words and fixing punctuation while preserving the speaker's exact tone and meaning. Output only the cleaned text."
    }

    private static func callOpenAICompatible(baseURL: String, model: String, apiKey: String, system: String, user: String) async throws -> String {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let endpoint = trimmed.hasSuffix("/chat/completions") ? trimmed : "\(trimmed)/chat/completions"
        guard let url = URL(string: endpoint) else { throw PipelineError.badEndpoint }
        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw PipelineError.unavailable
        }
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { var content: String? }
                var message: Message?
            }
            var choices: [Choice]?
        }
        let decoded = try JSONDecoder().decode(Reply.self, from: data)
        let out = decoded.choices?.first?.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return out.isEmpty ? user : out
    }

    private static func callAnthropic(baseURL: String, model: String, apiKey: String, system: String, user: String) async throws -> String {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let endpoint = trimmed.hasSuffix("/messages") ? trimmed : "\(trimmed)/messages"
        guard let url = URL(string: endpoint) else { throw PipelineError.badEndpoint }
        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "system": system,
            "messages": [["role": "user", "content": user]],
        ]
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw PipelineError.unavailable
        }
        struct Reply: Decodable {
            struct Block: Decodable { var text: String? }
            var content: [Block]?
        }
        let decoded = try JSONDecoder().decode(Reply.self, from: data)
        let out = decoded.content?.compactMap(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return out.isEmpty ? user : out
    }
}
