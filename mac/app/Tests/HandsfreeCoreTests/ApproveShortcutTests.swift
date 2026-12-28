import Foundation
import Testing
@testable import HandsfreeCore

@Suite struct ApproveShortcutTests {
    @Test func approveHasItsOwnKeysAndMayBeTurnedOff() throws {
        let s = CompanionSettings()
        #expect(s.approve?.display == "Return")
        #expect(ShortcutRules.conflict(s.approve!, others: [s.talk, s.open!, s.live!, s.mute!], whileAsking: true) == nil)
        // Saved before it existed: the default. Removed: stays removed.
        let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":false}"#.utf8))
        #expect(old.approve == .defaultApprove)
        var off = CompanionSettings()
        off.approve = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)) == off)
        // One already used for something else gives way.
        var clash = CompanionSettings()
        clash.approve = .defaultMute
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(clash)).approve == nil)
    }

    @Test func aNewTopicHasItsOwnKeysToo() throws {
        let s = CompanionSettings()
        #expect(s.fresh?.display == "⌃⌘R")
        #expect(ShortcutRules.conflict(s.fresh!, others: [s.talk, s.open!, s.live!, s.mute!, s.approve!]) == nil)
        let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":false}"#.utf8))
        #expect(old.fresh == .defaultFresh)
        var off = CompanionSettings()
        off.fresh = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)) == off)
    }

    @Test func onlyApproveMayBeAPlainKey() {
        #expect(!ShortcutRules.allowed(.defaultApprove, others: []))
        #expect(ShortcutRules.allowed(Shortcut(keyCode: 49, modifiers: []), others: [], whileAsking: true))
        #expect(!ShortcutRules.allowed(Shortcut("k")!, others: [], whileAsking: true))
        #expect(!ShortcutRules.allowed(Shortcut("escape")!, others: [], whileAsking: true))
    }

    @Test func theOldShortcutMovesToReturnOnce() throws {
        let name = "approve-moves-\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        var s = CompanionSettings()
        s.approve = .firstApprove
        s.save(to: d)
        #expect(CompanionSettings.load(from: d, symbolicHotKeys: nil, keyboardSources: 1).settings.approve == .defaultApprove)
        s.save(to: d)  // picked again on purpose
        #expect(CompanionSettings.load(from: d, symbolicHotKeys: nil, keyboardSources: 1).settings.approve == .firstApprove)
    }
}
