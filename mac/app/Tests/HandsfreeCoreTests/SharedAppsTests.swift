import Foundation
import Testing
@testable import HandsfreeCore

/// Private mode's list of shared apps, and which process each means. Made-up
/// apps, windows and processes only.
@Suite struct SharedAppsTests {
    // MARK: The list

    @Test func keepsEachAppOnceInTheOrderPicked() {
        #expect(SharedApps.clean([" Safari ", "Notes", "safari", "", "  "]) == ["Safari", "Notes"])
        #expect(SharedApps.clean((0..<30).map { "App \($0)" }).count == SharedApps.limit)
        #expect(SharedApps.toggle("Notes", in: ["Safari"]) == ["Safari", "Notes"])
        #expect(SharedApps.toggle("safari", in: ["Safari", "Notes"]) == ["Notes"])
        #expect(SharedApps.toggle("Notes", in: ["Notes"]).isEmpty)
    }

    @Test func readsTheOneAppOlderVersionsSaved() {
        #expect(SharedApps.stored(nil, legacy: "Safari") == ["Safari"])
        #expect(SharedApps.stored(nil, legacy: "").isEmpty && SharedApps.stored(nil, legacy: nil).isEmpty)
        // An empty list was saved on purpose: the old app does not come back.
        #expect(SharedApps.stored([], legacy: "Safari").isEmpty)
        #expect(SharedApps.stored(["Notes", "Mail"], legacy: "Safari") == ["Notes", "Mail"])
    }

    @Test func saysThemInWords() {
        #expect(SharedApps.phrase([]) == nil && SharedApps.short([]) == nil)
        #expect(SharedApps.phrase(["Safari"]) == "Safari")
        #expect(SharedApps.phrase(["Safari", "Notes"]) == "Safari and Notes")
        #expect(SharedApps.phrase(["Safari", "Notes", "Mail"]) == "Safari, Notes and Mail")
        #expect(SharedApps.short(["Safari", "Notes"]) == "Safari and Notes")
        #expect(SharedApps.short(["Safari", "Notes", "Mail"]) == "3 apps")
        #expect(SharedApps.listed(running: ["Mail", "Safari"], picked: ["Notes", "safari"]) == ["Notes", "Mail", "Safari"])
    }

    // MARK: No app picked is not the whole screen

    @Test func anEmptyListNeverMeansAnyApp() {
        for picked in [nil, ""] as [String?] {
            #expect(CaptureMode.app.sharedOnly && CaptureMode.app.guardsFrames(targetApp: picked))
            #expect(CaptureMode.app.restrictsClicks(targetApp: picked))
        }
        #expect(CaptureSource.choose(mode: .app, targetApp: nil, appCapturable: true) == .refuse)
        #expect(CaptureSource.choose(mode: .app, targetApp: nil, appCapturable: false) == .refuse)
        // Only the screen mode, picked by name, is unrestricted.
        #expect(!CaptureMode.screen.sharedOnly)
        #expect(CaptureMode.allCases.filter { !$0.sharedOnly } == [.screen])
        #expect(Disclosure.indicator(capture: .app, targetApp: SharedApps.phrase([]), recipients: ["OpenAI"]).contains("pick an app"))
        #expect(Disclosure.menuBarTitle(capture: .app, targetApp: SharedApps.short([]), recipients: ["OpenAI"]) == "Private: no app picked")
    }

    // MARK: Which process a name means

    typealias R = SharedApps.Running

    @Test func theBundleIDItWasPickedWithDecides() {
        let running = [R(pid: 5, name: "Notes", bundle: "example.impostor"), R(pid: 6, name: "Notes", bundle: "example.notes")]
        #expect(SharedApps.match("Notes", bundle: "example.notes", running: running) == 6)
        // The picked app quit; only another app of the same name runs.
        #expect(SharedApps.match("Notes", bundle: "example.notes", running: [running[0]]) == nil)
        // Back again under a new pid: found, and bound from scratch by the capture.
        #expect(SharedApps.match("Notes", bundle: "example.notes", running: [running[0], R(pid: 9, name: "Notes", bundle: "Example.Notes")]) == 9)
    }

    @Test func twoAppsOfOneNameAreNoAnswer() {
        #expect(SharedApps.match("Notes", bundle: nil, running: [R(pid: 5, name: "Notes", bundle: "a"), R(pid: 6, name: "Notes", bundle: "b")]) == nil)
        #expect(SharedApps.match("Notes", bundle: nil, running: [R(pid: 5, name: "Notes", bundle: nil), R(pid: 6, name: "Notes", bundle: nil)]) == nil)
        #expect(SharedApps.match("Notes", bundle: nil, running: [R(pid: 5, name: "Notes", bundle: "a"), R(pid: 6, name: "Notes", bundle: "a")]) == 5)
        // A helper without a Dock icon does not make the app ambiguous.
        #expect(SharedApps.match("Notes", bundle: nil, running: [R(pid: 5, name: "Notes", bundle: "x", regular: false), R(pid: 6, name: "Notes", bundle: "a")]) == 6)
        #expect(SharedApps.match("Notes", bundle: nil, running: [R(pid: 5, name: "Notes 2", bundle: "a")]) == nil)
        #expect(SharedApps.match("Notes", bundle: nil, running: []) == nil)
    }

    // MARK: Where input goes

    @Test func neverGuessesBetweenSharedApps() {
        #expect(SharedApps.active([1, 2], wanted: [2, 1]) == 2)
        #expect(SharedApps.active([1, 2], wanted: [9, 1]) == 1)  // 9 is not shared
        #expect(SharedApps.active([1, 2], wanted: [9, nil]) == nil)
        #expect(SharedApps.active([1], wanted: [9]) == 1)  // one app: posted to its own process
        #expect(SharedApps.active([], wanted: [9]) == nil)
    }

    /// Front to back: another app's panel, shared app 2, shared app 1.
    let stack = [StackedWindow(x: 20, y: 20, w: 20, h: 20, isTarget: false, owner: "Fixture Bank", pid: 9),
                 StackedWindow(x: 0, y: 0, w: 50, h: 50, isTarget: true, pid: 2),
                 StackedWindow(x: 0, y: 0, w: 100, h: 100, isTarget: true, pid: 1)]

    @Test func overlappingWindows() {
        // Posted to a process: the shared window that shows there, never the panel's app.
        #expect(SharedApps.owner(atX: 10, y: 10, stack: stack) == 2)
        #expect(SharedApps.owner(atX: 25, y: 25, stack: stack) == 2)
        #expect(SharedApps.owner(atX: 80, y: 80, stack: stack) == 1)
        #expect(SharedApps.owner(atX: 200, y: 200, stack: stack) == nil)
        // A real click goes to what is on top: refused over the panel.
        func refused(_ x: Double, _ y: Double, _ s: [StackedWindow]) -> Bool {
            CaptureSource.offTarget([OSEvent(.mouseDown, x: x, y: y)], stack: s, pointer: (0, 0)) != nil
        }
        #expect(!refused(10, 10, stack) && refused(25, 25, stack) && !refused(80, 80, stack) && refused(200, 200, stack))
        // An element of app 1 may not be clicked where app 2 covers it.
        let one = SharedApps.narrowed(stack, to: 1)
        #expect(refused(10, 10, one) && !refused(80, 80, one))
        #expect(SharedApps.narrowed(stack, to: 9).allSatisfy { !$0.isTarget })  // not shared: never a target
    }

    @Test func aPressBringsItsAppForward() {
        let click = [OSEvent(.mouseMove, x: 10, y: 10), OSEvent(.mouseDown, x: 10, y: 10), OSEvent(.mouseUp, x: 10, y: 10)]
        #expect(SharedApps.pressed(click, stack: stack, pointer: (80, 80)) == 2)
        #expect(SharedApps.pressed([OSEvent(.mouseDown)], stack: stack, pointer: (80, 80)) == 1)
        #expect(SharedApps.pressed([OSEvent(.scroll, x: 10, y: 10, dy: 3)], stack: stack, pointer: (80, 80)) == nil)
    }

    // MARK: The wire

    @Test func theEngineIsToldEveryAppOnlyWhenThereAreSeveral() throws {
        func keys(_ apps: [String]) throws -> [String: Any] {
            let c = SessionCreate(displays: [], mode: .drive, inputBackend: "cgevent", targetApps: apps, capture: .app)
            return try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
        }
        let two = try keys(["Fixture One", "Fixture Two"])
        #expect(two["target_app"] as? String == "Fixture One" && two["target_apps"] as? [String] == ["Fixture One", "Fixture Two"])
        let one = try keys(["Fixture One"])
        #expect(one["target_app"] as? String == "Fixture One" && one["target_apps"] == nil)
        let none = try keys([])
        #expect(none["target_app"] == nil && none["target_apps"] == nil && none["capture"] as? String == "app")
    }
}
