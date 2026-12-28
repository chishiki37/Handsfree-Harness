import CoreGraphics
import Foundation
import Testing

@testable import HandsfreeClient
import HandsfreeCore

/// Pressing ⌃⌘Return to approve must not read as the user taking over: that
/// would cancel the task being approved. No event is posted.
@Suite(.serialized) struct ApproveTakeoverTests {
    func flags(_ f: CGEventFlags, _ t: Double) -> ObservedInput {
        ObservedInput(kind: .flagsChanged, time: t, flags: f.rawValue)
    }

    @Test func theApproveKeysAreNoTakeoverWhileAConfirmationShows() {
        UserInputTap.approveShortcut = .firstApprove
        let tap = UserInputTap(clock: SessionClock())
        var showing = true
        tap.agentBusy = { true }
        tap.confirmOpen = { showing }
        #expect(tap.handle(flags(.maskControl, 1)) == .ignore)
        #expect(tap.handle(flags([.maskControl, .maskCommand], 1.1)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 36, time: 1.2)) == .ignore)
        showing = false  // approved: the keys come up a moment later
        #expect(tap.handle(flags(.maskCommand, 1.3)) == .ignore)
        #expect(tap.handle(flags([], 1.4)) == .ignore)
        // Later the same keys are the user's own again.
        #expect(tap.handle(flags(.maskCommand, 9)) == .interrupt)
    }

    @Test func anyOtherKeyOrAClickStillTakesOver() {
        UserInputTap.approveShortcut = .firstApprove
        let tap = UserInputTap(clock: SessionClock())
        tap.agentBusy = { true }
        tap.confirmOpen = { true }
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 0, time: 1)) == .interrupt)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 36, time: 1.1)) == .interrupt)  // Return alone
        #expect(tap.handle(ObservedInput(kind: .mouseDown, time: 1.2, x: 5, y: 5)) == .interrupt)
        #expect(tap.handle(flags(.maskAlternate, 1.3)) == .interrupt)
    }

    @Test func returnAloneApprovesAndNothingElse() {
        UserInputTap.approveShortcut = .defaultApprove
        defer { UserInputTap.approveShortcut = .defaultApprove }
        let tap = UserInputTap(clock: SessionClock())
        tap.agentBusy = { true }
        tap.confirmOpen = { true }
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 36, time: 1)) == .ignore)
        #expect(tap.handle(ObservedInput(kind: .keyDown, keyCode: 0, time: 1.1)) == .interrupt)
    }
}
