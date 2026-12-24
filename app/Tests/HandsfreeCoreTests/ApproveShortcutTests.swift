import Foundation
import Testing
@testable import HandsfreeCore

@Suite struct ApproveShortcutTests {
    @Test func approveHasItsOwnKeysAndMayBeTurnedOff() throws {
        let s = CompanionSettings()
        #expect(s.approve?.display == "⌃⌘Return")
        #expect(ShortcutRules.conflict(s.approve!, others: [s.talk, s.open!, s.live!, s.mute!]) == nil)
        // Saved before it existed: the default. Removed: stays removed.
        let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":false}"#.utf8))
        #expect(old.approve == .defaultApprove)
        var off = CompanionSettings()
        off.approve = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)) == off)
        // One already used for something else gives way.
        var clash = CompanionSettings()
        clash.mute = .defaultApprove
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(clash)).approve == nil)
    }
}
