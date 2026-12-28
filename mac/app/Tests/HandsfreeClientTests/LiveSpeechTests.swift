import Foundation
import HandsfreeCore
import Testing
@testable import HandsfreeClient

/// Who speaks a reply in Live: the model, when it has a voice, else this app.
@Suite struct LiveSpeechTests {
    final class Voice: SpeechEngine {
        let name = "test"
        var spoken: [String] = []
        var stops = 0
        func speak(_ text: String) { spoken.append(text) }
        func stop() { stops += 1 }
    }

    func reply(_ text: String, final: Bool = true, role: String = "agent") -> Envelope {
        Envelope(type: EventType.liveTranscript, ts: 0, data: ["role": .string(role), "text": .string(text), "final": .bool(final)])
    }

    func live(_ provider: String) -> (ClientSession, Voice) {
        let s = ClientSession(config: SessionConfig())
        let v = Voice()
        s.speaker = v
        s.handle(Envelope(type: EventType.liveState, ts: 0, data: ["on": true, "provider": .string(provider)]))
        return (s, v)
    }

    @MainActor @Test func aModelThatOnlyWritesIsReadOut() {
        let (s, v) = live("local-omni:some-model")
        s.handle(reply("It is", final: false))
        #expect(v.spoken.isEmpty)
        s.handle(reply("It is **noon**."))
        #expect(v.spoken == ["It is noon."])
        // The same words through its say tool are not said twice, until the next request.
        s.handle(Envelope(type: EventType.say, ts: 0, data: ["text": "It is noon."]))
        #expect(v.spoken.count == 1)
        s.handle(reply("and now?", role: "user"))
        s.handle(reply("It is noon."))
        #expect(v.spoken.count == 2)
    }

    @MainActor @Test func talkingOverItStopsIt() {
        let (s, v) = live("local-omni:some-model")
        s.handle(Envelope(type: EventType.liveActivity, ts: 0, data: ["who": "user", "active": true]))
        #expect(v.stops == 1)
    }

    @MainActor @Test func itIsSilentWhileAMeetingIsWrittenDown() {
        let (s, v) = live("local-omni:some-model")
        s.handle(Envelope(type: EventType.meetingState, ts: 0, data: ["phase": "recording"]))
        s.handle(reply("Ana said so."))
        #expect(v.spoken.isEmpty)
        s.handle(Envelope(type: EventType.meetingState, ts: 0, data: ["phase": "off"]))
        s.handle(reply("Notes are saved."))
        #expect(v.spoken == ["Notes are saved."])
    }
}
