import CoreGraphics
import Testing
import HandsfreeCore
@testable import HandsfreeClient

/// The user shows a job: what the bar says, and whose press is seen.
struct DemonstrationClientTests {
    func window(_ pid: Int, _ number: Int, _ r: CGRect, owner: String = "App") -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: number, kCGWindowOwnerName as String: owner, kCGWindowAlpha as String: 1.0,
         kCGWindowBounds as String: ["X": r.minX, "Y": r.minY, "Width": r.width, "Height": r.height]]
    }

    @Test func aPressBelongsToTheWindowThatTakesItAndNeverToHandsfree() {
        let all = CGRect(x: 0, y: 0, width: 1000, height: 800), bar = CGRect(x: 400, y: 40, width: 380, height: 34)
        let rows = [window(1, 11, all), window(1, 12, bar), window(3, 31, CGRect(x: 0, y: 0, width: 1000, height: 24), owner: "Window Server"), window(2, 21, all)]
        func owner(_ x: CGFloat, _ y: CGFloat, taking: [CGRect] = []) -> pid_t? {
            DemonstrationRecorder.owner(at: CGPoint(x: x, y: y), rows: rows, own: 1, clickThrough: [11], takingClicks: taking, front: 2)
        }
        #expect(owner(100, 300) == 2, "the overlay lets clicks through")
        #expect(owner(500, 50) == nil, "Handsfree's own bar")
        #expect(owner(100, 300, taking: [CGRect(x: 90, y: 290, width: 40, height: 40)]) == nil, "a part of the overlay that takes clicks")
        #expect(owner(100, 10) == 2, "the menu bar is the front app's")
    }

    @Test func theBarSaysItIsWatchingAndKeepsTheStepsUntilTheyAreSaved() {
        let m = BuddyModel()
        #expect(m.watchText == nil && m.watchLines == nil)
        m.watch = WatchState(phase: "watching", steps: 1)
        #expect(m.watchText == "Watching you: 1 step" && m.watchLines == nil)
        m.watch = WatchState(phase: "review", steps: 2, lines: ["open \"Mail\"", "click \"Send\" (button)"])
        #expect(m.watchText == "Save this job?" && m.watchLines == "1. open \"Mail\"\n2. click \"Send\" (button)")
        var said: [String] = []
        m.onWatch = { said.append($0) }
        m.onWatch?("save it")
        #expect(said == ["save it"])
    }
}
