/*
 * MIT License
 *
 * Copyright (c) 2026 Ronan Le Meillat - SCTG Development
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

import Foundation

// MARK: - Multi-provider AI layer
//
// Why this file exists: the demo needs four AI capabilities — speech-to-text (STT), text-to-speech
// (TTS), chat with tool calling, and vision — and no single free tier covers them reliably
// (Mistral's free tier now answers HTTP 402 "You need a subscription to access this API" on every
// inference endpoint). This layer routes each capability to an ordered list of providers
// (Mistral, Cohere, Gemini, OpenRouter) and, inside each provider, to an ordered pool of API keys
// with failover. Callers only see `AIServices`.
//
// Key handling (never hardcode keys, never log them):
//   <PROVIDER>_API_KEYS  comma-separated list of keys. When it is non-empty it WINS and
//                        <PROVIDER>_API_KEY is ignored.
//   <PROVIDER>_API_KEY   single key, used only when the plural variable is empty or unset.
// At initialisation the keys are shuffled (spreads the load over free-tier quotas), then the first
// key is used; when a call fails the next key is tried, and so on. If no key works the call
// throws (`AIProviderError.allKeysFailed`). A key that worked stays first for later calls.
//
// Routing overrides (comma-separated provider names, in priority order):
//   E09_STT_PROVIDERS, E09_TTS_PROVIDERS, E09_CHAT_PROVIDERS, E09_VISION_PROVIDERS
// Model overrides: E09_MODEL_<PROVIDER>_<CAPABILITY>, e.g. E09_MODEL_COHERE_CHAT.
// Language: E09_LANGUAGE (falls back to MISTRAL_LANGUAGE for backward compatibility, then "fr").
// Failover bound: E09_AI_MAX_KEY_ATTEMPTS (default 5) — see `APIKeyPool.perform`.

// MARK: - Providers and capabilities

/// AI services this project can talk to. Raw values are the names accepted in the
/// `E09_*_PROVIDERS` routing variables.
public enum AIProvider: String, CaseIterable, Sendable {
    case mistral, cohere, gemini, openrouter

    /// Name of the environment variable holding a comma-separated key list.
    public var pluralKeyVariable: String { "\(rawValue.uppercased())_API_KEYS" }
    /// Name of the environment variable holding one key (ignored when the plural one is set).
    public var singularKeyVariable: String { "\(rawValue.uppercased())_API_KEY" }
}

/// The four things the demo asks AI providers to do.
public enum AICapability: String, CaseIterable, Sendable {
    case stt, tts, chat, vision

    /// Providers that implement this capability, in default priority order. Mistral is last
    /// because its free tier no longer serves inference; it is still used when it is the only
    /// provider with keys (e.g. a funded account).
    ///
    /// OpenRouter has no free STT (audio input requires a prepaid balance), so it is not listed
    /// for `.stt`. Its free chat/vision models are rate-limited, hence its later position there.
    var defaultProviders: [AIProvider] {
        switch self {
        case .stt:    return [.cohere, .gemini, .mistral]
        case .tts:    return [.openrouter, .gemini, .mistral]
        case .chat:   return [.cohere, .gemini, .openrouter, .mistral]
        case .vision: return [.cohere, .gemini, .openrouter, .mistral]
        }
    }
}

// MARK: - Errors

/// Errors raised by the multi-provider layer. Messages never contain API keys.
public enum AIProviderError: Error, LocalizedError {
    /// The provider answered with a non-2xx status (body truncated to keep logs readable).
    case httpError(provider: AIProvider, status: Int, message: String)
    /// A 2xx answer whose body did not have the expected shape.
    case malformedResponse(provider: AIProvider, detail: String)
    /// Every attempted key of one provider failed.
    case allKeysFailed(provider: AIProvider, attempts: Int, lastError: String)
    /// No provider with a configured key can serve the capability.
    case noProviderConfigured(capability: AICapability, candidates: [AIProvider])
    /// Every configured provider failed for the capability.
    case allProvidersFailed(capability: AICapability, failures: [String])
    /// The caller passed empty text/audio.
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .httpError(let provider, let status, let message):
            return "\(provider.rawValue) HTTP \(status): \(message)"
        case .malformedResponse(let provider, let detail):
            return "\(provider.rawValue) returned an unexpected response: \(detail)"
        case .allKeysFailed(let provider, let attempts, let lastError):
            return "all \(attempts) attempted \(provider.rawValue) key(s) failed; last error: \(lastError)"
        case .noProviderConfigured(let capability, let candidates):
            let names = candidates.map { "\($0.pluralKeyVariable)/\($0.singularKeyVariable)" }.joined(separator: ", ")
            return "no API key configured for \(capability.rawValue); set one of: \(names)"
        case .allProvidersFailed(let capability, let failures):
            return "every provider failed for \(capability.rawValue): " + failures.joined(separator: " | ")
        case .invalidInput(let message):
            return message
        }
    }
}

// MARK: - API key pool

/// Ordered list of API keys for ONE provider, with sticky failover.
///
/// Thread safety: the cursor is protected by a lock, so concurrent callers are safe; they may
/// briefly start from the same key, which is harmless.
public final class APIKeyPool: @unchecked Sendable {

    private let keys: [String]
    private var cursor = 0
    private let lock = NSLock()

    /// Splits a comma-separated list: trims whitespace/newlines, drops empty entries and exact
    /// duplicates (a duplicated key would just burn one more failed attempt), keeps the order.
    public static func parse(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for piece in raw.split(separator: ",") {
            let key = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty, seen.insert(key).inserted { result.append(key) }
        }
        return result
    }

    /// Applies the precedence rule: a non-empty plural variable ignores the singular one.
    /// - Parameters:
    ///   - plural: e.g. `MISTRAL_API_KEYS`
    ///   - singular: e.g. `MISTRAL_API_KEY`
    ///   - environment: injectable for tests; defaults to the process environment.
    /// - Returns: the keys in their original (unshuffled) order; empty when nothing is configured.
    public static func resolveKeys(
        plural: String, singular: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let many = parse(environment[plural])
        if !many.isEmpty { return many }
        return parse(environment[singular])
    }

    /// - Parameters:
    ///   - keys: keys in priority order (after shuffling, if requested).
    ///   - shuffle: shuffle once at creation so different runs/processes start on different keys.
    public init(keys: [String], shuffle: Bool = true) {
        self.keys = shuffle ? keys.shuffled() : keys
    }

    /// Pool for `provider` built from the environment (precedence rule above).
    public static func fromEnvironment(
        _ provider: AIProvider,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        shuffle: Bool = true
    ) -> APIKeyPool {
        APIKeyPool(
            keys: resolveKeys(plural: provider.pluralKeyVariable, singular: provider.singularKeyVariable,
                              environment: environment),
            shuffle: shuffle)
    }

    /// First key in the (shuffled) order, or nil when the pool is empty.
    public var firstKey: String? { keys.first }

    public var count: Int { keys.count }
    public var isEmpty: Bool { keys.isEmpty }

    /// Runs `body` with the current key; on failure moves to the next key, and so on.
    ///
    /// Any error counts as a key failure (an exhausted quota, a revoked key and a 402 all look
    /// different but are all fixed by trying another key). To avoid sending a request that is
    /// invalid for every key (e.g. HTTP 400) to all N keys, at most `maxAttempts` keys are tried
    /// per call; the cursor then moves past them so the NEXT call starts with untried keys.
    ///
    /// - Parameters:
    ///   - maxAttempts: cap on keys tried; `nil` means the `E09_AI_MAX_KEY_ATTEMPTS` environment
    ///     variable, defaulting to 5.
    ///   - provider: only used to label the thrown error.
    ///   - body: the request, given the key to use.
    /// - Throws: `AIProviderError.allKeysFailed` when no key worked (also when the pool is empty);
    ///   `CancellationError` is rethrown immediately.
    public func perform<T>(
        provider: AIProvider, maxAttempts: Int? = nil,
        _ body: (String) async throws -> T
    ) async throws -> T {
        guard !keys.isEmpty else {
            throw AIProviderError.allKeysFailed(provider: provider, attempts: 0, lastError: "no key configured")
        }
        let cap = maxAttempts
            ?? Int(ProcessInfo.processInfo.environment["E09_AI_MAX_KEY_ATTEMPTS"] ?? "")
            ?? 5
        let attempts = max(1, min(keys.count, cap))

        let start = lock.withLock { cursor }

        var lastError = "unknown"
        for offset in 0..<attempts {
            let index = (start + offset) % keys.count
            do {
                let value = try await body(keys[index])
                lock.withLock { cursor = index }   // stick to the key that works
                return value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error.localizedDescription
            }
        }
        lock.withLock { cursor = (start + attempts) % keys.count }
        throw AIProviderError.allKeysFailed(provider: provider, attempts: attempts, lastError: lastError)
    }
}

// MARK: - Neutral chat types

/// One chat message. Deliberately provider-neutral: tool results are folded into plain
/// user/assistant text (see `AIServices.chatWithToolResult`) because the native tool-calling
/// message formats differ between providers and a failover may switch provider between turns.
public struct AIChatMessage {
    public enum Role: String { case system, user, assistant }
    public var role: Role
    public var text: String
    /// Optional JPEG attached to a user message (vision).
    public var imageJPEG: Data?

    public static func system(_ text: String) -> AIChatMessage { .init(role: .system, text: text, imageJPEG: nil) }
    public static func user(_ text: String) -> AIChatMessage { .init(role: .user, text: text, imageJPEG: nil) }
    public static func assistant(_ text: String) -> AIChatMessage { .init(role: .assistant, text: text, imageJPEG: nil) }
    public static func user(_ text: String, imageJPEG: Data) -> AIChatMessage {
        .init(role: .user, text: text, imageJPEG: imageJPEG)
    }
}

/// A function the model may call, described with a JSON schema for its arguments.
public struct AIToolDefinition {
    public let name: String
    public let description: String
    /// JSON-schema object. Parameterless tools use the default.
    public let parametersJSONSchema: [String: Any]

    public init(name: String, description: String,
                parametersJSONSchema: [String: Any] = ["type": "object", "properties": [String: Any]()]) {
        self.name = name
        self.description = description
        self.parametersJSONSchema = parametersJSONSchema
    }

    /// Whether the schema declares at least one property. Gemini rejects an empty object schema,
    /// so parameterless tools must omit `parameters` for it.
    var hasParameters: Bool {
        guard let props = parametersJSONSchema["properties"] as? [String: Any] else { return false }
        return !props.isEmpty
    }
}

/// A tool invocation requested by the model.
public struct AIToolCall {
    public let name: String
    public let argumentsJSON: String
}

/// Outcome of a chat turn: a direct answer, tool calls to satisfy, or (rarely) both.
public struct AIChatResult {
    public let text: String?
    public let toolCalls: [AIToolCall]
    /// Which provider produced it (useful for logs/tests).
    public let provider: AIProvider
}

// MARK: - Facade

/// Entry point used by the demo and the tests: picks providers and keys, performs failover.
public final class AIServices: @unchecked Sendable {

    private let environment: [String: String]
    private let pools: [AIProvider: APIKeyPool]
    private let session: URLSession
    /// Receives one human-readable line per failover/success event. Defaults to `print`.
    /// Lines never contain API keys.
    public var log: (String) -> Void = { print($0) }

    /// - Parameters:
    ///   - environment: injectable for tests; defaults to the process environment.
    ///   - shuffleKeys: false makes key order deterministic (tests).
    public init(environment: [String: String] = ProcessInfo.processInfo.environment,
                shuffleKeys: Bool = true, session: URLSession = .shared) {
        self.environment = environment
        self.session = session
        var built: [AIProvider: APIKeyPool] = [:]
        for provider in AIProvider.allCases {
            built[provider] = APIKeyPool.fromEnvironment(provider, environment: environment, shuffle: shuffleKeys)
        }
        self.pools = built
    }

    /// Reply/transcription language: `E09_LANGUAGE`, else `MISTRAL_LANGUAGE`, else "fr".
    public var language: String {
        for name in ["E09_LANGUAGE", "MISTRAL_LANGUAGE"] {
            if let value = environment[name], !value.isEmpty { return value }
        }
        return "fr"
    }

    /// Providers that will be tried for `capability`, in order: the routing override if set
    /// (unknown names are ignored), else the defaults — restricted to providers that implement
    /// the capability AND have at least one key.
    public func providers(for capability: AICapability) -> [AIProvider] {
        let override = (environment["E09_\(capability.rawValue.uppercased())_PROVIDERS"] ?? "")
            .split(separator: ",")
            .compactMap { AIProvider(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) }
        let ordered = override.isEmpty ? capability.defaultProviders : override
        return ordered.filter { provider in
            capability.defaultProviders.contains(provider) && !(pools[provider]?.isEmpty ?? true)
        }
    }

    /// True when at least one provider can serve `capability`.
    public func isAvailable(_ capability: AICapability) -> Bool { !providers(for: capability).isEmpty }

    /// One line per capability, e.g. `stt: cohere(21) > gemini(21)`; key COUNTS only.
    public var configurationSummary: String {
        AICapability.allCases.map { capability in
            let chain = providers(for: capability).map { "\($0.rawValue)(\(pools[$0]?.count ?? 0))" }
            return "\(capability.rawValue): " + (chain.isEmpty ? "none" : chain.joined(separator: " > "))
        }.joined(separator: "\n")
    }

    /// Model used for `provider`/`capability`; `E09_MODEL_<PROVIDER>_<CAPABILITY>` overrides the
    /// built-in default. The defaults are the ones that worked on free-tier keys in November 2026;
    /// model catalogs change, hence the override.
    public func model(_ provider: AIProvider, _ capability: AICapability) -> String {
        let variable = "E09_MODEL_\(provider.rawValue.uppercased())_\(capability.rawValue.uppercased())"
        if let value = environment[variable], !value.isEmpty { return value }
        switch (provider, capability) {
        case (.mistral, .stt):     return "voxtral-mini-latest"
        case (.mistral, .tts):     return "voxtral-mini-tts-latest"
        case (.mistral, .chat):    return "mistral-small-latest"
        case (.mistral, .vision):  return "ministral-14b-latest"
        case (.cohere, .stt):      return "cohere-transcribe-03-2026"
        case (.cohere, .chat):     return "command-a-03-2025"
        case (.cohere, .vision):   return "command-a-vision-07-2025"
        case (.cohere, .tts):      return ""   // Cohere has no TTS
        case (.gemini, .stt):      return "gemini-3.5-transcribe"
        case (.gemini, .tts):      return "gemini-3.8-flash-tts"
        case (.gemini, .chat):     return "gemini-flash-lite-latest"
        case (.gemini, .vision):   return "gemini-flash-lite-latest"
        case (.openrouter, .tts):  return "fish-audio/s2.1-pro-free:free"   // the ":free" suffix is mandatory
        case (.openrouter, .chat): return "openrouter/free"
        case (.openrouter, .vision): return "google/gemma-4-31b-it:free"
        case (.openrouter, .stt):  return ""   // audio input needs a prepaid balance on OpenRouter
        }
    }

    // MARK: Routing with failover

    /// Tries each provider of `capability` in order (each one cycling through its own keys) and
    /// returns the first success.
    private func route<T>(
        _ capability: AICapability,
        _ attempt: (AIProvider, String) async throws -> T
    ) async throws -> T {
        let chain = providers(for: capability)
        guard !chain.isEmpty else {
            throw AIProviderError.noProviderConfigured(capability: capability, candidates: capability.defaultProviders)
        }
        var failures: [String] = []
        for provider in chain {
            guard let pool = pools[provider] else { continue }
            do {
                let value = try await pool.perform(provider: provider) { key in try await attempt(provider, key) }
                log("[ai] \(capability.rawValue) served by \(provider.rawValue)")
                return value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures.append("\(provider.rawValue): \(error.localizedDescription)")
                log("[ai] \(capability.rawValue) failed on \(provider.rawValue) (\(error.localizedDescription)); trying next provider")
            }
        }
        throw AIProviderError.allProvidersFailed(capability: capability, failures: failures)
    }

    // MARK: Public API

    /// Speech to text.
    /// - Parameters:
    ///   - audioData: encoded audio (Ogg/Opus, WAV, MP3, FLAC…).
    ///   - fileName: its name; the extension selects the MIME type sent to the provider.
    ///   - language: ISO code ("fr"); defaults to `self.language`.
    /// - Returns: the transcription (trimmed, possibly empty if no speech was heard).
    public func transcribe(audioData: Data, fileName: String = "audio.ogg", language: String? = nil) async throws -> String {
        guard !audioData.isEmpty else { throw AIProviderError.invalidInput("empty audio") }
        let lang = language ?? self.language
        return try await route(.stt) { provider, key in
            let model = self.model(provider, .stt)
            switch provider {
            case .cohere:
                return try await AIBackends.cohereTranscribe(session: self.session, key: key, model: model,
                                                              audio: audioData, fileName: fileName, language: lang)
            case .gemini:
                return try await AIBackends.geminiTranscribe(session: self.session, key: key, model: model,
                                                              audio: audioData, fileName: fileName, language: lang)
            case .mistral:
                let client = try MistralAI(config: .init(apiKey: key, sttLanguage: lang, sttModel: model))
                return try await client.transcribe(audioData: audioData, fileName: fileName, language: lang, model: model)
            case .openrouter:
                throw AIProviderError.invalidInput("OpenRouter has no free speech-to-text")
            }
        }
    }

    /// Text to speech.
    /// - Returns: the audio bytes and a file extension matching their real container, so the
    ///   caller can save/play them (OpenRouter → mp3, Gemini → wav, Mistral → sniffed).
    public func synthesize(text: String, language: String? = nil) async throws -> (audio: Data, fileExtension: String) {
        guard !text.isEmpty else { throw AIProviderError.invalidInput("empty text") }
        let lang = language ?? self.language
        return try await route(.tts) { provider, key in
            let model = self.model(provider, .tts)
            let audio: Data
            switch provider {
            case .openrouter:
                audio = try await AIBackends.openRouterSpeech(session: self.session, key: key, model: model, text: text)
            case .gemini:
                audio = try await AIBackends.geminiSpeech(session: self.session, key: key, model: model, text: text)
            case .mistral:
                let client = try MistralAI(config: .init(apiKey: key, ttsModel: model))
                // The Mistral voice encodes the language; /audio/speech has no `language` field.
                let voice = MistralAI.getAvailableVoices()[lang]?.values.first
                audio = try await client.synthesize(text: text, voiceID: voice)
            case .cohere:
                throw AIProviderError.invalidInput("Cohere has no text-to-speech")
            }
            return (audio, AIBackends.audioFileExtension(for: audio))
        }
    }

    /// One chat turn, optionally with tools. Messages may carry a JPEG; if any does, the
    /// `vision` provider chain and models are used instead of the `chat` ones.
    public func chat(messages: [AIChatMessage], tools: [AIToolDefinition] = []) async throws -> AIChatResult {
        let capability: AICapability = messages.contains { $0.imageJPEG != nil } ? .vision : .chat
        return try await route(capability) { provider, key in
            let model = self.model(provider, capability)
            switch provider {
            case .mistral:
                return try await AIBackends.openAIStyleChat(session: self.session, provider: .mistral,
                    url: "https://api.mistral.ai/v1/chat/completions", key: key, model: model, messages: messages, tools: tools)
            case .openrouter:
                return try await AIBackends.openAIStyleChat(session: self.session, provider: .openrouter,
                    url: "https://openrouter.ai/api/v1/chat/completions", key: key, model: model, messages: messages, tools: tools)
            case .cohere:
                return try await AIBackends.cohereChat(session: self.session, key: key, model: model, messages: messages, tools: tools)
            case .gemini:
                return try await AIBackends.geminiChat(session: self.session, key: key, model: model, messages: messages, tools: tools)
            }
        }
    }

    /// One-shot vision question about a JPEG.
    public func describeImage(jpeg: Data, prompt: String) async throws -> String {
        let result = try await chat(messages: [.user(prompt, imageJPEG: jpeg)])
        guard let text = result.text, !text.isEmpty else {
            throw AIProviderError.malformedResponse(provider: result.provider, detail: "vision model returned no text")
        }
        return text
    }

    /// Second turn of a tool-calling exchange: tells the model what the tool returned and asks
    /// for the final spoken reply. The result is folded into plain text on purpose (see
    /// `AIChatMessage`): it works with every provider and survives a provider switch.
    public func chatWithToolResult(
        messages: [AIChatMessage], toolName: String, toolResult: String
    ) async throws -> String {
        let followUp = messages + [
            .assistant("J'utilise l'outil \(toolName)."),
            .user("Résultat de l'outil \(toolName) : \(toolResult)\nFormule maintenant la réponse finale à l'utilisateur, sans appeler d'outil.")
        ]
        let result = try await chat(messages: followUp, tools: [])
        return (result.text?.isEmpty == false) ? result.text! : toolResult
    }
}

// MARK: - Provider backends

/// Raw HTTP implementations, one function per provider × capability. They take the key as a
/// parameter (no state) so the key pool can retry them freely.
enum AIBackends {

    // MARK: Shared helpers

    /// Sends `request`, returns the body for 2xx, otherwise throws `.httpError` with a short
    /// message extracted from the usual JSON error shapes (so logs stay readable and never
    /// include the Authorization header).
    static func send(_ request: URLRequest, session: URLSession, provider: AIProvider) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIProviderError.malformedResponse(provider: provider, detail: "not an HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AIProviderError.httpError(provider: provider, status: http.statusCode, message: shortErrorMessage(data))
        }
        return (data, http)
    }

    /// Extracts `error.message` / `message` / `detail` from a JSON error body, else the raw text;
    /// truncated to 160 characters.
    static func shortErrorMessage(_ data: Data) -> String {
        var message = String(data: data, encoding: .utf8) ?? "<non-text body>"
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let text = error["message"] as? String {
                message = text
            } else if let text = object["message"] as? String {
                message = text
            } else if let text = object["detail"] as? String {
                message = text
            }
        }
        let flat = message.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 160 ? String(flat.prefix(160)) + "…" : flat
    }

    static func jsonRequest(url: String, headers: [String: String], body: [String: Any]) throws -> URLRequest {
        guard let target = URL(string: url) else {
            throw AIProviderError.invalidInput("invalid URL \(url)")
        }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.timeoutInterval = 90   // TTS/vision on free tiers can take a while
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func jsonObject(_ data: Data, provider: AIProvider) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AIProviderError.malformedResponse(provider: provider, detail: "body is not a JSON object")
        }
        return object
    }

    /// MIME type for an audio file name; Ogg is the default because that is what the glasses'
    /// Opus stream is muxed into (`OggOpusMuxer`).
    static func audioMimeType(fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "wav": return "audio/wav"
        case "mp3": return "audio/mp3"
        case "flac": return "audio/flac"
        case "m4a", "aac": return "audio/aac"
        default: return "audio/ogg"
        }
    }

    /// Detects the audio container from magic bytes so the caller can name a temp file with the
    /// right extension (afplay fails with "AudioFileOpen failed" on a mismatched extension).
    static func audioFileExtension(for data: Data) -> String {
        guard data.count >= 12 else { return "mp3" }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46 { return "wav" }   // "RIFF"
        if b[0] == 0x4F, b[1] == 0x67, b[2] == 0x67, b[3] == 0x53 { return "ogg" }   // "OggS"
        if b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 { return "flac" }  // "fLaC"
        return "mp3"                                                                    // ID3 tag / MPEG sync / default
    }

    /// Builds a multipart/form-data body. `file` is (field, fileName, mimeType, bytes).
    static func multipartRequest(
        url: String, headers: [String: String], fields: [String: String],
        file: (field: String, fileName: String, mimeType: String, data: Data)
    ) throws -> URLRequest {
        guard let target = URL(string: url) else { throw AIProviderError.invalidInput("invalid URL \(url)") }
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        for (name, value) in fields {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(file.field)\"; filename=\"\(file.fileName)\"\r\n")
        append("Content-Type: \(file.mimeType)\r\n\r\n")
        body.append(file.data)
        append("\r\n--\(boundary)--\r\n")
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        return request
    }

    // MARK: STT

    /// Cohere `/v2/audio/transcriptions`. Returns `{ "text": ... }`.
    static func cohereTranscribe(session: URLSession, key: String, model: String, audio: Data,
                                 fileName: String, language: String) async throws -> String {
        let request = try multipartRequest(
            url: "https://api.cohere.com/v2/audio/transcriptions",
            headers: ["Authorization": "Bearer \(key)"],
            fields: ["model": model, "language": language],
            file: ("file", fileName, audioMimeType(fileName: fileName), audio))
        let (data, _) = try await send(request, session: session, provider: .cohere)
        guard let text = try jsonObject(data, provider: .cohere)["text"] as? String else {
            throw AIProviderError.malformedResponse(provider: .cohere, detail: "missing text")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Gemini audio understanding through `generateContent` with the audio inlined as base64
    /// (fine for the short utterances this demo records; the inline limit is ~20 MB).
    static func geminiTranscribe(session: URLSession, key: String, model: String, audio: Data,
                                 fileName: String, language: String) async throws -> String {
        let body: [String: Any] = ["contents": [["parts": [
            ["text": "Transcribe this audio verbatim (language code: \(language)). Output only the transcription, with no comment."],
            ["inlineData": ["mimeType": audioMimeType(fileName: fileName), "data": audio.base64EncodedString()]]
        ]]]]
        let request = try jsonRequest(
            url: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent",
            headers: ["x-goog-api-key": key], body: body)
        let (data, _) = try await send(request, session: session, provider: .gemini)
        return try geminiText(data).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: TTS

    /// OpenRouter `/audio/speech`. The response is the raw audio (not JSON); an error is JSON,
    /// so a 200 that starts with "{" is treated as a failure too.
    static func openRouterSpeech(session: URLSession, key: String, model: String, text: String) async throws -> Data {
        let request = try jsonRequest(
            url: "https://openrouter.ai/api/v1/audio/speech",
            headers: ["Authorization": "Bearer \(key)"],
            body: ["model": model, "input": text, "response_format": "mp3"])
        let (data, _) = try await send(request, session: session, provider: .openrouter)
        if data.first == UInt8(ascii: "{") {
            throw AIProviderError.httpError(provider: .openrouter, status: 200, message: shortErrorMessage(data))
        }
        guard data.count > 100 else {
            throw AIProviderError.malformedResponse(provider: .openrouter, detail: "audio too short (\(data.count) bytes)")
        }
        return data
    }

    /// Gemini TTS: the audio comes back base64-encoded in `inlineData` and — verified — is
    /// already a complete WAV file (starts with "RIFF"), so it needs no container wrapping.
    static func geminiSpeech(session: URLSession, key: String, model: String, text: String) async throws -> Data {
        let body: [String: Any] = [
            "contents": [["parts": [["text": text]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": "Kore"]]]
            ]
        ]
        let request = try jsonRequest(
            url: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent",
            headers: ["x-goog-api-key": key], body: body)
        let (data, _) = try await send(request, session: session, provider: .gemini)
        let root = try jsonObject(data, provider: .gemini)
        guard let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let inline = parts.compactMap({ $0["inlineData"] as? [String: Any] }).first,
              let base64 = inline["data"] as? String,
              let audio = Data(base64Encoded: base64), !audio.isEmpty else {
            throw AIProviderError.malformedResponse(provider: .gemini, detail: "no inline audio in response")
        }
        return audio
    }

    // MARK: Chat

    /// OpenAI-compatible chat (Mistral, OpenRouter): `choices[0].message`.
    static func openAIStyleChat(session: URLSession, provider: AIProvider, url: String, key: String, model: String,
                                messages: [AIChatMessage], tools: [AIToolDefinition]) async throws -> AIChatResult {
        var body: [String: Any] = ["model": model, "messages": messages.map(openAIMessage)]
        if !tools.isEmpty {
            body["tools"] = tools.map(openAITool)
            body["tool_choice"] = "auto"
        }
        let request = try jsonRequest(url: url, headers: ["Authorization": "Bearer \(key)"], body: body)
        let (data, _) = try await send(request, session: session, provider: provider)
        guard let choices = try jsonObject(data, provider: provider)["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw AIProviderError.malformedResponse(provider: provider, detail: "no choices[0].message")
        }
        return AIChatResult(text: message["content"] as? String,
                            toolCalls: parseOpenAIToolCalls(message["tool_calls"]), provider: provider)
    }

    /// Cohere `/v2/chat`: same request shape as OpenAI, but the answer is
    /// `message.content[].text` and `message.tool_calls`.
    static func cohereChat(session: URLSession, key: String, model: String,
                           messages: [AIChatMessage], tools: [AIToolDefinition]) async throws -> AIChatResult {
        var body: [String: Any] = ["model": model, "messages": messages.map(openAIMessage)]
        if !tools.isEmpty { body["tools"] = tools.map(openAITool) }
        let request = try jsonRequest(url: "https://api.cohere.com/v2/chat",
                                      headers: ["Authorization": "Bearer \(key)"], body: body)
        let (data, _) = try await send(request, session: session, provider: .cohere)
        guard let message = try jsonObject(data, provider: .cohere)["message"] as? [String: Any] else {
            throw AIProviderError.malformedResponse(provider: .cohere, detail: "no message")
        }
        let blocks = (message["content"] as? [[String: Any]]) ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined()
        return AIChatResult(text: text.isEmpty ? nil : text,
                            toolCalls: parseOpenAIToolCalls(message["tool_calls"]), provider: .cohere)
    }

    /// Gemini `generateContent` used as a chat: system prompt in `systemInstruction`, roles
    /// `user`/`model`, tools as `functionDeclarations`, calls returned as `functionCall` parts.
    static func geminiChat(session: URLSession, key: String, model: String,
                           messages: [AIChatMessage], tools: [AIToolDefinition]) async throws -> AIChatResult {
        var contents: [[String: Any]] = []
        var system: [[String: Any]] = []
        for message in messages {
            if message.role == .system { system.append(["text": message.text]); continue }
            var parts: [[String: Any]] = [["text": message.text]]
            if let jpeg = message.imageJPEG {
                parts.append(["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]])
            }
            contents.append(["role": message.role == .assistant ? "model" : "user", "parts": parts])
        }
        var body: [String: Any] = ["contents": contents]
        if !system.isEmpty { body["systemInstruction"] = ["parts": system] }
        if !tools.isEmpty {
            body["tools"] = [["functionDeclarations": tools.map { tool -> [String: Any] in
                var declaration: [String: Any] = ["name": tool.name, "description": tool.description]
                if tool.hasParameters { declaration["parameters"] = tool.parametersJSONSchema }
                return declaration
            }]]
        }
        let request = try jsonRequest(
            url: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent",
            headers: ["x-goog-api-key": key], body: body)
        let (data, _) = try await send(request, session: session, provider: .gemini)
        let parts = try geminiParts(data)
        let text = parts.compactMap { $0["text"] as? String }.joined()
        var calls: [AIToolCall] = []
        for part in parts {
            guard let call = part["functionCall"] as? [String: Any], let name = call["name"] as? String else { continue }
            let args = (call["args"] as? [String: Any]) ?? [:]
            let json = (try? JSONSerialization.data(withJSONObject: args)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            calls.append(AIToolCall(name: name, argumentsJSON: json))
        }
        return AIChatResult(text: text.isEmpty ? nil : text, toolCalls: calls, provider: .gemini)
    }

    // MARK: Serialisation helpers

    /// Neutral message → OpenAI-style message (also accepted by Cohere v2). Images use the object
    /// form `{"url": ...}` which every one of these providers accepts.
    static func openAIMessage(_ message: AIChatMessage) -> [String: Any] {
        guard let jpeg = message.imageJPEG else { return ["role": message.role.rawValue, "content": message.text] }
        return ["role": message.role.rawValue, "content": [
            ["type": "text", "text": message.text],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]]
        ]]
    }

    static func openAITool(_ tool: AIToolDefinition) -> [String: Any] {
        ["type": "function", "function": [
            "name": tool.name, "description": tool.description, "parameters": tool.parametersJSONSchema
        ]]
    }

    static func parseOpenAIToolCalls(_ raw: Any?) -> [AIToolCall] {
        guard let calls = raw as? [[String: Any]] else { return [] }
        return calls.compactMap { call in
            guard let function = call["function"] as? [String: Any], let name = function["name"] as? String else { return nil }
            return AIToolCall(name: name, argumentsJSON: (function["arguments"] as? String) ?? "{}")
        }
    }

    /// `candidates[0].content.parts` of a Gemini response.
    static func geminiParts(_ data: Data) throws -> [[String: Any]] {
        let root = try jsonObject(data, provider: .gemini)
        guard let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw AIProviderError.malformedResponse(provider: .gemini, detail: "no candidates[0].content.parts")
        }
        return parts
    }

    /// Concatenated text parts of a Gemini response.
    static func geminiText(_ data: Data) throws -> String {
        try geminiParts(data).compactMap { $0["text"] as? String }.joined()
    }
}
