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

// MARK: - "Hi Luma" end-to-end demo
//
// Reproduces, using generic cloud AI providers instead of any vendor-specific backend, the kind
// of voice-assistant behavior these glasses are designed for, e.g.:
//   "Hi Luma, quelle heure est-il ?"              -> spoken current time
//   "Hi Luma, qu'est-ce que je regarde ?"          -> takes a photo, describes the scene
//   "Hi Luma, prends une photo"                    -> takes a photo, no description
//   "Hi Luma, comment dit-on montre en anglais ?"  -> direct answer (translation), no tool
//
// Pipeline: real wake-word listen (validatePassiveWakeWordListen's capture logic, reused) ->
// STT (already wired into finishAudioCapture) -> chat completion with 3 tools -> tool execution
// (BLE commands) or direct answer -> TTS -> playback via `afplay`.
//
// All AI calls go through `AIServices` (see AIProviders.swift), which routes each capability to
// Cohere / Gemini / OpenRouter / Mistral depending on which keys are configured
// (<PROVIDER>_API_KEYS, comma-separated, or <PROVIDER>_API_KEY) and fails over between keys and
// providers. The reply language is E09_LANGUAGE (or MISTRAL_LANGUAGE; default "fr").
//
// Model choice: provider catalogs change over time. Defaults live in `AIServices.model(_:_:)` and
// can be overridden per provider/capability with E09_MODEL_<PROVIDER>_<CAPABILITY>.

extension BleProbe {

    /// Main entry point for the "Hi Luma" demo — a single real wake-word utterance, end to end.
    func validateHiLumaDemo() async -> Bool {
        let ai = AIServices()
        let required: [AICapability] = [.stt, .chat, .vision, .tts]
        let missing = required.filter { !ai.isAvailable($0) }
        guard missing.isEmpty else {
            print("[hiLumaDemo] No AI provider configured for: \(missing.map(\.rawValue).joined(separator: ", ")).")
            print("[hiLumaDemo] Set COHERE_API_KEYS, GEMINI_API_KEYS, OPENROUTER_API_KEYS or MISTRAL_API_KEYS " +
                  "(comma-separated lists; the singular *_API_KEY variants also work) — aborting")
            return false
        }
        print("[hiLumaDemo] AI routing (provider(number of keys)):\n\(ai.configurationSummary)")

        print("""

        [hiLumaDemo] This demo listens for a REAL, physically-spoken "Hi Luma" (nothing is sent
        over BLE to trigger it), transcribes what you say, decides what to do about it, and
        speaks a reply back through this Mac's speaker.

        WHAT TO DO BEFORE YOU PRESS ENTER:
          1. Get ready to say "Hi Luma" to the glasses OUT LOUD, ALONE — do not say your question
             at the same time. The glasses need a clean, isolated "Hi Luma" to recognize it.
          2. Listening starts the INSTANT you press enter below.
          3. WAIT for the wake-word beep, THEN ask one of:
               "Quelle heure est-il ?"
               "Qu'est-ce que je regarde ?"
               "Prends une photo"
               "Comment dit-on montre en anglais ?"
             (or any similar question — the assistant will do its best with anything you ask)
          4. After you finish speaking, just go quiet and wait — the demo detects the end of
             your sentence from a silence gap (or a 20s safety cap).
        """)
        print("[hiLumaDemo] Press enter when ready to start listening...")
        _ = readLine()

        _ = await probeForAudioStreamAdaptive(
            label: "hiLumaDemo", quietGapSeconds: 2.5, maxDuration: 20.0, sendStopCommandOnVADSilence: true
        )

        guard let transcript = lastTranscribedText, !transcript.isEmpty else {
            print("[hiLumaDemo] No transcription available (no speech captured, or every STT provider " +
                  "failed) — aborting")
            return false
        }
        print("[hiLumaDemo] You said: \"\(transcript)\"")

        // The language picks both the reply language and the transcription hint — set
        // E09_LANGUAGE to "en"/"es"/"de"/"it" to get a localized assistant instead of French.
        let language = ai.language
        let languageNameInFrench = [
            "fr": "français", "en": "anglais", "es": "espagnol", "de": "allemand", "it": "italien"
        ][language] ?? "la langue de code \"\(language)\""

        let systemPrompt = """
        Tu es Luma, l'assistant vocal intégré à des lunettes connectées. Réponds toujours en \
        \(languageNameInFrench), en une ou deux phrases courtes et naturelles, comme si tu parlais \
        à voix haute (pas de listes, pas de markdown). Si on te demande l'heure, appelle l'outil \
        get_current_time. Si on te demande de prendre une photo SANS description, appelle \
        take_photo_only. Si on te demande ce que l'utilisateur regarde, voit, ou une description \
        de la scène/pièce, appelle describe_what_i_see. Pour toute autre question (traduction, \
        culture générale, conversation), réponds directement sans appeler d'outil.
        """

        let tools: [AIToolDefinition] = [
            .init(name: "get_current_time", description: "Donne l'heure actuelle."),
            .init(name: "take_photo_only", description: "Prend une photo sans la décrire."),
            .init(name: "describe_what_i_see", description: "Prend une photo et décrit la scène/les objets visibles.")
        ]
        let conversation: [AIChatMessage] = [.system(systemPrompt), .user(transcript)]

        do {
            let firstTurn = try await ai.chat(messages: conversation, tools: tools)

            let replyText: String
            if let toolCall = firstTurn.toolCalls.first {
                print("[hiLumaDemo] Assistant wants to call: \(toolCall.name)")
                replyText = try await runHiLumaTool(
                    toolCall: toolCall, transcript: transcript, ai: ai, conversation: conversation
                )
            } else if let text = firstTurn.text, !text.isEmpty {
                replyText = text
            } else {
                replyText = "Désolé, je n'ai pas compris."
            }

            print("[hiLumaDemo] Luma: \(replyText)")
            await speakAndPlay(replyText, using: ai)
            return true
        } catch {
            print("[hiLumaDemo] Error during chat completion: \(error.localizedDescription)")
            return false
        }
    }

    /// Executes the tool the model asked for, then returns the final natural-language reply to
    /// speak back. `get_current_time`/`take_photo_only` feed their result back to the model for
    /// a second turn (so the phrasing stays natural); `describe_what_i_see` asks the vision
    /// model directly and uses its answer as-is (no need for a second text-model round trip).
    private func runHiLumaTool(
        toolCall: AIToolCall, transcript: String, ai: AIServices, conversation: [AIChatMessage]
    ) async throws -> String {
        switch toolCall.name {
        case "get_current_time":
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "fr_FR")
            formatter.dateFormat = "HH:mm"
            let timeString = formatter.string(from: Date())
            return try await ai.chatWithToolResult(
                messages: conversation, toolName: toolCall.name, toolResult: "Il est \(timeString).")

        case "take_photo_only":
            print("[hiLumaDemo] Taking photo (TAKE_PHOTO)...")
            let photoOK = validateTakePhoto()
            let resultText = photoOK
                ? "Photo prise avec succès (\(photoBuffer.count) octets)."
                : "La prise de photo a échoué."
            return try await ai.chatWithToolResult(
                messages: conversation, toolName: toolCall.name, toolResult: resultText)

        case "describe_what_i_see":
            print("[hiLumaDemo] Taking photo (TAKE_PHOTO) for description...")
            guard validateTakePhoto(), !photoBuffer.isEmpty else {
                return "Je n'ai pas réussi à prendre de photo."
            }
            print("[hiLumaDemo] Asking the vision model to describe the scene...")
            return try await ai.describeImage(
                jpeg: photoBuffer,
                prompt: "Décris en français, en une ou deux phrases naturelles et orales, les " +
                        "objets et la scène visibles sur cette photo, comme si tu répondais à la " +
                        "question : « \(transcript) »"
            )

        default:
            return "Je ne sais pas comment faire ça."
        }
    }

    /// Synthesizes `text` through the TTS provider chain and plays it back using `afplay`
    /// (ships with macOS — simpler and more robust here than wiring up AVFoundation for a
    /// one-shot playback). `afplay` plays through the system's current default audio OUTPUT
    /// device — if the glasses are paired as a standard Bluetooth audio device (separate from
    /// the BLE GATT connection this tool otherwise uses) and selected as that output, this is
    /// what actually gets the reply to play through the glasses' speaker.
    private func speakAndPlay(_ text: String, using ai: AIServices) async {
        do {
            // `synthesize` returns the extension matching the real container (OpenRouter -> mp3,
            // Gemini -> wav, ...) — afplay can fail outright when the extension is wrong.
            let (audioData, ext) = try await ai.synthesize(text: text)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("hiLumaDemo_reply_\(UUID().uuidString).\(ext)")
            try audioData.write(to: tempURL)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            process.arguments = [tempURL.path]
            try process.run()
            process.waitUntilExit()

            if process.terminationStatus == 0 {
                try? FileManager.default.removeItem(at: tempURL)
            } else {
                print("[hiLumaDemo] ⚠️ afplay exited with status \(process.terminationStatus) — " +
                      "kept the file for inspection: \(tempURL.path) (\(audioData.count) bytes, " +
                      "detected extension: .\(ext))")
            }
        } catch {
            print("[hiLumaDemo] Could not synthesize/play the reply: \(error.localizedDescription)")
        }
    }
}
