import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Testing
@testable import HandsfreeClient
@testable import HandsfreeCore

/// Private mode with several apps, one, or none: capture and input stay in
/// the shared processes. Made-up pids, windows and pictures; input goes to a
/// recorder, never to macOS. No permission, app or screen is used, so what
/// ScreenCaptureKit and macOS do with real windows is not covered here.
@Suite struct SharedAppsIsolationTests {
    typealias Win = (x: Double, y: Double, w: Double, h: Double)
    static let one = ProcessIdentity(pid: 101, startSec: 1, startUsec: 0)
    static let two = ProcessIdentity(pid: 102, startSec: 1, startUsec: 0)
    static let bank: pid_t = 900  // never shared
    static let map = Mapping(shotW: 160, shotH: 120, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 160, heightPt: 120, scale: 1))

    // MARK: Input

    /// The state of a pretend Mac.
    final class World: @unchecked Sendable {
        var front: pid_t? = 101
        var bound: [ProcessIdentity]? = [SharedAppsIsolationTests.one, SharedAppsIsolationTests.two]
        var alive: Set<pid_t> = [101, 102]
        /// Front to back. One: left half. Two: right half. Bank: a panel over both.
        var windows: [(pid: pid_t, rect: Win)] = [(900, (70, 50, 20, 20)), (101, (0, 0, 80, 120)), (102, (80, 0, 80, 120))]
    }

    func drive(_ apps: [String] = ["Fixture One", "Fixture Two"], sharedOnly: Bool = true) -> (Executor, RecordingPoster, World) {
        let poster = RecordingPoster(), world = World()
        let e = Executor(mode: .drive, poster: poster)
        e.targetApps = apps
        e.sharedOnly = sharedOnly
        e.frontmostWait = 0
        e.bindWait = 0
        e.frontmostPID = { world.front }
        e.boundTargets = { world.bound }
        e.targetAlive = { world.alive.contains($0.pid) }
        e.pointerLocation = { (10, 10) }
        e.windowStack = { [unowned e] in
            let shared = Set(e.sharedPIDs())
            guard !shared.isEmpty else { return nil }
            return world.windows.map {
                StackedWindow(x: $0.rect.x, y: $0.rect.y, w: $0.rect.w, h: $0.rect.h, isTarget: shared.contains($0.pid), pid: $0.pid)
            }
        }
        return (e, poster, world)
    }

    func click(_ x: Int, _ y: Int) -> Command { .click(x: x, y: y, button: .left, count: 1) }
    func keyed(_ p: RecordingPoster) -> Set<PostTarget> {
        Set(p.log.filter { [.keyDown, .keyUp, .unicode].contains($0.0.kind) }.map(\.1))
    }

    @Test func clicksLandInSharedWindowsOnly() {
        let (e, poster, _) = drive()
        #expect(e.execute(click(10, 10), mapping: Self.map).ok && e.execute(click(150, 100), mapping: Self.map).ok)
        poster.clear()
        let over = e.execute(click(75, 60), mapping: Self.map)  // the other app's panel lies over both
        #expect(!over.ok && over.error == "off_target_window: blocked by another app's window")
        #expect(!e.execute(.scroll(x: 75, y: 60, dx: 0, dy: 3), mapping: Self.map).ok)
        #expect(poster.log.isEmpty)
    }

    @Test func aWindowThatComesUpBetweenTwoClicksStopsTheSecond() {
        let (e, poster, world) = drive()
        var asked = 0
        let real = e.windowStack
        e.windowStack = {
            asked += 1
            if asked == 3 { world.windows.insert((Self.bank, (0, 0, 160, 120)), at: 0) }
            return real()
        }
        let out = e.execute(.click(x: 10, y: 10, button: .left, count: 2), mapping: Self.map)
        #expect(!out.ok && out.error == "off_target_window: blocked by another app's window")
        #expect(poster.log.filter { $0.0.kind == .mouseDown }.count == 1 && e.held.isEmpty)
    }

    @Test func keysGoToTheSharedAppInFrontByItsProcess() {
        let (e, poster, world) = drive()
        #expect(e.execute(.type(text: "a"), mapping: nil).ok)
        #expect(keyed(poster) == [.process(101)])
        poster.clear()
        world.front = 102
        #expect(e.execute(.press(keys: ["return"]), mapping: nil).ok)
        #expect(keyed(poster) == [.process(102)])
    }

    @Test(arguments: [900, nil] as [pid_t?])
    func noKeysWhileAnotherOrNoAppIsInFront(front: pid_t?) {
        let (e, poster, world) = drive()
        world.front = front
        for c in [Command.type(text: "secret"), .press(keys: ["cmd", "v"]), .press(keys: ["return"])] {
            #expect(!e.execute(c, mapping: nil).ok)
        }
        #expect(poster.log.isEmpty && e.postedCount == 0)
    }

    @Test func aFocusChangeStopsTheRestOfTheText() {
        for next in [102, 900] as [pid_t] {  // another shared app is a change too
            let (e, poster, world) = drive()
            var checks = 0
            e.frontmostPID = { checks += 1; return checks <= 3 ? 101 : next }
            let long = String(repeating: "abcdefghij", count: 40)
            let out = e.execute(.type(text: long), mapping: nil)
            #expect(!out.ok && out.error == Executor.targetChanged)
            #expect(keyed(poster) == [.process(101)] && world.bound?.count == 2)
            #expect(poster.log.compactMap(\.0.text).joined().count < long.count)
        }
    }

    @Test func aHeldKeyNeverCarriesOverToAnotherSharedApp() {
        let (e, poster, world) = drive()
        #expect(e.execute(.hold(key: "shift"), mapping: nil).ok)
        world.front = 102
        #expect(!e.execute(.press(keys: ["a"]), mapping: nil).ok)
        #expect(keyed(poster) == [.process(101)] && e.held.isEmpty)  // let go where it went down
    }

    @Test func keysAfterAClickWaitForThatApp() {
        let (e, poster, world) = drive()
        #expect(e.execute(click(150, 100), mapping: Self.map).ok)  // Two, still behind
        poster.clear()
        #expect(!e.execute(.type(text: "a"), mapping: nil).ok && poster.log.isEmpty)  // never into One instead
        world.front = 102
        #expect(e.execute(.type(text: "a"), mapping: nil).ok && keyed(poster) == [.process(102)])
    }

    // MARK: Exit, relaunch, a pid used again

    @Test func anAppThatQuitGetsNothingAndTheOtherGoesOn() {
        let (e, poster, world) = drive()
        world.alive = [102]  // One quit; its pid may belong to anyone now
        #expect(!e.execute(click(10, 10), mapping: Self.map).ok)
        #expect(!e.execute(.type(text: "x"), mapping: nil).ok)  // pid 101 is "in front"
        #expect(poster.log.isEmpty)
        world.front = 102
        #expect(e.execute(click(150, 100), mapping: Self.map).ok && e.execute(.type(text: "x"), mapping: nil).ok)
        #expect(keyed(poster) == [.process(102)])
    }

    @Test func aRelaunchedAppGetsNothingUntilCaptureVerifiedIt() {
        let (e, poster, world) = drive()
        world.alive = [102, 201]
        world.front = 201  // One again, as a new process
        world.windows = [(201, (0, 0, 80, 120)), (102, (80, 0, 80, 120))]
        #expect(!e.execute(click(10, 10), mapping: Self.map).ok && !e.execute(.type(text: "x"), mapping: nil).ok)
        #expect(poster.log.isEmpty)
        world.bound = [ProcessIdentity(pid: 201, startSec: 9, startUsec: 0), Self.two]
        #expect(e.execute(click(10, 10), mapping: Self.map).ok && e.execute(.type(text: "x"), mapping: nil).ok)
        #expect(keyed(poster) == [.process(201)])
    }

    // MARK: No app, and deselection

    @Test(arguments: [true, false])
    func withNoSharedAppNothingIsSentAnywhere(picked: Bool) {
        // Nothing picked, or picked and nothing verified: never "any app".
        for bound in [[], nil] as [[ProcessIdentity]?] {
            let (e, poster, world) = drive(picked ? ["Fixture One", "Fixture Two"] : [])
            world.bound = bound
            e.restrictClicksToTarget = false  // not even when the click rule is off
            e.windowStack = { [unowned e] in
                Set(e.sharedPIDs()).isEmpty ? nil : [StackedWindow(x: 0, y: 0, w: 160, h: 120, isTarget: true, pid: 900)]
            }
            for c in [click(10, 10), .scroll(x: 10, y: 10, dx: 0, dy: 3), .type(text: "x"), .press(keys: ["cmd", "v"]), .press(keys: ["cmd", "space"])] {
                #expect(!e.execute(c, mapping: Self.map).ok, "\(c)")
            }
            #expect(poster.log.isEmpty && e.postedCount == 0 && e.sharedPIDs().isEmpty && e.keyTarget() == nil)
        }
    }

    @Test func withNoSharedAppNothingOpens() {
        let (e, _, _) = drive([])
        e.resolveOpen = { _ in .app(path: "/Applications/Fixture Bank.app") }
        e.performOpen = { _, _ in Issue.record("opened"); return nil }
        #expect(e.execute(.open(target: "Fixture Bank"), mapping: nil).error == "off_target_app")
        #expect(e.execute(.open(target: "https://example.com"), mapping: nil).error == "off_target_app")
        e.resolveOpen = { _ in .folder(path: "/") }
        #expect(e.execute(.open(target: "/"), mapping: nil).error == "off_target_app")
    }

    @Test func theWholeScreenStaysAChoiceOfItsOwn() {
        let (e, poster, world) = drive([], sharedOnly: false)
        world.bound = nil
        world.front = Self.bank
        #expect(e.execute(click(75, 60), mapping: Self.map).ok && e.execute(.type(text: "x"), mapping: nil).ok)
        #expect(poster.log.contains { $0.0.kind == .mouseDown } && keyed(poster) == [.system])
    }

    @Test func deselectingStopsTheTextBeingTypedAndLetsGoOfKeys() {
        let (e, poster, _) = drive()
        #expect(e.execute(.hold(key: "shift"), mapping: nil).ok)
        var checks = 0
        e.targetAlive = { [unowned e] _ in
            checks += 1
            if checks == 4 { e.revoke() }  // the session closes while this line runs
            return true
        }
        let long = String(repeating: "abcdefghij", count: 40)
        #expect(!e.execute(.type(text: long), mapping: nil).ok)
        #expect(poster.log.compactMap(\.0.text).joined().count < long.count)
        #expect(e.held.isEmpty)
        poster.clear()
        for c in [click(10, 10), .type(text: "x")] { #expect(e.execute(c, mapping: Self.map).error == Executor.accessEnded) }
        #expect(poster.log.isEmpty)
    }

    @Test @MainActor func aPrivateSessionWithoutAnAppIsStillPrivate() {
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.captureMode = .app
        for apps in [[], ["Fixture One"], ["Fixture One", "Fixture Two"]] as [[String]] {
            cfg.targetApps = apps
            let s = ClientSession(config: cfg)
            #expect(s.config.isPrivate && s.executor.sharedOnly && s.executor.confined)
            // No capture has verified a process: nothing to read, act in or name.
            #expect(s.executor.sharedPIDs().isEmpty && s.executor.keyTarget() == nil && s.executor.targetBrowser() == nil)
            #expect(s.boundInUse == nil && s.limitPIDs.isEmpty && !s.targetFrontmost())
            #expect(s.configCapture().mode == .app && s.configCapture().targetApps == apps)
        }
        cfg.targetApps = []
        cfg.captureMode = .screen
        #expect(!ClientSession(config: cfg).config.isPrivate && !ClientSession(config: cfg).executor.sharedOnly)
        // Private mode names no app in front but a shared one.
        #expect(ClientSession.reportedFrontmost(name: "Fixture Bank", pid: 900, hasTarget: true, targetPID: nil) == nil)
        #expect(ClientSession.reportedFrontmost(name: "Fixture Bank", pid: 900, hasTarget: true, targetPID: 101) == nil)
    }

    @Test @MainActor func closingASessionEndsItsInput() {
        var cfg = SessionConfig()
        cfg.captureMode = .app
        cfg.targetApps = ["Fixture One"]
        cfg.inputTap = false
        let s = ClientSession(config: cfg)
        s.close()  // what unticking an app does first
        #expect(s.executor.revoked && s.executor.execute(.type(text: "x"), mapping: nil).error == Executor.accessEnded)
    }

    @Test func theAppInUseIsAlwaysAVerifiedOne() {
        let both = [Self.one, Self.two]
        #expect(ClientSession.inUse(both, front: 102, last: 101, actsBehind: false) == Self.two)
        #expect(ClientSession.inUse(both, front: 102, last: 101, actsBehind: true) == Self.one)
        #expect(ClientSession.inUse(both, front: 900, last: nil, actsBehind: false) == Self.one)
        #expect(ClientSession.inUse([], front: 900, last: 900, actsBehind: false) == nil)
    }

    // MARK: Pictures

    final class Shots: @unchecked Sendable {
        var sent: [CapturedFrame] = []
        var windows: [pid_t: [Win]] = [101: [(0, 0, 60, 120)], 102: [(100, 0, 60, 120)], 900: [(60, 0, 40, 120)]]
        var running: [pid_t: ProcessIdentity] = [101: SharedAppsIsolationTests.one, 102: SharedAppsIsolationTests.two]
        var verdicts: [pid_t: SecureFieldMask.Verdict] = [:]
        var known: Set<pid_t> = [101, 102]
        var errors: [String] = []
    }

    func capturer(_ bound: [ProcessIdentity] = [SharedAppsIsolationTests.one, SharedAppsIsolationTests.two], apps: [String] = ["Fixture One", "Fixture Two"]) -> (ScreenCapturer, Shots) {
        let shots = Shots()
        var o = CaptureOptions()
        o.mode = .app
        o.targetApps = apps
        let c = ScreenCapturer(options: o, clock: SessionClock()) { shots.sent.append($0) }
        c.boundAll = bound
        c.identity = { shots.running[$0] }
        c.appWindows = { shots.windows[$0] ?? [] }
        c.workingPID = { 101 }
        c.fieldsKnown = { shots.known.contains($0) }
        c.secureFields = { scope in
            guard case .app(let pid) = scope else {
                Issue.record("Private mode asked about the whole screen")
                return .hold(.focusedUnknown)
            }
            return shots.verdicts[pid] ?? .mask([])
        }
        c.onError = { shots.errors.append($0) }
        return (c, shots)
    }

    func emit(_ c: ScreenCapturer) throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 120, kCVPixelFormatType_32BGRA, nil, &buffer)
        let white = try #require(buffer)
        CVPixelBufferLockBaseAddress(white, [])
        memset(CVPixelBufferGetBaseAddress(white), 255, CVPixelBufferGetBytesPerRow(white) * 120)
        CVPixelBufferUnlockBaseAddress(white, [])
        c.emit(white, width: 160, height: 120, changed: [], area: Self.map.display)
    }

    /// 0 black to 255 white, at a pixel of a 160x120 JPEG.
    func light(_ f: CapturedFrame, _ x: Int, _ y: Int) throws -> UInt8 {
        let src = try #require(CGImageSourceCreateWithData(f.jpeg as CFData, nil))
        let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var px = [UInt8](repeating: 0, count: 160 * 120)
        try px.withUnsafeMutableBytes { raw in
            let ctx = try #require(CGContext(data: raw.baseAddress, width: 160, height: 120, bitsPerComponent: 8, bytesPerRow: 160,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: 160, height: 120))
        }
        return px[y * 160 + x]
    }

    @Test func onlyTheSharedWindowsAreInThePicture() throws {
        let (c, shots) = capturer()
        try emit(c)
        let f = try #require(shots.sent.first)
        #expect(f.windows == 2)
        #expect(try light(f, 30, 60) > 240 && light(f, 130, 60) > 240)
        #expect(try light(f, 80, 60) < 10)  // the unshared window between them
    }

    @Test func passwordFieldsOfEverySharedAppAreBlack() throws {
        let (c, shots) = capturer()
        shots.verdicts = [101: .mask([CGRect(x: 10, y: 10, width: 20, height: 10)]), 102: .mask([CGRect(x: 110, y: 50, width: 20, height: 10)])]
        try emit(c)
        let f = try #require(shots.sent.first)
        #expect(try light(f, 20, 15) < 10 && light(f, 120, 55) < 10 && light(f, 40, 100) > 240)
    }

    @Test(arguments: [101, 102] as [pid_t])
    func oneAppThatCannotBeCheckedHoldsEveryPicture(pid: pid_t) throws {
        for hold in [SecureFieldMask.Hold.focusedUnknown, .noBounds, .webFieldUnknown, .webPageHidden, .noAccess] {
            let (c, shots) = capturer()
            shots.verdicts[pid] = .hold(hold)
            try emit(c)
            #expect(shots.sent.isEmpty && c.lastHold == hold)
        }
        let (c, shots) = capturer()
        shots.known.remove(pid)  // not read once yet
        try emit(c)
        #expect(shots.sent.isEmpty)
    }

    @Test func anAppThatQuitLeavesThePictureEvenIfItsPidIsUsedAgain() throws {
        for later in [nil, ProcessIdentity(pid: 101, startSec: 50, startUsec: 0)] as [ProcessIdentity?] {
            let (c, shots) = capturer()
            shots.running[101] = later
            #expect(c.boundNow == [Self.two])
            try emit(c)
            #expect(shots.sent.isEmpty && c.boundAll == [Self.two] && !c.stopped)  // that picture is dropped
            try emit(c)
            let f = try #require(shots.sent.first)
            #expect(f.windows == 1)
            #expect(try light(f, 30, 60) < 10 && light(f, 130, 60) > 240)
        }
    }

    @Test func withNoSharedAppLeftCaptureStopsForGood() throws {
        let (c, shots) = capturer()
        shots.running = [:]
        try emit(c)
        #expect(shots.sent.isEmpty && c.stopped && c.boundAll.isEmpty && shots.errors.count == 1)
        shots.running = [101: Self.one, 102: Self.two]
        try emit(c)
        #expect(shots.sent.isEmpty)
    }

    @Test func withNothingBoundThereIsNoPicture() throws {
        for apps in [[], ["Fixture One"]] as [[String]] {
            let (c, shots) = capturer([], apps: apps)
            #expect(c.options.guardsFrames)
            try emit(c)
            #expect(shots.sent.isEmpty && c.boundNow.isEmpty)
        }
    }

    @Test func eachAppsPasswordFieldsAreRememberedApart() {
        let m = SecureFieldMask()
        var queued: [() -> Void] = [], t = 0.0
        m.now = { t }
        m.trusted = { true }
        m.focused = { _ in .none }
        m.background = { queued.append($0) }
        m.scan = { pid in .init(rects: [CGRect(x: Double(pid), y: 0, width: 5, height: 5)]) }
        #expect(m.verdict(.app(1)) == .mask([]) && m.verdict(.app(2)) == .mask([]) && !m.scanned(1) && !m.scanned(2))
        #expect(queued.count == 2)  // one app's scan does not hold up the other's
        queued.forEach { $0() }
        #expect(m.scanned(1) && m.scanned(2) && !m.scanned(3))
        #expect(m.verdict(.app(1)) == .mask([CGRect(x: 1, y: 0, width: 5, height: 5)]))
        #expect(m.verdict(.app(2)) == .mask([CGRect(x: 2, y: 0, width: 5, height: 5)]))
        t = 11
        #expect(!m.scanned(1))  // too old to rely on
    }

    // MARK: Background: events are posted to one process

    @Test func backgroundInputStaysInTheSharedProcesses() {
        let (e, _, world) = drive()
        e.mode = .background
        #expect(e.targetPID(at: CGPoint(x: 10, y: 10)) == 101 && e.targetPID(at: CGPoint(x: 150, y: 10)) == 102)
        #expect(e.targetPID(at: CGPoint(x: 75, y: 60)) == 101)  // under the panel: the shared app's own process
        #expect(e.targetPID(at: CGPoint(x: 500, y: 500)) == nil)
        world.front = Self.bank
        #expect(e.targetPID(at: nil) == nil)  // two apps, neither used yet: no guess
        world.front = 102
        #expect(e.targetPID(at: nil) == 102)
        world.alive = []
        #expect(e.targetPID(at: nil) == nil && e.targetPID(at: CGPoint(x: 10, y: 10)) == nil)
        for (apps, bound) in [([], nil), ([], []), (["Fixture One"], [])] as [([String], [ProcessIdentity]?)] {
            let (none, poster, w) = drive(apps)
            none.mode = .background
            w.bound = bound
            w.front = Self.bank
            #expect(none.targetPID(at: nil) == nil && none.targetPID(at: CGPoint(x: 75, y: 60)) == nil)
            #expect(!none.execute(.type(text: "x"), mapping: nil).ok && !none.execute(click(75, 60), mapping: Self.map).ok)
            #expect(poster.log.isEmpty)
        }
    }
}
