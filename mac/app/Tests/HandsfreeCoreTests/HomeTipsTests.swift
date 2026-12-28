import Testing
@testable import HandsfreeCore

/// Every option on Home says what a click does now, and its shortcut when there is one.
struct HomeTipsTests {
    let tips = HomeTips(talk: "⌃Space", live: "⌃⌘L", mute: "⌃⌘M", speak: "⌃⌘H", fresh: "⌃⌘R")

    @Test func eachSaysWhatAClickDoesNow() {
        #expect(tips.liveMode(on: false, notes: false).contains("turn it on (⌃⌘L)."))
        #expect(tips.liveMode(on: true, notes: false).contains("turn it off (⌃⌘L)."))
        #expect(tips.microphone(live: true, muted: false, listening: false).contains("microphone off (⌃⌘M)."))
        #expect(tips.microphone(live: true, muted: true, listening: false).contains("microphone on (⌃⌘M)."))
        #expect(tips.captions(on: true).contains("captions off") && tips.captions(on: false).contains("reply you missed"))
        #expect(tips.voice(on: true, notes: false).contains("turn it off (⌃⌘H)."))
        #expect(tips.voice(on: false, notes: false).contains("read out loud (⌃⌘H)."))
        #expect(tips.newTopic().hasSuffix("(⌃⌘R)."))
    }

    @Test func outsideLiveTheMicrophoneTakesOneRequest() {
        #expect(tips.microphone(live: false, muted: false, listening: false).contains("hold ⌃Space"))
        #expect(tips.microphone(live: false, muted: false, listening: true).contains("send what you said"))
    }

    @Test func hidingTheBarSaysWhatElseItStops() {
        #expect(tips.bar(on: true, notes: false).contains("turns Live off"))
        #expect(!tips.bar(on: false, notes: false).contains("turns Live off"))
    }

    @Test func whileNotesAreTakenNothingHereEndsThem() {
        #expect(tips.liveMode(on: true, notes: true).contains("open Meetings"))
        #expect(tips.bar(on: true, notes: true).contains("open Meetings"))
        #expect(tips.voice(on: true, notes: true).hasPrefix("Silent"))
    }

    @Test func aShortcutThatIsNotSetIsNotNamed() {
        let none = HomeTips(talk: "⌃Space")
        for t in [none.liveMode(on: true, notes: false), none.voice(on: false, notes: false), none.newTopic()] {
            #expect(!t.contains("(") && t.hasSuffix(".") && !t.hasSuffix(".."))
        }
    }
}
