import CoreImage
import CoreMedia
import Foundation
import HandsfreeCore
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One encoded screen frame, ready for the wire.
public struct CapturedFrame: Sendable {
    public var jpeg: Data
    public var seq: UInt32
    public var ts: Double
    public var width: Int
    public var height: Int
    /// The screen area this frame shows: the whole display, or (when cropped
    /// to the target app) the app's windows, as a display-like geometry so
    /// `Mapping` works unchanged.
    public var display: DisplayGeometry
    public var changedRect: [Int]?
    public var cropped = false
    /// Target-app capture: how many of the app's windows the frame shows.
    public var windows: Int?
    /// When ScreenCaptureKit captured the pixels (session clock, at most `ts`);
    /// nil when unknown, e.g. the gray placeholder frame.
    public var captured: Double?

    public var mapping: Mapping { Mapping(shotW: width, shotH: height, display: display) }
    public var meta: FrameMeta {
        FrameMeta(seq: seq, width: width, height: height, display: display.id, scale: display.scale, changedRect: changedRect,
                  region: cropped ? [display.x, display.y, display.widthPt, display.heightPt] : nil, windows: windows,
                  captured: captured.map { min($0, ts) })
    }
}

public struct CaptureOptions: Sendable {
    public var maxFPS: Double = 4
    public var maxEdge: Int = 1280
    public var jpegQuality: Double = 0.7
    /// Send at least one frame this often even when nothing changed (s).
    public var heartbeat: Double = 1.0
    /// Let the model see Handsfree's own windows (overlay, popover).
    public var includeOwnWindows = false
    /// `screen`: the whole display, every window. `app` (Private mode): only
    /// the windows of `targetApps`, masked; nothing at all without one.
    public var mode: CaptureMode = .defaultMode
    /// The apps input is aimed at (name, bundle id or pid). In `app` mode
    /// only their windows are captured, at their screen positions.
    public var targetApps: [String] = []
    /// The bundle id each was picked with, by name. An app of the same name
    /// with another id is never captured.
    public var targetIDs: [String: String] = [:]
    /// The first of `targetApps`.
    public var targetApp: String? {
        get { targetApps.first }
        set { targetApps = newValue.map { [$0] } ?? [] }
    }
    /// Private mode with a target app: mask, crop and bind to its process.
    public var guardsFrames: Bool { mode.guardsFrames(targetApp: targetApp) }
    /// How long a just-launched target app gets to appear on screen.
    public var targetWait: Double = 5
    /// With a target app, crop frames to the bounding box of its windows
    /// instead of sending the whole display with everything else black.
    /// Fewer pixels to encode and upload, fewer image tokens, and larger
    /// targets for the model to point at. The window mask still applies.
    public var cropToTarget = true
    public var displayID: CGDirectDisplayID = CGMainDisplayID()
    public init() {}
}

/// Continuous ScreenCaptureKit capture of one display, change-gated by
/// SCFrameStatus plus a cheap luma diff, downscaled, JPEG, session-clock
/// timestamped, with strictly increasing sequence numbers.
public final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    public let options: CaptureOptions
    let clock: SessionClock
    let onFrame: (CapturedFrame) -> Void
    public var onError: ((String) -> Void)?
    /// Diagnostics (target window changes, region switches), logged only,
    /// never sent to the brain.
    public var onLog: ((String) -> Void)?
    var stream: SCStream?
    let queue = DispatchQueue(label: "handsfree.capture")
    var gate = FrameGate()
    var seq: UInt32 = 0
    var lastSent: Double = -1
    let ci = CIContext(options: [.cacheIntermediates: false])
    var display: DisplayGeometry
    public private(set) var framesSeen = 0
    public private(set) var framesSent = 0

    public init(options: CaptureOptions, clock: SessionClock, onFrame: @escaping (CapturedFrame) -> Void) {
        self.options = options
        self.clock = clock
        self.onFrame = onFrame
        self.display = Displays.geometry(for: options.displayID)
        self.fullDisplay = display
    }

    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// The running process for `targetApp`: a pid, or the same lookup the
    /// executor uses (bundle id, then name), so capture and input agree on
    /// one process even when a second instance of the app is running.
    static func targetProcess(_ target: String) -> NSRunningApplication? {
        if let pid = Int32(target) { return NSRunningApplication(processIdentifier: pid) }
        return Apps.find(target)
    }

    /// The process a shared app means (SharedApps.match): a pid, the app with
    /// the bundle id it was picked with, else its name when only one app has it.
    static func sharedProcess(_ target: String, ids: [String: String] = [:]) -> pid_t? {
        if let pid = Int32(target) { return NSRunningApplication(processIdentifier: pid)?.processIdentifier }
        let running = NSWorkspace.shared.runningApplications.map {
            SharedApps.Running(pid: $0.processIdentifier, name: $0.localizedName, bundle: $0.bundleIdentifier,
                               regular: $0.activationPolicy == .regular)
        }
        return SharedApps.match(target, bundle: ids[target], running: running)
    }

    /// The shared apps ScreenCaptureKit can capture now. `capturable`: at least
    /// one has a normal window on screen. `complete`: every one that runs is listed.
    static func sharedApps(_ options: CaptureOptions, in content: SCShareableContent)
        -> (apps: [SCRunningApplication], capturable: Bool, complete: Bool) {
        var apps: [SCRunningApplication] = []
        var capturable = false, complete = true
        for target in options.targetApps {
            guard let pid = sharedProcess(target, ids: options.targetIDs), !apps.contains(where: { $0.processID == pid }) else { continue }
            if capturableApp(pid: pid, in: content) != nil { capturable = true }
            if let app = content.applications.first(where: { $0.processID == pid }) { apps.append(app) } else { complete = false }
        }
        return (apps, capturable, complete)
    }

    /// With one shared app ready, how long the start waits for the others to be listed.
    static let othersWait = 1.5

    /// The target's SCRunningApplication, matched by pid, when that process
    /// has a normal window on screen (all of its windows are searched).
    static func capturableApp(pid: pid_t, in content: SCShareableContent) -> SCRunningApplication? {
        let wins = content.windows.compactMap { w in
            w.owningApplication.map { CaptureSource.Window(pid: $0.processID, onScreen: w.isOnScreen, layer: w.windowLayer) }
        }
        guard CaptureSource.capturable(pid: pid, windows: wins) else { return nil }
        return content.applications.first { $0.processID == pid }
    }

    public func start() async throws {
        wireMaskLog()
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // A just-launched app can take a moment to appear in the shareable
        // content. Wait for it; never fall back to the whole display, or the
        // model would see everything else on screen.
        // One shared app with a window is enough to start; a shared app that
        // opens later joins through `onSharedAppBack`.
        var shared: [SCRunningApplication] = []
        var capturable = false
        if options.mode == .app, !options.targetApps.isEmpty {
            let begun = Date()
            while true {
                let found = Self.sharedApps(options, in: content)
                shared = found.apps
                capturable = found.capturable
                let waited = Date().timeIntervalSince(begun)
                if capturable, found.complete || waited >= Self.othersWait { break }
                if !(waited < options.targetWait) { break }  // `<` only: see #1167
                try await Task.sleep(nanoseconds: 250_000_000)
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            }
        }
        if stopped { throw Self.stoppedError }  // stop() during the startup wait
        let plan = CaptureSource.choose(mode: options.mode, targetApp: options.targetApp, appCapturable: capturable)
        if plan == .refuse {
            let why = options.targetApps.count > 1 ? "no shared app has a capturable window; not capturing anything else"
                : options.targetApp.map { "target app '\($0)' has no capturable window; not capturing anything else" }
                ?? "Private mode needs an app to share; not capturing anything"
            throw NSError(domain: "Handsfree", code: 2, userInfo: [NSLocalizedDescriptionKey: why])
        }
        // With target apps, capture the display that holds the first on-screen
        // window (it may live on a secondary display) of the one in use, else
        // of any of them.
        var displayID = options.displayID
        let sharedPIDs = Set(shared.map(\.processID))
        let sharedWindows = content.windows.filter { w in
            w.isOnScreen && w.windowLayer == 0 && (w.owningApplication.map { sharedPIDs.contains($0.processID) } ?? false)
        }
        let inUse = workingPID()
        if let w = sharedWindows.first(where: { $0.owningApplication?.processID == inUse }) ?? sharedWindows.first, let d = content.displays.first(where: { $0.frame.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) }) {
            displayID = d.displayID
        }
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "Handsfree", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
        }
        fullDisplay = Displays.geometry(for: scDisplay.displayID)
        display = fullDisplay
        let me = ProcessInfo.processInfo.processIdentifier
        let filter: SCContentFilter
        switch plan {
        case .targetApp:
            // Bind to these process instances (pid + start time) for the whole
            // capture; a later owner of the same pid is never captured.
            let found = shared.compactMap { app in ProcessIdentity.of(app.processID).map { (app: app, id: $0) } }
            guard !found.isEmpty else { throw Self.stoppedError }
            filter = Self.appFilter(scDisplay, apps: found.map(\.app))
            boundAll = found.map(\.id)
            // Crop only here, to the processes matched and bound above.
            if options.cropToTarget {
                cropsToShared = true
                let pids = Set(found.map(\.id.pid))
                if let r = Self.appRegion(pids: pids, in: fullDisplay) { display = r }
                onLog?("capture region \(Self.describe(display)); windows: \(Self.regionWindows(pids: pids))")
            }
        case .display:
            // Whole display: only in screen mode, never in Private mode.
            guard options.mode == .screen else { throw Self.stoppedError }
            filter = Self.displayFilter(scDisplay, content: content, includeOwn: options.includeOwnWindows, me: me)
            followDrawLayer(scDisplay)
        case .refuse:
            throw Self.stoppedError  // handled above; never capture on refuse
        }
        let s = SCStream(filter: filter, configuration: configuration(for: display), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if stopped { throw Self.stoppedError }
        try await s.startCapture()
        stream = s
        lastRegionCheck = clock.now()
        queue.async { [self] in
            snapshotFilter = filter
            lastCallback = clock.now()
            if !stopped { startWatchdog() }
        }
        if stopped { stop() }  // stop() raced the asynchronous start
    }

    static let stoppedError = NSError(domain: "Handsfree", code: 3, userInfo: [NSLocalizedDescriptionKey: "capture stopped"])

    /// Set once by stop() (or when the bound process goes away); no frame is
    /// emitted afterwards.
    private let stopLock = NSLock()
    private var _stopped = false
    var stopped: Bool {
        stopLock.lock(); defer { stopLock.unlock() }
        return _stopped
    }

    var fullDisplay: DisplayGeometry
    /// Private mode: frames are cropped to the shared apps' windows.
    var cropsToShared = false
    var lastRegionCheck: Double = 0

    /// `full`: the display the stream captures (default: the current one).
    func configuration(for area: DisplayGeometry, full: DisplayGeometry? = nil, maxEdge: Int? = nil) -> SCStreamConfiguration {
        let full = full ?? fullDisplay
        let cfg = SCStreamConfiguration()
        let (w, h) = Mapping.frameSize(widthPt: area.widthPt, heightPt: area.heightPt, scale: area.scale, maxEdge: maxEdge ?? options.maxEdge)
        cfg.width = w
        cfg.height = h
        if area != full {
            cfg.sourceRect = CGRect(x: area.x - full.x, y: area.y - full.y, width: area.widthPt, height: area.heightPt)
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, options.maxFPS.rounded())))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        cfg.queueDepth = 3
        return cfg
    }

    /// The crop for `pid`: the bounding box of exactly the windows the mask
    /// keeps (on-screen, layer 0; `windowBounds`), padded and clipped to the
    /// display. Nil when the app shows no such window there.
    ///
    /// It used to take every window of the process in any state and most
    /// layers, so a popup opened by typing, the capture indicator or a window
    /// on another Space could stretch the crop (872x776, 1280x439 seen live)
    /// while the mask still blacked those windows out.
    public static func appRegion(pid: pid_t, in display: DisplayGeometry, pad: Double = 8) -> DisplayGeometry? {
        appRegion(pids: [pid], in: display, pad: pad)
    }

    /// The same around the windows of several processes.
    public static func appRegion(pids: Set<pid_t>, in display: DisplayGeometry, pad: Double = 8) -> DisplayGeometry? {
        CaptureSource.cropRegion(windows: windowBounds(pids: pids), display: display, pad: pad)
    }

    /// Private mode's filter: only the bound apps' windows on `d`.
    static func appFilter(_ d: SCDisplay, apps: [SCRunningApplication]) -> SCContentFilter {
        SCContentFilter(display: d, including: apps, exceptingWindows: [])
    }

    /// The display the shared app moved to, or nil. A move only when every
    /// normal window has left the original display and all of them fit on
    /// one other display: a hidden, straddling or split app is not a move.
    /// (From public #852 by jiangjiangshishi123.)
    static func movedDisplay(from original: UInt32, displays: [DisplayGeometry],
                             windows: [(x: Double, y: Double, w: Double, h: Double)]) -> UInt32? {
        let rects = windows.filter { $0.w >= 8 && $0.h >= 8 }.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        guard !rects.isEmpty else { return nil }
        var destination: UInt32?
        for display in displays {
            let area = CGRect(x: display.x, y: display.y, width: display.widthPt, height: display.heightPt)
            if display.id == original && rects.contains(where: { area.intersects($0) }) { return nil }
            if rects.allSatisfy({ area.contains($0) }) {
                guard destination == nil else { return nil }
                destination = display.id
            }
        }
        return destination
    }

    // MARK: Display moves (public #844)

    /// A finished move: the new display, the area frames show, and the filter now on the stream.
    struct DisplayMove {
        var full: DisplayGeometry
        var area: DisplayGeometry
        var filter: SCContentFilter?
    }

    /// The bound app's on-screen normal windows (Quartz points). Replaceable in tests.
    var appWindows: (pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] = { ScreenCapturer.windowBounds(pid: $0) }
    /// Every connected display. Replaceable in tests.
    var displays: () -> [DisplayGeometry] = { Displays.all() }
    /// The display a move is waiting for; every frame is dropped meanwhile.
    var movingTo: UInt32?
    var moveFailReported: UInt32?
    /// Bumped whenever the filter changes: a snapshot asked for before is dropped.
    var filterGeneration = 0

    /// Point the running stream at display `dest` with the same Private-mode
    /// filter (only the bound process instances) and crop rule, then answer
    /// with the new geometry, or nil when it could not. Replaceable in tests.
    lazy var retarget: (UInt32, ProcessIdentity, @escaping (DisplayMove?) -> Void) -> Void = { [weak self] dest, _, done in
        guard let self, let s = self.stream else { return done(nil) }
        let crop = self.options.cropToTarget
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                  let d = content.displays.first(where: { $0.displayID == dest }) else { return done(nil) }
            let pids = Set(self.boundAll.filter { ProcessIdentity.stillBound($0, current: ProcessIdentity.of($0.pid)) }.map(\.pid))
            let apps = content.applications.filter { pids.contains($0.processID) }
            guard apps.contains(where: { ScreenCapturer.capturableApp(pid: $0.processID, in: content) != nil }) else { return done(nil) }
            let full = Displays.geometry(for: dest)
            let area = crop ? (ScreenCapturer.appRegion(pids: pids, in: full) ?? full) : full
            let filter = ScreenCapturer.appFilter(d, apps: apps)
            do {
                try await s.updateContentFilter(filter)
                try await s.updateConfiguration(self.configuration(for: area, full: full))
            } catch {
                return done(nil)
            }
            done(DisplayMove(full: full, area: area, filter: filter))
        }
    }

    /// The windows that say which display to capture: those of the shared app
    /// in use, else of every shared app. One display is captured at a time.
    func followedWindows() -> [(x: Double, y: Double, w: Double, h: Double)] {
        let ids = boundAll
        if ids.count > 1, let pid = workingPID(), ids.contains(where: { $0.pid == pid }) {
            let own = appWindows(pid)
            if !own.isEmpty { return own }
        }
        return ids.flatMap { appWindows($0.pid) }
    }

    /// The shared app in use (the one in front, or the one acted in last). Set by the session.
    var workingPID: () -> pid_t? = { Apps.frontmost?.processIdentifier }

    /// A shared app that was not running, or came back after it quit, has a
    /// window now. It is not captured by this capturer: the session starts a
    /// new one, which binds to the process from scratch.
    public var onSharedAppBack: (() -> Void)?
    private var backSaid = -Double.infinity

    func noticeSharedAppBack() {
        guard options.targetApps.count > 1, let onSharedAppBack, clock.now() - backSaid >= 5 else { return }
        let bound = Set(boundAll.map(\.pid))
        for target in options.targetApps {
            guard let pid = Self.sharedProcess(target, ids: options.targetIDs), !bound.contains(pid),
                  !Self.windowBounds(pid: pid).isEmpty else { continue }
            backSaid = clock.now()
            onSharedAppBack()
            return
        }
    }

    /// The shared app's windows all moved to another display: the stream's
    /// filter stays on the display capture started on, so frames there show
    /// no window and the view stalls. Move the filter to the new display.
    /// From the moment the move is seen until the new filter and
    /// configuration are live, every frame is dropped, so nothing of the old
    /// display (or mapped with its geometry) goes out after the move. A failed
    /// move keeps dropping and is tried again a second later.
    /// Returns true while a move is in progress. Runs on the capture queue.
    func followDisplay(_ id: ProcessIdentity) -> Bool {
        guard let dest = Self.movedDisplay(from: fullDisplay.id, displays: displays(), windows: followedWindows()) else {
            movingTo = nil  // back on (or partly on) the capture display, or hidden: no move
            return false
        }
        if movingTo != dest { onLog?("capture display \(fullDisplay.id) -> \(dest): the shared app moved") }
        movingTo = dest
        regionPending = true
        filterGeneration &+= 1
        retarget(dest, id) { [weak self] move in
            guard let self else { return }
            let applied = mach_absolute_time()
            self.queue.async {
                self.regionPending = false
                guard let move, !self.stopped, self.movingTo == dest else {
                    if move == nil, self.moveFailReported != dest {
                        self.moveFailReported = dest
                        self.onError?("capture could not follow the shared app to another display; retrying, reconnect if it stays blank")
                    }
                    return
                }
                self.fullDisplay = move.full
                self.display = move.area
                if let filter = move.filter { self.snapshotFilter = filter }
                self.filterGeneration &+= 1
                self.regionSince = applied
                self.gate.reset()
                self.movingTo = nil
                self.moveFailReported = nil
                self.onLog?("capture region \(Self.describe(move.area)) on display \(move.full.id)")
            }
        }
        return true
    }

    /// Follow the target app's windows (moved to another display, moved,
    /// resized, a dialog opened). Runs on the capture queue at most once a second.
    func refreshRegionIfDue() {
        guard let id = bound, !regionPending, clock.now() - lastRegionCheck >= 1 else { return }
        lastRegionCheck = clock.now()
        noticeSharedAppBack()
        if followDisplay(id) { return }
        guard cropsToShared, let s = stream else { return }
        let pids = Set(boundAll.map(\.pid))
        if let onLog {
            // Diagnostics: every change in the process's windows (any layer,
            // on screen or not), even when the crop does not move.
            let wins = Self.regionWindows(pids: pids)
            if wins != lastWindowsLogged {
                lastWindowsLogged = wins
                onLog("capture windows: \(wins)")
            }
        }
        // No window to crop to (closed, minimised, screen locked): keep the
        // current crop instead of widening to the whole display. The mask
        // drops frames that show no window anyway.
        guard let next = Self.appRegion(pids: pids, in: fullDisplay), next != display else { return }
        onLog?("capture region \(Self.describe(display)) -> \(Self.describe(next))")
        // Until the new configuration is live, frames are dropped; afterwards
        // only frames captured after the switch (and of the new size) are
        // used, so no frame is masked or mapped with the other geometry.
        regionPending = true
        s.updateConfiguration(configuration(for: next)) { [weak self] error in
            guard let self else { return }
            let applied = mach_absolute_time()
            self.queue.async {
                if error == nil {
                    self.display = next
                    self.regionSince = applied
                    self.gate.reset()
                }
                self.regionPending = false
            }
        }
    }

    static func describe(_ g: DisplayGeometry) -> String {
        "\(Int(g.x)),\(Int(g.y)) \(Int(g.widthPt))x\(Int(g.heightPt))pt"
    }

    var lastWindowsLogged = ""

    /// Diagnostics: every window of `pids` (any layer, on screen or not), with
    /// the fields that decide whether the mask and crop (windowBounds) count it.
    static func regionWindows(pids: Set<pid_t>) -> String {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return "?" }
        return list.compactMap { w -> String? in
            guard let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(owner),
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 8, r.height >= 8 else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            let on = w[kCGWindowIsOnscreen as String] as? Bool ?? false
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            return "[layer \(layer) onscreen \(on) alpha \(alpha) \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))]"
        }.joined(separator: " ")
    }

    /// Capture-queue state for region switches (see refreshRegionIfDue).
    var regionPending = false
    var regionSince: UInt64 = 0

    /// The geometry `pb` was captured with, or nil when the frame may belong
    /// to a configuration other than the current one.
    func geometry(of pb: CVPixelBuffer, displayTime: UInt64?) -> DisplayGeometry? {
        if regionPending || movingTo != nil { return nil }
        if let t = displayTime, t < regionSince { return nil }
        let (w, h) = Mapping.frameSize(widthPt: display.widthPt, heightPt: display.heightPt, scale: display.scale, maxEdge: options.maxEdge)
        guard CVPixelBufferGetWidth(pb) == w, CVPixelBufferGetHeight(pb) == h else { return nil }
        return display
    }

    /// The whole display, with Handsfree's own windows left out except the
    /// drawing layer while the model may see its drawings (OwnWindowFilter).
    static func displayFilter(_ d: SCDisplay, content: SCShareableContent, includeOwn: Bool, me: pid_t) -> SCContentFilter {
        let layer = OwnWindows.drawLayer()
        let choice = OwnWindowFilter.choose(includeOwn: includeOwn, drawVisible: layer.visible, drawWindows: layer.ids)
        switch choice {
        case .excludeApp(let except):
            let own = content.applications.filter { $0.processID == me }
            let keep = content.windows.filter { except.contains($0.windowID) }
            return SCContentFilter(display: d, excludingApplications: own, exceptingWindows: keep)
        case .excludeWindows(let ids):
            return SCContentFilter(display: d, excludingWindows: content.windows.filter { ids.contains($0.windowID) })
        }
    }

    var drawObserver: NSObjectProtocol?

    /// The drawing panels were rebuilt or the user hid or showed them to the
    /// model: rebuild the filter of a running full-display capture.
    func followDrawLayer(_ d: SCDisplay) {
        guard drawObserver == nil else { return }
        let includeOwn = options.includeOwnWindows
        drawObserver = NotificationCenter.default.addObserver(forName: DrawOverlayController.windowsChanged, object: nil,
                                                              queue: .main) { [weak self] _ in
            guard let self, let s = self.stream else { return }
            Task {
                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                else { return }
                let me = ProcessInfo.processInfo.processIdentifier
                let filter = Self.displayFilter(d, content: content, includeOwn: includeOwn, me: me)
                try? await s.updateContentFilter(filter)
                self.queue.async { self.snapshotFilter = filter }  // quiet-stream snapshots see the same windows
            }
        }
    }

    public func stop() {
        if let o = drawObserver { NotificationCenter.default.removeObserver(o); drawObserver = nil }
        stopLock.lock()
        _stopped = true
        stopLock.unlock()
        queue.async { [self] in
            watchdog?.cancel()
            watchdog = nil
        }
        let s = stream
        stream = nil
        Task { try? await s?.stopCapture() }
    }

    private let boundLock = NSLock()
    private var _bound: [ProcessIdentity] = []
    /// The shared process instances this capture is bound to; empty without a
    /// target app. One that quits is dropped and never comes back here.
    var boundAll: [ProcessIdentity] {
        get {
            boundLock.lock()
            defer { boundLock.unlock() }
            return _bound
        }
        set {
            boundLock.lock()
            _bound = newValue
            boundLock.unlock()
        }
    }
    /// The first of them.
    var bound: ProcessIdentity? {
        get { boundAll.first }
        set { boundAll = newValue.map { [$0] } ?? [] }
    }

    /// Password fields to black out of every frame (SecureFieldMask): the
    /// shared app's in Private mode, the whole screen's otherwise. A held
    /// verdict sends nothing. Replaceable in tests.
    var secureFields: (SecureFieldMask.Scope) -> SecureFieldMask.Verdict = { SecureFieldMask.shared.verdict($0) }
    /// The last reason frames were held, so the log says it once per change.
    var lastHold: SecureFieldMask.Hold?
    /// When the current hold began (session clock), and whether it was
    /// reported: after `holdReportAfter` s of holding, `onHold` tells the
    /// session (reason, since), and again with nil once frames flow.
    var holdSince: Double?
    var holdReported: SecureFieldMask.Hold?
    var holdReportAfter = 2.0
    public var onHold: ((SecureFieldMask.Hold?, Double) -> Void)?
    /// The mask's own log lines go to this capturer's log.
    func wireMaskLog() {
        SecureFieldMask.shared.onLog = { [weak self] in self?.onLog?($0) }
    }
    public static let needsAccessibility = "Handsfree needs Accessibility access to hide password fields, so no screen is sent until it is allowed in System Settings > Privacy & Security > Accessibility."

    /// The fields to mask, or nil when this frame is held.
    func maskFields(_ scope: SecureFieldMask.Scope) -> [CGRect]? { settle(secureFields(scope)) }

    /// False until an app's fields were read once: with several shared apps
    /// nothing is sent before each was. Replaceable in tests.
    var fieldsKnown: (pid_t) -> Bool = { SecureFieldMask.shared.scanned($0) }

    /// The fields to mask in every shared app. One app that cannot be checked
    /// holds the whole frame, whichever app is in use.
    func maskShared(_ ids: [ProcessIdentity]) -> [CGRect]? {
        guard ids.count > 1 else { return ids.first.flatMap { maskFields(.app($0.pid)) } }
        var fields: [CGRect] = []
        for id in ids {
            let verdict = secureFields(.app(id.pid))
            guard case .mask(let own) = verdict else { return settle(verdict) }
            fields += own
        }
        guard ids.allSatisfy({ fieldsKnown($0.pid) }) else { return nil }
        return settle(.mask(fields))
    }

    private func settle(_ verdict: SecureFieldMask.Verdict) -> [CGRect]? {
        switch verdict {
        case .mask(let fields):
            if lastHold != nil { onLog?("frames resumed: password fields can be hidden again") }
            lastHold = nil
            if holdReported != nil { onHold?(nil, holdSince ?? 0) }
            holdSince = nil
            holdReported = nil
            return fields
        case .hold(let why):
            let now = clock.now()
            let since = holdSince ?? now
            holdSince = since
            if now - since >= holdReportAfter, holdReported != why {
                holdReported = why
                onHold?(why, since)
            }
            if lastHold != why {
                lastHold = why
                onLog?(why.rawValue)
                if why == .noAccess { onError?(Self.needsAccessibility) }
            }
            return nil
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?("capture stopped: \(error.localizedDescription)")
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        lastCallback = clock.now()
        guard sb.isValid, let pb = sb.imageBuffer else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let displayTime = (info?[.displayTime] as? NSNumber)?.uint64Value
        // When these pixels were on screen (an idle frame: nothing changed
        // since), so the brain can place the frame after an input it saw
        // posted even when the frame beats that input's acknowledgement.
        let captured = displayTime.flatMap { clock.at(hostTicks: $0) }
        let status = (info?[.status] as? Int).flatMap { SCFrameStatus(rawValue: $0) }
        process(pb, status: status, displayTime: displayTime, captured: captured)
    }

    // MARK: Quiet streams (public #1307)

    /// When the stream last called back (session clock).
    var lastCallback: Double = -1
    var snapshotPending = false
    var watchdog: DispatchSourceTimer?
    /// The stream's current content filter, for `snapshot`.
    var snapshotFilter: SCContentFilter?
    /// One fresh picture with the stream's own filter and `cfg`, or nil.
    /// Replaceable in tests.
    lazy var snapshot: (SCStreamConfiguration, @escaping (CVPixelBuffer?) -> Void) -> Void = { [weak self] cfg, done in
        guard let filter = self?.snapshotFilter else { return done(nil) }
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg) { sb, _ in done(sb?.imageBuffer) }
    }

    /// ScreenCaptureKit can stop calling back on a quiet display (a still
    /// window on a 1x external display sent no idle frames for 8.9 s), and
    /// the heartbeat only runs inside a callback. When neither a callback nor
    /// a frame came for a whole heartbeat, ask once for a fresh screenshot
    /// with the same filter and configuration and handle it like a stream
    /// frame: same geometry check, Private-mode binding and password mask.
    /// New pixels, never an old frame with a new time. Runs on the capture queue.
    func quietTick() {
        guard !stopped, !snapshotPending, !regionPending else { return }
        let asked = clock.now()
        guard asked - lastCallback >= options.heartbeat, asked - lastSent >= options.heartbeat else { return }
        snapshotPending = true
        let generation = filterGeneration
        snapshot(configuration(for: display)) { [weak self] pb in
            guard let self else { return }
            self.queue.async {
                self.snapshotPending = false
                // A stream callback since speaks for the screen itself; a
                // filter change since (display move) makes the picture stale.
                guard let pb, !self.stopped, self.lastCallback < asked, self.filterGeneration == generation else { return }
                // The pixels were taken after `asked`: that is the earliest they can date from.
                self.process(pb, status: nil, displayTime: nil, captured: asked)
            }
        }
    }

    func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + options.heartbeat, repeating: max(0.1, options.heartbeat / 2))
        t.setEventHandler { [weak self] in self?.quietTick() }
        t.resume()
        watchdog = t
    }

    /// One picture from the stream or a quiet-stream snapshot. `status` nil:
    /// a complete frame.
    func process(_ pb: CVPixelBuffer, status: SCFrameStatus?, displayTime: UInt64?, captured: Double?) {
        refreshRegionIfDue()
        // This frame's own geometry: masking and mapping never use another config's.
        guard let area = geometry(of: pb, displayTime: displayTime) else { return }
        // Only complete frames carry new pixels; idle/blank/suspended do not.
        if let status, status != .complete {
            if status != .idle { return }
            heartbeatIfDue(pb, area: area, captured: captured)
            return
        }
        framesSeen += 1
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let grid = CVPixelBufferGetBaseAddress(pb).map {
            FrameGate.grid(bytes: $0, width: w, height: h, bytesPerRow: CVPixelBufferGetBytesPerRow(pb))
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        guard let grid else { return }
        let changed = gate.feed(grid, width: w, height: h)
        if changed != nil || clock.now() - lastSent >= options.heartbeat {
            // An empty rect marks a heartbeat: same picture, nothing to re-check.
            emit(pb, width: w, height: h, changed: changed ?? [], area: area, captured: captured)
        }
    }

    func heartbeatIfDue(_ pb: CVPixelBuffer, area: DisplayGeometry, captured: Double? = nil) {
        guard clock.now() - lastSent >= options.heartbeat else { return }
        emit(pb, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), changed: [], area: area, captured: captured)
    }

    func emit(_ pb: CVPixelBuffer, width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, captured: Double? = nil) {
        guard !stopped, let (jpeg, windows) = safePicture(pb, width: width, height: height, area: area, quality: options.jpegQuality),
              !stopped else { return }
        send(jpeg, width: width, height: height, changed: changed, area: area, windows: windows, captured: captured)
    }

    /// What may be sent of a picture showing `area`: password fields blacked
    /// out, and in Private mode only the shared app's own windows. Nil: nothing.
    func safePicture(_ pb: CVPixelBuffer, width: Int, height: Int, area: DisplayGeometry, quality: Double) -> (jpeg: Data, windows: Int?)? {
        if options.guardsFrames {
            // Private mode: only the bound process instances that are
            // alive, and only the pixels inside their own window rectangles,
            // whatever the capture filter returned. No window here: send nothing.
            guard let ids = aliveShared(), let fields = maskShared(ids) else { return nil }
            let image = Self.redacted(CIImage(cvPixelBuffer: pb), fields: fields, width: width, height: height, area: area)
            guard let out = Self.maskedJPEG(image, windows: ids.flatMap { appWindows($0.pid) },
                                            width: width, height: height, area: area, quality: quality, context: ci)
            else { return nil }
            // One may have exited while encoding: drop the frame.
            guard aliveShared() == ids else { return nil }
            return (out.jpeg, out.windows)
        }
        guard let fields = maskFields(.screen(front: Apps.frontmost?.processIdentifier)) else { return nil }
        let image = Self.redacted(CIImage(cvPixelBuffer: pb), fields: fields, width: width, height: height, area: area)
        return Self.jpeg(image, quality: quality, context: ci).map { ($0, nil) }
    }

    /// Long edge of a selected part, sharper than a frame: small text stays readable.
    static let partEdge = 1568

    /// One sharp picture of `rect` (Quartz global points), under the same
    /// rules as every frame. Nil (on any queue) when it may not or cannot be taken.
    func part(_ rect: CGRect, done: @escaping (Data?) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.movingTo == nil, let filter = self.snapshotFilter,
                  let home = Displays.containing(CGPoint(x: rect.midX, y: rect.midY)),
                  let area = ScreenPart.area(rect, on: home) else { return done(nil) }
            let cfg = self.configuration(for: area, full: home, maxEdge: Self.partEdge)
            cfg.showsCursor = false
            let generation = self.filterGeneration
            let taken: (CVPixelBuffer?) -> Void = { pb in
                self.queue.async {
                    guard let pb, !self.stopped, self.filterGeneration == generation else { return done(nil) }
                    done(self.safePicture(pb, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), area: area, quality: 0.85)?.jpeg)
                }
            }
            if home.id == self.fullDisplay.id {
                SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg) { sb, _ in taken(sb?.imageBuffer) }
                return
            }
            // Another display than the one the frames show. Never in Private
            // mode: the shared app is not there.
            guard !self.options.guardsFrames else { return done(nil) }
            let includeOwn = self.options.includeOwnWindows
            Task {
                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                      let d = content.displays.first(where: { $0.displayID == home.id }) else { return done(nil) }
                let other = Self.displayFilter(d, content: content, includeOwn: includeOwn, me: ProcessInfo.processInfo.processIdentifier)
                SCScreenshotManager.captureSampleBuffer(contentFilter: other, configuration: cfg) { sb, _ in taken(sb?.imageBuffer) }
            }
        }
    }

    /// The process now running under a pid. Replaceable in tests.
    var identity: (pid_t) -> ProcessIdentity? = { ProcessIdentity.of($0) }

    /// The bound process instances still running under their pid, for reading
    /// and reporting. Asking changes nothing.
    var boundNow: [ProcessIdentity] { boundAll.filter { ProcessIdentity.stillBound($0, current: identity($0.pid)) } }

    /// The bound process instances, or nil when this frame may not be sent.
    /// One that exited (or whose pid now belongs to another process) is
    /// forgotten, with this frame; the others go on. With none left capture
    /// stops for good: a relaunch is bound by a new capturer.
    func aliveShared() -> [ProcessIdentity]? {
        let ids = boundAll
        guard !ids.isEmpty else { return nil }
        let alive = ids.filter { ProcessIdentity.stillBound($0, current: identity($0.pid)) }
        if alive.count == ids.count { return ids }
        if alive.isEmpty {
            boundAll = []
            stop()
            onError?("capture stopped: the target app exited")
        } else {
            boundAll = alive
            onLog?("a shared app quit: it is no longer captured")
        }
        return nil
    }

    /// On-screen normal windows of one process, Quartz global points.
    static func windowBounds(pid: pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] { windowBounds(pids: [pid]) }

    static func windowBounds(pids: Set<pid_t>) -> [(x: Double, y: Double, w: Double, h: Double)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { w in
            guard let owner = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(owner), (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return (Double(b["X"] ?? 0), Double(b["Y"] ?? 0), Double(b["Width"] ?? 0), Double(b["Height"] ?? 0))
        }
    }

    /// The pure part of emit() for target-app capture: black out everything
    /// outside the app's window rectangles (Quartz points) in a frame showing
    /// `area`, then encode. Nil when no window is in the frame (send nothing).
    static func maskedJPEG(_ img: CIImage, windows: [(x: Double, y: Double, w: Double, h: Double)], width: Int, height: Int,
                           area: DisplayGeometry, quality: Double, context: CIContext) -> (jpeg: Data, windows: Int)? {
        let rects = CaptureSource.maskRects(windows: windows, mapping: Mapping(shotW: width, shotH: height, display: area))
        guard !rects.isEmpty, let data = jpeg(masked(img, rects: rects, height: height), quality: quality, context: context) else {
            return nil
        }
        return (data, rects.count)
    }

    /// Black out `fields` (Quartz global points) in a frame showing `area`,
    /// rounded outward with a 2 px margin; fields off this frame are ignored.
    static func redacted(_ img: CIImage, fields: [CGRect], width: Int, height: Int, area: DisplayGeometry) -> CIImage {
        guard !fields.isEmpty, area.widthPt > 0, area.heightPt > 0 else { return img }
        let sx = Double(width) / area.widthPt, sy = Double(height) / area.heightPt
        var out = img
        for f in fields where [f.origin.x, f.origin.y, f.size.width, f.size.height].allSatisfy(\.isFinite) && f.size.width > 0 && f.size.height > 0 {
            let top = (Double(f.minY) - area.y) * sy
            let px = CGRect(x: (Double(f.minX) - area.x) * sx, y: Double(height) - top - Double(f.height) * sy,
                            width: Double(f.width) * sx, height: Double(f.height) * sy)  // CI is bottom-left
            let r = px.insetBy(dx: -2, dy: -2).integral.intersection(img.extent)
            if !r.isNull && !r.isEmpty { out = CIImage(color: .black).cropped(to: r).composited(over: out) }
        }
        return out
    }

    /// Black frame with only `rects` (frame pixels, top-left origin) copied in.
    static func masked(_ img: CIImage, rects: [[Int]], height: Int) -> CIImage {
        var out = CIImage(color: .black).cropped(to: img.extent)
        for r in rects {
            let ci = CGRect(x: r[0], y: height - r[1] - r[3], width: r[2], height: r[3])  // CI is bottom-left
            out = img.cropped(to: ci).composited(over: out)
        }
        return out
    }

    func send(_ jpeg: Data, width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, windows: Int?, captured: Double? = nil) {
        seq &+= 1
        let ts = clock.now()
        lastSent = ts
        framesSent += 1
        onFrame(CapturedFrame(jpeg: jpeg, seq: seq, ts: ts, width: width, height: height, display: area, changedRect: changed,
                              cropped: area != fullDisplay, windows: windows, captured: captured))
    }

    static func jpeg(_ pb: CVPixelBuffer, quality: Double, context: CIContext) -> Data? {
        jpeg(CIImage(cvPixelBuffer: pb), quality: quality, context: context)
    }

    static func jpeg(_ img: CIImage, quality: Double, context: CIContext) -> Data? {
        guard let cg = context.createCGImage(img, from: img.extent) else { return nil }
        return jpeg(cg, quality: quality)
    }

    static func jpeg(_ cg: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
