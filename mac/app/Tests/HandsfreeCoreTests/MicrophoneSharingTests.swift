import Testing
@testable import HandsfreeCore

private extension MicrophoneSharing {
    /// Each check in turn: must it be opened again?
    mutating func checks(_ n: Int = 1, wanted: Bool = true, others: [String] = []) -> [Bool] {
        var out: [Bool] = []
        for _ in 0..<n { out.append(check(wanted: wanted, others: others)) }
        return out
    }
}

@Suite struct MicrophoneSharingTests {
    @Test func aCallGetsTheMicrophoneAtOnceAndEchoCancellationComesBackLater() {
        var s = MicrophoneSharing()
        s.begin(wanted: true, others: [])
        #expect(s.cancelsEcho)
        let quiet = s.checks(), call = s.checks(2, others: ["us.zoom.xos"])
        #expect(quiet == [false] && call == [true, false])
        #expect(!s.cancelsEcho)
        let few = MicrophoneSharing.freeChecks - 1
        let pause = s.checks(few), back = s.checks(others: ["us.zoom.xos"])
        #expect(!pause.contains(true) && back == [false])
        let after = s.checks(few), over = s.checks()  // counted from the start again
        #expect(!after.contains(true) && over == [true])
        #expect(s.cancelsEcho)
    }

    @Test func startingDuringACallNeverTakesTheMicrophone() {
        var s = MicrophoneSharing()
        s.begin(wanted: true, others: ["com.microsoft.teams2.modulehost"])
        #expect(!s.cancelsEcho)
    }

    @Test func siriAlwaysListeningIsNotACall() {
        #expect(!MicrophoneSharing.inUse(by: ["com.apple.CoreSpeech", "corespeechd"]))
        #expect(MicrophoneSharing.inUse(by: ["corespeechd", "com.google.Chrome.helper"]))
        #expect(MicrophoneSharing.inUse(by: ["com.apple.FaceTime"]))
    }

    @Test func turnedOffItStaysOffAndTurningItOffActsAtOnce() {
        var s = MicrophoneSharing()
        s.begin(wanted: false, others: [])
        let off = s.checks(20, wanted: false)
        #expect(!off.contains(true))
        s.begin(wanted: true, others: [])
        let turnedOff = s.checks(wanted: false)
        #expect(turnedOff == [true])
        #expect(!s.cancelsEcho)
    }
}
