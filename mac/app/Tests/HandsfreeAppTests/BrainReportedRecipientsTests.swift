import Foundation
import Testing
@testable import HandsfreeApp
@testable import HandsfreeClient
@testable import HandsfreeCore

/// Public #1250: a brain started by hand with a hosted planner and an OpenAI
/// key in its shell uses OpenAI for the safety check and speech-to-text. The
/// app names what the brain reports in `session.created`, and closes the
/// session before sending anything to a company the user has not accepted.
@MainActor
struct BrainReportedRecipientsTests {
    /// The app on `provider`/`model`, with consent for exactly what its own
    /// settings name, and a session that reports `created`.
    func connected(_ created: SessionCreated, provider: String = "Local", model: String = "qwen2.5vl:7b")
        -> (AppState, ClientSession, () -> Int) {
        let state = onboardingState()
        state.provider = provider
        state.model = model
        state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
        #expect(state.disclosureAccepted)
        var disclosed = 0
        state.showDisclosure = { disclosed += 1 }
        state.pendingText = ["open Notes"]
        let s = ClientSession(config: SessionConfig())
        state.session = s
        state.status = .connecting
        state.wire(s)
        s.events.connected(created)
        return (state, s, { disclosed })
    }

    @Test func aBrainUsingOpenAIClosesAndAsks() {
        let (state, _, disclosed) = connected(SessionCreated(
            session: "s-hand", provider: "ollama:qwen2.5vl:7b", decider: "openai:gpt-6-luna",
            stt: "openai:gpt-4o-mini-transcribe", voice_local: false))
        #expect(state.recipients(includeLive: false) == ["OpenAI"])
        #expect(state.disclosureText.contains("OpenAI"))
        #expect(!state.disclosureAccepted && state.needsDisclosure && disclosed() == 1)
        #expect(state.session == nil && state.status == .off)
        #expect(state.pendingText == ["open Notes"])  // not sent; waits for the answer

        // Accepting asks the brain again; this time OpenAI is accepted.
        state.consent.accept(state.shownRecipients)
        #expect(state.consent.covers(["OpenAI"]))
    }

    @Test func speechToTextAloneIsNamed() {
        let (state, _, _) = connected(SessionCreated(
            session: "s-stt", provider: "ollama:qwen2.5vl:7b", decider: "local",
            stt: "openai:gpt-4o-mini-transcribe", voice_local: false))
        #expect(state.recipients(includeLive: false) == ["OpenAI"])
        #expect(state.session == nil)
    }

    /// The default setup: OpenRouter with its key saved, no OpenAI key, voice
    /// not on this Mac. The brain the app starts turns the checker and
    /// speech-to-text it has no key for off (serve_notes), so it reports
    /// nothing the consent does not already cover.
    @Test func theDefaultSetupConnectsWithoutAskingAgain() {
        let (state, s, disclosed) = connected(SessionCreated(
            session: "s-app", provider: "openrouter:google/gemini-3.1-flash-lite", decider: "local",
            stt: "off", voice_local: false), provider: "OpenRouter", model: "google/gemini-3.1-flash-lite")
        #expect(state.recipients(includeLive: false) == ["OpenRouter (Google model)"])
        #expect(state.disclosureAccepted && disclosed() == 0)
        #expect(state.status == .connected && state.session === s)
    }

    /// A Whisper server on another machine is named, and gets only the voice.
    @Test func aWhisperServerElsewhereIsNamedAndGetsOnlyTheVoice() {
        let state = onboardingState()
        state.provider = "Local"
        state.voiceLocal = true
        state.speechModel = ""
        state.setup.setURL("https://gpu.example.net:8444/v1", for: .whisper)
        #expect(state.voiceTo == nil)  // not allowed: the engine refuses it, so nothing goes there
        state.setup.allowWhisper(true, at: "https://gpu.example.net:8444/v1")
        let name = "the Whisper server at gpu.example.net"
        #expect(state.recipients(includeLive: false).contains(name) && state.voiceTo == name)
        #expect(state.disclosureText.contains("your voice to \(name)"))
        #expect(!state.hearsHere)
        // Live on another server of the user's: with "Text from Listening" it gets the words, never the sound.
        state.setup.setURL("https://live.example.net/v1", for: .live)
        state.liveProvider = "local-omni:auto"
        state.setup.liveCloudVoice = true
        state.setup.hears = .text
        #expect(!state.liveHearsToo(withLive: true))
        state.setup.hears = .both
        #expect(state.liveHearsToo(withLive: true) && !state.liveHearsToo(withLive: false))
    }

    /// ... also when only the brain knows its address.
    @Test func aWhisperServerTheAppDoesNotKnowIsUnknown() {
        let (state, _, disclosed) = connected(SessionCreated(
            session: "s-far", provider: "ollama:qwen2.5vl:7b", decider: "local",
            stt: "whisper-local:whisper-large-v3-turbo", voice_local: false))
        #expect(state.recipients(includeLive: false) == ["an unknown speech-to-text service"])
        #expect(state.session == nil && disclosed() == 1)
    }

    @Test func aBrainThatStaysHereConnects() {
        let (state, s, disclosed) = connected(SessionCreated(
            session: "s-loc", provider: "ollama:qwen2.5vl:7b", decider: "local",
            stt: "openai:gpt-4o-mini-transcribe", voice_local: true))
        #expect(state.recipients(includeLive: false).isEmpty)
        #expect(state.disclosureAccepted && disclosed() == 0)
        #expect(state.status == .connected && state.session === s)
        #expect(state.pendingText.isEmpty)  // sent
    }

    @Test func anOlderBrainWithoutSpeechToTextNamesItAsUnknown() {
        let (state, _, disclosed) = connected(SessionCreated(session: "s-old", provider: "ollama:qwen2.5vl:7b", decider: "local"))
        #expect(state.recipients(includeLive: false) == ["an unknown speech-to-text service"])
        #expect(state.session == nil && disclosed() == 1)
        // With the voice on this Mac it has nothing to name.
        let (here, s, _) = connected(SessionCreated(session: "s-old2", provider: "ollama:qwen2.5vl:7b", decider: "local",
                                                     voice_local: true))
        #expect(here.status == .connected && here.session === s)
    }
}
