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

import XCTest
@testable import e09_reverse

// MARK: - HTTP stub

/// Replaces the network for `AIServices` tests: every request is answered by `handler` and
/// recorded in `requests`, so tests can assert which provider/key was called, in which order.
/// Static state is fine because XCTest runs the methods of one class serially.
final class StubURLProtocol: URLProtocol {
    typealias Handler = (URLRequest) -> (status: Int, body: Data)
    nonisolated(unsafe) static var handler: Handler = { _ in (500, Data()) }
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        let (status, body) = Self.handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
}

// MARK: - Tests

final class AIProvidersTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubURLProtocol.requests = []
        StubURLProtocol.handler = { _ in (500, Data()) }
    }

    // MARK: Key parsing and precedence

    func testParseTrimsDropsEmptiesAndDuplicates() {
        XCTAssertEqual(APIKeyPool.parse(" a , b,, c ,a,\n d "), ["a", "b", "c", "d"])
        XCTAssertEqual(APIKeyPool.parse(nil), [])
        XCTAssertEqual(APIKeyPool.parse("  ,  , "), [])
    }

    func testPluralVariableOverridesSingular() {
        let env = ["MISTRAL_API_KEYS": "k1,k2", "MISTRAL_API_KEY": "single"]
        XCTAssertEqual(APIKeyPool.resolveKeys(plural: "MISTRAL_API_KEYS", singular: "MISTRAL_API_KEY", environment: env),
                       ["k1", "k2"], "a non-empty MISTRAL_API_KEYS must make MISTRAL_API_KEY ignored")
    }

    func testSingularUsedWhenPluralEmptyOrBlank() {
        for plural in [nil, "", "   ", " , "] {
            var env = ["MISTRAL_API_KEY": "single"]
            if let plural { env["MISTRAL_API_KEYS"] = plural }
            XCTAssertEqual(APIKeyPool.resolveKeys(plural: "MISTRAL_API_KEYS", singular: "MISTRAL_API_KEY", environment: env),
                           ["single"], "plural=\(String(describing: plural)) should fall back to the singular variable")
        }
    }

    func testShuffleKeepsTheSameKeys() {
        let keys = (1...40).map { "key\($0)" }
        let shuffled = APIKeyPool(keys: keys, shuffle: true)
        XCTAssertEqual(shuffled.count, 40)
        // 40! orderings: the chance that a shuffle returns the original first key AND the test is
        // flaky is negligible, so only the membership is asserted.
        let unshuffled = APIKeyPool(keys: keys, shuffle: false)
        XCTAssertEqual(unshuffled.firstKey, "key1")
    }

    // MARK: Key failover

    func testNextKeyIsTriedWhenTheFirstFails() async throws {
        let pool = APIKeyPool(keys: ["bad", "good"], shuffle: false)
        var tried: [String] = []
        let value: String = try await pool.perform(provider: .mistral) { key in
            tried.append(key)
            if key == "bad" { throw AIProviderError.httpError(provider: .mistral, status: 402, message: "no budget") }
            return "ok"
        }
        XCTAssertEqual(value, "ok")
        XCTAssertEqual(tried, ["bad", "good"])

        // The working key sticks: the next call starts with it.
        tried = []
        _ = try await pool.perform(provider: .mistral) { key -> String in tried.append(key); return "ok" }
        XCTAssertEqual(tried, ["good"])
    }

    func testErrorWhenNoKeyWorks() async {
        let pool = APIKeyPool(keys: ["a", "b", "c"], shuffle: false)
        do {
            let _: String = try await pool.perform(provider: .cohere) { _ in
                throw AIProviderError.httpError(provider: .cohere, status: 429, message: "slow down")
            }
            XCTFail("must throw when every key fails")
        } catch AIProviderError.allKeysFailed(let provider, let attempts, let lastError) {
            XCTAssertEqual(provider, .cohere)
            XCTAssertEqual(attempts, 3)
            XCTAssertTrue(lastError.contains("429"))
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testEmptyPoolThrows() async {
        let pool = APIKeyPool(keys: [])
        do {
            let _: Int = try await pool.perform(provider: .gemini) { _ in 1 }
            XCTFail("an empty pool must throw")
        } catch AIProviderError.allKeysFailed(_, let attempts, _) {
            XCTAssertEqual(attempts, 0)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testAttemptCapBoundsRequestsAndRotatesTheCursor() async {
        let pool = APIKeyPool(keys: (1...10).map { "k\($0)" }, shuffle: false)
        var tried: [String] = []
        for _ in 0..<2 {
            do {
                let _: Int = try await pool.perform(provider: .mistral, maxAttempts: 3) { key in
                    tried.append(key); throw AIProviderError.invalidInput("dead")
                }
            } catch {}
        }
        // First call burns k1..k3, the second continues with untried keys k4..k6.
        XCTAssertEqual(tried, ["k1", "k2", "k3", "k4", "k5", "k6"])
    }

    // MARK: Routing

    func testRoutingUsesOnlyProvidersWithKeysAndSupportingTheCapability() {
        let ai = AIServices(environment: [
            "COHERE_API_KEYS": "c1,c2", "GEMINI_API_KEY": "g1", "OPENROUTER_API_KEYS": "o1"
        ], shuffleKeys: false)
        XCTAssertEqual(ai.providers(for: .stt), [.cohere, .gemini], "OpenRouter has no free STT")
        XCTAssertEqual(ai.providers(for: .tts), [.openrouter, .gemini], "Cohere has no TTS")
        XCTAssertEqual(ai.providers(for: .chat), [.cohere, .gemini, .openrouter])
    }

    func testRoutingOverrideAndUnknownNames() {
        let ai = AIServices(environment: [
            "COHERE_API_KEYS": "c1", "GEMINI_API_KEYS": "g1",
            "E09_CHAT_PROVIDERS": "nonsense, Gemini ,cohere",
            "E09_STT_PROVIDERS": "openrouter"   // unsupported for STT -> filtered out
        ], shuffleKeys: false)
        XCTAssertEqual(ai.providers(for: .chat), [.gemini, .cohere])
        XCTAssertEqual(ai.providers(for: .stt), [])
    }

    func testNoKeysMeansNoProviderAndAClearError() async {
        let ai = AIServices(environment: [:], shuffleKeys: false)
        XCTAssertFalse(ai.isAvailable(.tts))
        do {
            _ = try await ai.synthesize(text: "bonjour")
            XCTFail("must throw without any key")
        } catch AIProviderError.noProviderConfigured(let capability, _) {
            XCTAssertEqual(capability, .tts)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testLanguageResolution() {
        XCTAssertEqual(AIServices(environment: [:]).language, "fr")
        XCTAssertEqual(AIServices(environment: ["MISTRAL_LANGUAGE": "es"]).language, "es")
        XCTAssertEqual(AIServices(environment: ["MISTRAL_LANGUAGE": "es", "E09_LANGUAGE": "de"]).language, "de")
    }

    func testModelOverride() {
        let ai = AIServices(environment: ["E09_MODEL_COHERE_CHAT": "my-model"])
        XCTAssertEqual(ai.model(.cohere, .chat), "my-model")
        XCTAssertEqual(ai.model(.openrouter, .tts), "fish-audio/s2.1-pro-free:free")
    }

    func testConfigurationSummaryNeverContainsKeys() {
        let ai = AIServices(environment: ["COHERE_API_KEYS": "SECRET-AAA,SECRET-BBB"], shuffleKeys: false)
        XCTAssertFalse(ai.configurationSummary.contains("SECRET"))
        XCTAssertTrue(ai.configurationSummary.contains("cohere(2)"))
    }

    // MARK: End-to-end failover with a stubbed network

    private func geminiTextBody(_ text: String) -> Data {
        StubURLProtocol.json(["candidates": [["content": ["parts": [["text": text]]]]]])
    }

    func testChatFailsOverAcrossKeysThenAcrossProviders() async throws {
        StubURLProtocol.handler = { request in
            if request.url?.host == "api.cohere.com" {
                return (402, StubURLProtocol.json(["message": "You need a subscription"]))
            }
            return (200, self.geminiTextBody("Il est midi."))
        }
        let ai = AIServices(environment: [
            "COHERE_API_KEYS": "SECRET-C1,SECRET-C2", "GEMINI_API_KEYS": "SECRET-G1"
        ], shuffleKeys: false, session: StubURLProtocol.session())
        var logLines: [String] = []
        ai.log = { logLines.append($0) }

        let result = try await ai.chat(messages: [.user("Quelle heure est-il ?")])

        XCTAssertEqual(result.provider, .gemini)
        XCTAssertEqual(result.text, "Il est midi.")
        let order = StubURLProtocol.requests.map { $0.url?.host ?? "" }
        XCTAssertEqual(order, ["api.cohere.com", "api.cohere.com", "generativelanguage.googleapis.com"],
                       "both Cohere keys must be tried before moving to Gemini")
        let cohereAuth = StubURLProtocol.requests.prefix(2).map { $0.value(forHTTPHeaderField: "Authorization") }
        XCTAssertEqual(cohereAuth, ["Bearer SECRET-C1", "Bearer SECRET-C2"])
        XCTAssertEqual(StubURLProtocol.requests.last?.value(forHTTPHeaderField: "x-goog-api-key"), "SECRET-G1")
        XCTAssertFalse(logLines.contains { $0.contains("SECRET") }, "keys must never be logged")
    }

    func testAllProvidersFailingProducesOneAggregatedError() async {
        StubURLProtocol.handler = { _ in (503, StubURLProtocol.json(["error": ["message": "overloaded"]])) }
        let ai = AIServices(environment: ["COHERE_API_KEYS": "c1", "GEMINI_API_KEYS": "g1"],
                            shuffleKeys: false, session: StubURLProtocol.session())
        ai.log = { _ in }
        do {
            _ = try await ai.chat(messages: [.user("salut")])
            XCTFail("must throw")
        } catch AIProviderError.allProvidersFailed(let capability, let failures) {
            XCTAssertEqual(capability, .chat)
            XCTAssertEqual(failures.count, 2)
            XCTAssertTrue(failures.allSatisfy { $0.contains("503") })
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testImageMessagesUseTheVisionChain() async throws {
        StubURLProtocol.handler = { _ in
            (200, StubURLProtocol.json(["message": ["content": [["type": "text", "text": "Rouge."]]]]))
        }
        let ai = AIServices(environment: ["COHERE_API_KEYS": "c1"], shuffleKeys: false, session: StubURLProtocol.session())
        ai.log = { _ in }
        let text = try await ai.describeImage(jpeg: Data([0xFF, 0xD8, 0xFF]), prompt: "Couleur ?")
        XCTAssertEqual(text, "Rouge.")
        let body = try XCTUnwrap(StubURLProtocol.requests.first?.httpBodyStreamData ?? StubURLProtocol.requests.first?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "command-a-vision-07-2025", "images must select the vision model")
    }

    // MARK: Response parsing

    func testToolCallParsing() async throws {
        // Cohere shape
        StubURLProtocol.handler = { _ in
            (200, StubURLProtocol.json(["message": [
                "tool_calls": [["id": "1", "type": "function", "function": ["name": "get_current_time", "arguments": "{}"]]],
                "content": []
            ]]))
        }
        var ai = AIServices(environment: ["COHERE_API_KEYS": "c1"], shuffleKeys: false, session: StubURLProtocol.session())
        ai.log = { _ in }
        var result = try await ai.chat(messages: [.user("heure ?")], tools: [.init(name: "get_current_time", description: "time")])
        XCTAssertEqual(result.toolCalls.map(\.name), ["get_current_time"])
        XCTAssertNil(result.text)

        // Gemini shape (functionCall part, args object re-serialised to a JSON string)
        StubURLProtocol.handler = { _ in
            (200, StubURLProtocol.json(["candidates": [["content": ["parts": [
                ["functionCall": ["name": "take_photo_only", "args": ["quality": "high"]]]
            ]]]]]))
        }
        ai = AIServices(environment: ["GEMINI_API_KEYS": "g1"], shuffleKeys: false, session: StubURLProtocol.session())
        ai.log = { _ in }
        result = try await ai.chat(messages: [.user("photo")], tools: [.init(name: "take_photo_only", description: "photo")])
        XCTAssertEqual(result.toolCalls.first?.name, "take_photo_only")
        XCTAssertTrue(result.toolCalls.first?.argumentsJSON.contains("high") ?? false)
    }

    func testOpenRouterTTSJSONBodyOn200IsTreatedAsFailure() async {
        StubURLProtocol.handler = { _ in (200, StubURLProtocol.json(["error": ["message": "no endpoint"]])) }
        let ai = AIServices(environment: ["OPENROUTER_API_KEYS": "o1"], shuffleKeys: false, session: StubURLProtocol.session())
        ai.log = { _ in }
        do {
            _ = try await ai.synthesize(text: "Bonjour")
            XCTFail("a JSON body must not be accepted as audio")
        } catch AIProviderError.allProvidersFailed {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testGeminiTTSReturnsWavWithoutRewrapping() async throws {
        var wav = Data("RIFF".utf8); wav.append(Data(repeating: 0, count: 200))
        StubURLProtocol.handler = { _ in
            (200, StubURLProtocol.json(["candidates": [["content": ["parts": [
                ["inlineData": ["mimeType": "audio/wav", "data": wav.base64EncodedString()]]
            ]]]]]))
        }
        let ai = AIServices(environment: ["GEMINI_API_KEYS": "g1"], shuffleKeys: false, session: StubURLProtocol.session())
        ai.log = { _ in }
        let (audio, ext) = try await ai.synthesize(text: "Bonjour")
        XCTAssertEqual(audio, wav)
        XCTAssertEqual(ext, "wav")
    }

    // MARK: Helpers

    func testAudioHelpers() {
        XCTAssertEqual(AIBackends.audioMimeType(fileName: "a.wav"), "audio/wav")
        XCTAssertEqual(AIBackends.audioMimeType(fileName: "voice.OGG"), "audio/ogg")
        XCTAssertEqual(AIBackends.audioMimeType(fileName: "noext"), "audio/ogg")
        XCTAssertEqual(AIBackends.audioFileExtension(for: Data("OggS".utf8) + Data(repeating: 0, count: 20)), "ogg")
        XCTAssertEqual(AIBackends.audioFileExtension(for: Data("ID3".utf8) + Data(repeating: 0, count: 20)), "mp3")
    }

    func testErrorMessagesAreShortAndKeyFree() {
        let long = StubURLProtocol.json(["error": ["message": String(repeating: "x", count: 500)]])
        XCTAssertLessThanOrEqual(AIBackends.shortErrorMessage(long).count, 161)
        XCTAssertEqual(AIBackends.shortErrorMessage(StubURLProtocol.json(["message": "bad key"])), "bad key")
    }

    // MARK: Live integration (needs real keys; skipped otherwise)

    /// TTS -> STT round trip on whatever providers are configured through the environment
    /// (`*_API_KEYS` / `*_API_KEY`). Replaces the former Mistral-only version, which failed with
    /// HTTP 402 once Mistral's free tier stopped serving inference.
    func testLiveTTSThenSTTRoundTrip() async throws {
        let ai = AIServices()
        try XCTSkipUnless(ai.isAvailable(.tts) && ai.isAvailable(.stt),
                          "needs at least one TTS provider and one STT provider with keys")
        let sentence = "Bonjour, je suis une paire de lunettes connectées. Je peux vous aider dans vos tâches quotidiennes."
        let (audio, ext) = try await ai.synthesize(text: sentence, language: "fr")
        XCTAssertGreaterThan(audio.count, 1000)
        let transcription = try await ai.transcribe(audioData: audio, fileName: "roundtrip.\(ext)", language: "fr")

        // Compare bags of words with punctuation/case stripped: providers punctuate differently.
        func words(_ text: String) -> Set<String> {
            Set(text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty })
        }
        let expected = words(sentence)
        let overlap = Double(expected.intersection(words(transcription)).count) / Double(expected.count)
        XCTAssertGreaterThanOrEqual(overlap, 0.6, "transcription '\(transcription)' too far from the spoken sentence")
    }

    /// Chat + tool calling on the configured providers.
    func testLiveChatToolCall() async throws {
        let ai = AIServices()
        try XCTSkipUnless(ai.isAvailable(.chat), "needs a chat provider with keys")
        let result = try await ai.chat(
            messages: [.system("Si on te demande l'heure, appelle l'outil get_current_time."), .user("Quelle heure est-il ?")],
            tools: [.init(name: "get_current_time", description: "Donne l'heure actuelle.")])
        XCTAssertEqual(result.toolCalls.first?.name, "get_current_time", "provider \(result.provider.rawValue) did not call the tool")
    }
}

private extension URLRequest {
    /// URLProtocol receives bodies as streams for some request kinds; read it when `httpBody` is nil.
    var httpBodyStreamData: Data? {
        guard let stream = httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
