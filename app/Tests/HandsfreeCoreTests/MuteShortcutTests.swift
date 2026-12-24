import Foundation
import Testing
@testable import HandsfreeCore

@Suite struct MuteShortcutTests {
    @Test func liveAndMuteHaveTheirOwnKeysAndMayBeTurnedOff() throws {
        let s = CompanionSettings()
        #expect(s.live?.display == "⌃⌘L" && s.mute?.display == "⌃⌘M")
        #expect(ShortcutRules.conflict(s.live!, others: [s.talk, s.open!, s.mute!]) == nil)
        #expect(ShortcutRules.conflict(s.mute!, others: [s.talk, s.open!, s.live!]) == nil)
        // Saved before these shortcuts existed: the defaults. Removed: stays removed.
        let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":false}"#.utf8))
        #expect(old.live == .defaultLive && old.mute == .defaultMute)
        var off = CompanionSettings()
        off.live = nil
        off.mute = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)) == off)
        // One already used for something else gives way.
        var clash = CompanionSettings()
        clash.open = .defaultMute
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(clash)).mute == nil)
    }
}
