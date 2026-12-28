import Foundation
import Testing
@testable import HandsfreeCore

@Suite struct ScreenPartTests {
    let main = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
    let side = DisplayGeometry(id: 2, x: 1440, y: -100, widthPt: 2560, heightPt: 1440, scale: 1)

    @Test func anyDirectionCountsAndAClickDoesNot() {
        #expect(ScreenPart.rect(from: CGPoint(x: 50, y: 60), to: CGPoint(x: 10, y: 20)) == CGRect(x: 10, y: 20, width: 40, height: 40))
        #expect(ScreenPart.rect(from: CGPoint(x: 50, y: 60), to: CGPoint(x: 52, y: 90)) == nil)
    }

    @Test func itsPlaceIsGivenInTheFramesPixels() {
        let m = Mapping(shotW: 1280, shotH: 800, display: main)
        #expect(ScreenPart.box(CGRect(x: 90, y: 90, width: 180, height: 90), in: m) == [80, 80, 240, 160])
        #expect(ScreenPart.box(CGRect(x: -50, y: -50, width: 5000, height: 5000), in: m) == [0, 0, 1280, 800])
        #expect(ScreenPart.box(CGRect(x: 1500, y: 10, width: 50, height: 50), in: m) == nil)  // another display
    }

    @Test func theAreaStaysOnItsDisplay() {
        let a = ScreenPart.area(CGRect(x: 1430.4, y: -150, width: 100.2, height: 100), on: side)
        #expect(a == DisplayGeometry(id: 2, x: 1440, y: -100, widthPt: 91, heightPt: 50, scale: 1))
        #expect(ScreenPart.area(CGRect(x: 10, y: 10, width: 20, height: 20), on: side) == nil)
    }

    @Test func theShortcutHasItsOwnKeysAndMayBeTurnedOff() throws {
        let s = CompanionSettings()
        #expect(s.part?.display == "⌃⌘P")
        #expect(ShortcutRules.conflict(s.part!, others: [s.talk, s.open!, s.live!, s.mute!, s.approve!, s.fresh!]) == nil)
        let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":false}"#.utf8))
        #expect(old.part == .defaultPart)
        var off = CompanionSettings()
        off.part = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)) == off)
        // A shortcut the user already gave to something else keeps its job.
        var clash = CompanionSettings()
        clash.fresh = .defaultPart
        let read = try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(clash))
        #expect(read.fresh == .defaultPart && read.part == nil)
    }
}
