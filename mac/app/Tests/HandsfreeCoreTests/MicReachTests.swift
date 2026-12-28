import Foundation
import Testing
@testable import HandsfreeCore

@Suite struct MicReachTests {
    func level(on: Bool = true, _ level: Double = 0.02, voice: Bool = true, heard: String = "", detector: Bool = true, note: String = "") -> MicLevel {
        MicLevel(on: on, level: level, needed: 0.01, voice: voice, heard: heard, detector: detector, mode: "named", note: note)
    }

    @Test func theCheckSaysWhatLiveWouldHear() {
        #expect(level(heard: "yes").says == "Live hears you.")
        #expect(level(heard: "name").says.contains("Handsfree"))
        #expect(level().says.contains("too quiet"))
        #expect(level(voice: false).says.hasPrefix("Speak"))
        #expect(level(on: false, note: "Turn off Live first").says == "Turn off Live first")
        #expect(level(detector: false).aside?.contains("loudness alone") == true && level().aside == nil)
    }

    @Test func theMeterIsEmptyInSilenceAndFullAtFullScale() {
        #expect(level(0).meter == 0 && level(0.001).meter < 0.001 && level(1).meter == 1)
        #expect(level(0.01).meter > level(0.005).meter)
    }

    @Test func speechSentAwayIsSaidToStayNear() {
        for r in MicReach.allCases { #expect(r.note(hearsHere: false).contains("only a voice near")) }
        #expect(MicReach.far.note(hearsHere: true).contains("Handsfree"))
    }

    @Test func theChoiceIsKeptAndReachesTheEngine() throws {
        var s = ModelSetup()
        #expect(s.environment(plannerSpec: "fake:demo")[MicReach.environmentKey] == "normal")
        s.reach = .far
        #expect(s.environment(plannerSpec: "fake:demo")[MicReach.environmentKey] == "far")
        #expect(try JSONDecoder().decode(ModelSetup.self, from: JSONEncoder().encode(s)).reach == .far)
        #expect(try JSONDecoder().decode(ModelSetup.self, from: Data("{}".utf8)).reach == .normal)
    }
}
