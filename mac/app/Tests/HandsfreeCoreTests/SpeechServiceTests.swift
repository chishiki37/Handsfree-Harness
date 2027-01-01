import Foundation
import Testing
@testable import HandsfreeCore

/// What is sent to a speech service, and what is made of its answer.
@Suite struct SpeechServiceTests {
    let openAI = SpeechService.openAI()

    func body(_ r: URLRequest?) -> [String: Any] {
        r?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    @Test func openAIStyleServersGetTheTextAndTheKeyInAHeader() throws {
        let r = try #require(openAI.request("Hello", model: "tts-x", voice: "nova", rate: 0.5, key: "k"))
        #expect(r.url?.absoluteString == openAI.url + "/audio/speech" && r.httpMethod == "POST")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer k")
        let b = body(r)
        #expect(b["input"] as? String == "Hello" && b["model"] as? String == "tts-x" && b["voice"] as? String == "nova")
        #expect(b["response_format"] as? String == "pcm" && b["speed"] == nil)
        #expect(body(openAI.request("Hello", model: "m", voice: "v", rate: 1, key: "k", format: .wav))["speed"] as? Double == 2)
        #expect(SpeechService.mac.request("Hello", model: "", voice: "", rate: 0.5, key: nil) == nil)
    }

    @Test func nothingIsSentInCleartextToAnotherMachine() {
        var s = openAI
        s.url = "http://speech.example.com/v1"
        #expect(s.request("Hello", model: "m", voice: "v", rate: 0.5, key: "k") == nil)
        s.url = "http://127.0.0.1:8880/v1"
        #expect(s.request("Hello", model: "m", voice: "v", rate: 0.5, key: nil) != nil && s.isLocal)
        #expect(!openAI.isLocal && SpeechService.mac.isLocal)
    }

    @Test func modelsThatSpeakAreToldByTheirNames() {
        let ids = ["gpt-6", "gpt-4o-mini-tts", "whisper-1", "kokoro", "gpt-4o-transcribe", "text-embedding-3"]
        #expect(SpeechService.speaking(ids) == ["gpt-4o-mini-tts", "kokoro"])
        #expect(SpeechService.ending("openai/tts-1-hd") != nil && SpeechService.ending("kokoro") == nil)
    }

    @Test func googleGetsItsOwnShape() throws {
        let r = try #require(SpeechService.google().request("Hello", model: "gemini-3.8-flash-tts", voice: "Kore", rate: 0.5, key: "k"))
        #expect(r.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash-tts:streamGenerateContent?alt=sse")
        #expect(r.value(forHTTPHeaderField: "x-goog-api-key") == "k" && r.value(forHTTPHeaderField: "Authorization") == nil)
        let how = body(r)["generationConfig"] as? [String: Any]
        #expect(how?["responseModalities"] as? [String] == ["AUDIO"])
        let voice = (how?["speechConfig"] as? [String: Any])?["voiceConfig"] as? [String: Any]
        #expect(voice?["voice"] as? String == "Kore")
    }

    @Test func elevenLabsNamesTheVoiceInTheAddress() throws {
        let r = try #require(SpeechService.elevenLabs.request("Hello", model: "eleven_flash_v2_5", voice: "a/b", rate: 1, key: "k"))
        #expect(r.url?.absoluteString == "https://api.elevenlabs.io/v1/text-to-speech/a%2Fb/stream?output_format=pcm_24000")
        #expect(r.value(forHTTPHeaderField: "xi-api-key") == "k")
        #expect((body(r)["voice_settings"] as? [String: Any])?["speed"] as? Double == 1.2)  // the most it takes
    }

    @Test func listsAreReadInEveryShape() {
        #expect(SpeechService.models(in: Data(#"[{"model_id":"a","can_do_text_to_speech":true},{"model_id":"b","can_do_text_to_speech":false}]"#.utf8)) == ["a"])
        #expect(SpeechService.models(in: Data(#"{"data":[{"id":"gpt-6"},{"id":"kokoro"}]}"#.utf8)) == ["kokoro"])
        #expect(SpeechService.models(in: Data(#"{"data":[{"id":"mine"}]}"#.utf8)) == ["mine"])
        #expect(SpeechService.voices(in: Data(#"{"voices":["af_bella"]}"#.utf8)) == [SpeechService.Voice("af_bella")])
        #expect(SpeechService.voices(in: Data(#"{"voices":[{"voice_id":"x1","name":"George"}]}"#.utf8)) == [SpeechService.Voice("x1", "George")])
        #expect(SpeechService.voices(in: Data("no".utf8)) == nil)
    }

    @Test func aProviderAddedByTheUserCanSpeak() {
        var setup = ModelSetup()
        setup.providers = [CustomProvider(id: "k1", name: "Kokoro", url: "http://127.0.0.1:8880/v1"),
                           CustomProvider(id: "r1", name: "Realtime", url: "https://rt.example.com/v1", realtime: true)]
        let all = SpeechService.all(setup)
        #expect(all.map(\.id) == ["mac", "k1", "gemini", "elevenlabs", "openai"])
        #expect(all[1].isLocal && !all[1].needsKey)
        #expect(all[2].url == "https://generativelanguage.googleapis.com/v1beta")
        #expect(all[4].url == "https://api.openai.com/v1")
    }

    @Test func googlesEventsBecomeSound() {
        let sound = Data([1, 2, 3, 4])
        let event = #"data: {"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"audio/L16","data":"\#(sound.base64EncodedString())"}}]}}]}"#
        let bytes = Data((event + "\r\n\r\n" + event).utf8)
        var e = GoogleSpeechEvents()
        var out = e.push(bytes.prefix(40))
        #expect(out.isEmpty)
        out.append(e.push(Data(bytes.dropFirst(40))))
        #expect(out == sound)
        out.append(e.finish())
        #expect(out == sound + sound)
    }

    @Test func rawSamplesPassAndAWavLosesItsHeader() throws {
        let samples = Data([1, 0, 2, 0, 3, 0, 4, 0])
        var raw = SpeechAudio()
        #expect(try raw.push(samples) == samples)
        var wav = SpeechAudio()
        let file = Self.wav(samples, rate: 24_000)
        var out = try wav.push(Data(file.prefix(20)))
        #expect(out.isEmpty)
        out.append(try wav.push(Data(file.dropFirst(20))))
        #expect(out == samples)
    }

    @Test func anotherRateIsBroughtTo24kHz() throws {
        var a = SpeechAudio()
        let second = Data(count: 48_000 * 2)
        let file = Self.wav(second, rate: 48_000)
        var n = 0
        for i in stride(from: 0, to: file.count, by: 1_001) { n += try a.push(Data(file[i..<min(i + 1_001, file.count)])).count }
        #expect(abs(n / 2 - 24_000) <= 2)
    }

    @Test func whatIsNotSamplesIsNeverPlayed() {
        for start in ["ID3\u{4}", "{\"error\"", "OggS", "<!DOCTYPE"] {
            var a = SpeechAudio()
            #expect(throws: SpeechAudio.Problem.notAudio) { try a.push(Data(start.utf8)) }
        }
    }

    static func wav(_ samples: Data, rate: Int) -> Data {
        func le(_ v: Int, _ n: Int) -> Data { Data((0..<n).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        var d = Data("RIFF".utf8) + le(36 + samples.count, 4) + Data("WAVEfmt ".utf8)
        d += le(16, 4) + le(1, 2) + le(1, 2) + le(rate, 4) + le(rate * 2, 4) + le(2, 2) + le(16, 2)
        d += Data("data".utf8) + le(samples.count, 4) + samples
        return d
    }

    @Test func onlyTheWordsAreSpoken() {
        #expect(SpokenText.plain("**Done.** See [the page](https://a.com/x) or `ls`.") == "Done. See the page or ls.")
        #expect(SpokenText.plain("- one\n- two") == "one\ntwo")
        #expect(SpokenText.plain("Open https://www.example.com/a/b?c=1 now") == "Open example.com now")
    }

    @Test func theShortcutMayBeTurnedOffAndNeverTakesAnother() throws {
        let s = CompanionSettings()
        #expect(s.speak?.display == "⌃⌘H")
        #expect(ShortcutRules.conflict(s.speak!, others: [s.talk, s.open!, s.live!, s.mute!, s.approve!, s.fresh!, s.part!]) == nil)
        let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":false}"#.utf8))
        #expect(old.speak == .defaultSpeak)
        var off = CompanionSettings()
        off.speak = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)) == off)
        var clash = CompanionSettings()
        clash.part = .defaultSpeak
        let read = try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(clash))
        #expect(read.part == .defaultSpeak && read.speak == nil)
    }

    @Test func theShortcutThatStopsAReplyIsItsOwnAndSavedSettingsGetIt() throws {
        let s = CompanionSettings()
        #expect(s.hush?.display == "⌃⌘.")
        #expect(ShortcutRules.conflict(s.hush!, others: [s.talk, s.open!, s.live!, s.mute!, s.approve!, s.fresh!, s.part!, s.speak!]) == nil)
        let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":false}"#.utf8))
        #expect(old.hush == .defaultHush)
        var off = CompanionSettings()
        off.hush = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)) == off)
    }
}
