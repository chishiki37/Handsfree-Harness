import Foundation
import Testing
@testable import HandsfreeCore

/// What is kept of a job the user shows by doing it once.
struct DemonstrationTests {
    @Test func aFieldSaysWhatWasTypedNotTheKeys() {
        #expect(Demonstration.edit(from: "", to: "Sam") == .init(value: "Sam", added: false))
        #expect(Demonstration.edit(from: "Hello", to: "Hello Sam") == .init(value: " Sam", added: true))
        #expect(Demonstration.edit(from: "Best, Ana", to: "Hi! Best, Ana") == .init(value: "Hi! ", added: true))
        #expect(Demonstration.edit(from: "Monday", to: "Tuesday") == .init(value: "Tuesday", added: false))
        #expect(Demonstration.edit(from: "aa", to: "aaa") == .init(value: "a", added: true))
        #expect(Demonstration.edit(from: "Sam", to: "Sam") == nil)
        #expect(Demonstration.edit(from: "Sam", to: "") == .init(value: "", added: false))
    }

    @Test func onlyReturnAndShortcutsAreStepsOfTheirOwn() {
        func use(_ combo: String, own: Set<Shortcut> = []) -> Demonstration.KeyUse {
            let s = Shortcut(combo)!
            return Demonstration.use(keyCode: s.keyCode, modifiers: s.modifiers, own: own)
        }
        #expect(use("return") == .step("return") && use("shift+return") == .typing)
        #expect(use("cmd+n") == .step("cmd+n") && use("cmd+shift+d") == .step("shift+cmd+d"))
        #expect(use("h") == .typing && use("shift+h") == .typing && use("delete") == .typing)
        #expect(use("cmd+v") == .typing && use("cmd+c") == .typing)
        #expect(use("tab") == .leaves && use("escape") == .nothing && use("down") == .nothing)
        #expect(use("cmd+tab") == .nothing && use("cmd+space") == .nothing)
        #expect(use("cmd+control+l", own: [.defaultLive]) == .nothing)
    }

    @Test func terminalsAndPasswordManagersAreNotSeen() {
        for id in ["com.apple.Terminal", "com.googlecode.iterm2", "com.1password.1password", "com.apple.Passwords", "dev.warp.Warp-Stable"] {
            #expect(Demonstration.isClosed(bundleID: id), "\(id)")
        }
        for id in ["com.apple.mail", "com.microsoft.teams2", "com.apple.Safari", "", nil] {
            #expect(!Demonstration.isClosed(bundleID: id))
        }
    }

    @Test func aControlWithoutANameIsKnownByWhatStandsBesideIt() {
        let button = CGRect(x: 200, y: 100, width: 20, height: 20)
        let texts = [("Total", CGRect(x: 100, y: 300, width: 60, height: 16)), ("Amount", CGRect(x: 120, y: 102, width: 60, height: 16)),
                     ("Receipts", CGRect(x: 190, y: 60, width: 60, height: 16))].map { (text: $0.0, frame: $0.1) }
        #expect(Demonstration.beside(button, texts) == "Amount")
        #expect(Demonstration.beside(button, [texts[2]]) == "Receipts")
        #expect(Demonstration.beside(button, [texts[0]]) == nil)
        #expect(Demonstration.role("AXTextField") == "textfield" && Demonstration.line(" a \n  b ") == "a b")
    }
}
