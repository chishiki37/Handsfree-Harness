import AppKit
import SwiftUI

/// Transparent panel covering one screen at screen-saver level. Click-through
/// everywhere except over a pill (stop, cancel, now): `OverlayController`
/// turns mouse events on only while the pointer is over one. Never activates
/// Handsfree, also not while the box has the keyboard. `sharingType = .none`
/// keeps it out of ScreenCaptureKit unless the user lets the model see
/// Handsfree.
final class OverlayPanel: NSPanel {
    let displayID: CGDirectDisplayID

    init(screen: NSScreen, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .none
        setFrame(screen.frame, display: false)
    }
    /// Drive mode lets clicks through this window only while it ignores mouse events.
    override var ignoresMouseEvents: Bool {
        didSet { OwnWindows.set(windowNumber, ignoresMouseEvents: ignoresMouseEvents) }
    }
    override var canBecomeKey: Bool { true }  // typing in the box, Esc on the confirmation pill
    override var canBecomeMain: Bool { false }

    /// The keyboard went to another window (a click there).
    var onResignKey: (() -> Void)?
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    /// Input Handsfree posted itself never reaches the pill: the agent cannot
    /// answer its own question.
    override func sendEvent(_ event: NSEvent) {
        if Self.dropsInjected(event.type, event.cgEvent) { return }
        super.sendEvent(event)
    }

    static let inputTypes: Set<NSEvent.EventType> = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
        .otherMouseDown, .otherMouseUp,
    ]

    static func dropsInjected(_ type: NSEvent.EventType, _ event: CGEvent?) -> Bool {
        inputTypes.contains(type) && InjectedInput.isOurs(event)
    }
}

struct PillFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = value.union(nextValue())  // the box, and a question beside it
    }
}

/// Everything drawn on one screen: ink, trail, ripple, mark, buddy, box.
struct OverlayRootView: View {
    @ObservedObject var model: BuddyModel
    /// Quartz origin of this screen (global points, top-left).
    let origin: CGPoint
    let size: CGSize

    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - origin.x, y: p.y - origin.y) }

    var body: some View {
        let pose = model.pose
        let tip = local(pose.tip)
        let bounds = CGRect(origin: origin, size: size)
        let onThisScreen = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60).contains(tip)
        ZStack(alignment: .topLeading) {
            Color.clear
            if !model.ink.isEmpty { InkLayer(inks: model.ink, origin: origin, time: pose.time) }
            if !pose.trail.isEmpty && !Theme.Motion.reduce {
                Canvas { ctx, _ in
                    for d in pose.trail {
                        let p = local(d.point)
                        ctx.fill(Path(ellipseIn: CGRect(x: p.x - d.size / 2, y: p.y - d.size / 2, width: d.size, height: d.size)),
                                 with: .color(Theme.Palette.canopy.opacity(d.alpha)))
                    }
                }
                .allowsHitTesting(false)
            }
            if let r = model.ripple {
                let k = max(0, (pose.time - r.time) / 0.6)
                Circle().stroke(Theme.Palette.canopy, lineWidth: 2)
                    .frame(width: 26, height: 26)
                    .scaleEffect(0.4 + 1.2 * k)
                    .opacity(max(0, 0.7 * (1 - k)))
                    .position(local(r.point))
                    .allowsHitTesting(false)
            }
            if let m = model.mark { MarkRing().position(local(m)) }
            if model.visible && model.showsDrop && onThisScreen {
                BuddyView(state: model.state, micLevel: model.micLevel, time: pose.time, breath: pose.breath,
                          burst: model.burstStart.map { pose.time - $0 })
                    .scaleEffect(pose.scale, anchor: UnitPoint(x: 16 / 28, y: 16 / 28))
                    .rotationEffect(.degrees(pose.tilt), anchor: UnitPoint(x: 16 / 28, y: 16 / 28))
                    .position(x: tip.x - 3 + 14 + pose.shake, y: tip.y - 3 + 14)
                    .allowsHitTesting(false)
            }
            // A question is always shown, even with the box closed or switched off.
            if (model.visible && !model.closed) || model.confirm != nil, bounds.contains(model.boxPoint) {
                StatusBox(model: model, time: pose.time, screen: size, at: local(model.boxPoint))
                if let t = model.tip {
                    BoxTipView(tip: BoxTip(text: t.text, frame: t.frame.offsetBy(dx: -origin.x, dy: -origin.y)),
                               screen: size, up: model.boxPoint.y - origin.y > 100)
                }
            }
        }
        .coordinateSpace(name: "overlay")
        .frame(width: size.width, height: size.height)
        .onPreferenceChange(BoxTipsKey.self) { found in
            // Every screen has this view: only the one with the box speaks for it.
            guard !found.isEmpty || bounds.contains(model.boxPoint) else { return }
            model.tips = found.map { BoxTip(text: $0.text, frame: $0.frame.offsetBy(dx: origin.x, dy: origin.y)) }
        }
        .onPreferenceChange(PillFrameKey.self) { r in
            if !r.isNull {
                model.pillRect = r.offsetBy(dx: origin.x, dy: origin.y)
            } else if let old = model.pillRect, bounds.contains(CGPoint(x: old.midX, y: old.midY)) {
                model.pillRect = nil  // gone from this screen; the one it went to has set its own
            }
        }
    }
}

/// All ink on one screen, drawn in one canvas. Shapes are clipped to their
/// `clip` rects (the target app's windows); labels are not, so a label next
/// to a window edge stays readable.
struct InkLayer: View {
    let inks: [BuddyModel.Ink]
    let origin: CGPoint
    let time: Double

    var body: some View {
        Canvas { ctx, size in
            for ink in inks {
                var c = ctx
                c.opacity = ink.opacity(at: time)
                let r = ink.rect.offsetBy(dx: -origin.x, dy: -origin.y)
                if let clip = ink.clip, ink.shape != "label" {
                    var p = Path()
                    for w in clip { p.addRect(w.offsetBy(dx: -origin.x, dy: -origin.y)) }
                    c.clip(to: p)
                }
                switch ink.shape {
                case "circle":
                    c.stroke(Path(ellipseIn: r), with: .color(ink.color), lineWidth: 3)
                case "highlight":
                    let p = Path(roundedRect: r.insetBy(dx: -3, dy: -3), cornerRadius: 6)
                    c.fill(p, with: .color(ink.color.opacity(0.14)))
                    c.stroke(p, with: .color(ink.color), lineWidth: 2.5)
                case "arrow":
                    guard let e = ink.end else { continue }
                    Self.arrow(&c, from: r.origin, to: CGPoint(x: e.x - origin.x, y: e.y - origin.y), color: ink.color)
                case "label":
                    Self.label(&c, ink.text ?? "", near: r, size: size, color: ink.color)
                case "text":
                    c.draw(c.resolve(Text(ink.text ?? "").font(Theme.Typography.headline).foregroundColor(ink.color)),
                           at: CGPoint(x: r.midX, y: r.midY))
                default:  // rect (inspect)
                    c.stroke(Path(roundedRect: r, cornerRadius: 6), with: .color(ink.color),
                             style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
            }
        }
        .allowsHitTesting(false)
    }

    static func arrow(_ c: inout GraphicsContext, from a: CGPoint, to b: CGPoint, color: Color) {
        let angle = atan2(b.y - a.y, b.x - a.x), head: CGFloat = 14
        var line = Path()
        line.move(to: a)
        line.addLine(to: CGPoint(x: b.x - cos(angle) * head * 0.6, y: b.y - sin(angle) * head * 0.6))
        c.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        var tip = Path()
        tip.move(to: b)
        tip.addLine(to: CGPoint(x: b.x - cos(angle - .pi / 7) * head, y: b.y - sin(angle - .pi / 7) * head))
        tip.addLine(to: CGPoint(x: b.x - cos(angle + .pi / 7) * head, y: b.y - sin(angle + .pi / 7) * head))
        tip.closeSubpath()
        c.fill(tip, with: .color(color))
    }

    /// A bubble below the target (above it near the bottom edge), kept on screen.
    static func label(_ c: inout GraphicsContext, _ text: String, near r: CGRect, size: CGSize, color: Color) {
        guard !text.isEmpty else { return }
        let t = c.resolve(Text(text).font(Theme.Typography.headline).foregroundColor(.white))
        let m = t.measure(in: CGSize(width: 280, height: 60))
        let w = m.width + 20, h = m.height + 10
        let below = r.maxY + 10 + h < size.height
        let x = min(max(8, r.midX - w / 2), size.width - w - 8)
        let y = below ? r.maxY + 10 : r.minY - 10 - h
        let box = CGRect(x: x, y: y, width: w, height: h)
        c.fill(Path(roundedRect: box, cornerRadius: h / 2), with: .color(color))
        c.draw(t, in: box.insetBy(dx: 10, dy: 5))
    }
}

/// Owns the overlay windows and steps the model at 60 Hz.
public final class OverlayController {
    public let model: BuddyModel
    /// The drawing layer: shapes, ink and the answer card (DrawOverlay.swift).
    public let drawing = DrawOverlayController()
    var panels: [OverlayPanel] = []
    var timer: Timer?
    var observer: NSObjectProtocol?
    /// Where the user left the box; nil: its own place.
    public var savedBox: CGPoint?
    var screens: [CGRect] = []
    var menuBar: CGFloat = 0
    /// The box lets clicks through until then: Handsfree acts under it.
    var throughUntil: Double = 0
    private var wasTyping = false

    public init(model: BuddyModel = BuddyModel()) {
        self.model = model
    }

    public func show() {
        drawing.show()
        rebuild()
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.drawing.rebuild()
                self?.rebuild()
            }
        }
    }

    public func hide() {
        timer?.invalidate()
        timer = nil
        panels.forEach { $0.orderOut(nil) }
        OwnWindows.setTakingClicks([])
        drawing.hide()
    }

    /// Let the model see Handsfree: include the overlay in screen capture.
    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        applySharing()
    }

    /// Recording mode: other apps that capture the screen (the macOS screen
    /// recorder, QuickTime, a call's screen share) see the captions and
    /// pills. The model still does not: Handsfree's own capture leaves its
    /// windows out by filter (Capture.displayFilter), whatever this says.
    public func setVisibleToRecorders(_ on: Bool) {
        visibleToRecorders = on
        applySharing()
    }

    public private(set) var visibleToRecorders = false

    func applySharing() {
        let shared = visibleToCapture || visibleToRecorders
        panels.forEach { $0.sharingType = shared ? .readOnly : .none }
    }

    /// True when the user lets the model see Handsfree: then anything on the
    /// pill can reach the model through a frame.
    public private(set) var visibleToCapture = false

    /// Window numbers to exclude from capture by id (belt and braces).
    public var windowNumbers: [Int] { panels.map(\.windowNumber) }

    /// Put the box where it belongs on the screens there are now.
    public func placeBox() {
        model.placeBox(BoxPlace.home(savedBox, screens: screens, menuBar: menuBar))
    }

    /// Back on the screen, whatever took it off.
    public func raise() {
        for p in panels where !p.isVisible { p.orderFrontRegardless() }
    }

    /// Handsfree is about to click at `p`. Its box is not in the picture the
    /// model sees, so the click has to reach what is under it. Main thread.
    public func letClickThrough(at p: CGPoint) {
        guard model.pillRect?.insetBy(dx: -2, dy: -2).contains(p) == true else { return }
        throughUntil = BuddyModel.now + 1
        OwnWindows.setTakingClicks([])
        panels.forEach { $0.ignoresMouseEvents = true }
    }

    /// The box was typed in: the keyboard goes back to the app you are in.
    /// macOS passes it on only when the window that has it leaves the screen,
    /// so it does, for an instant. False when the box did not have it.
    @discardableResult
    public func giveBackKeyboard() -> Bool {
        model.endTyping()
        guard let p = panels.first(where: { $0.isKeyWindow }) else { return false }
        p.orderOut(nil)
        p.orderFrontRegardless()
        return true
    }

    func rebuild() {
        for p in panels {
            p.orderOut(nil)
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)  // the number may go to another window of ours
        }
        screens = NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            return CGDisplayBounds(id)
        }
        menuBar = NSScreen.screens.first.map { max(0, $0.frame.maxY - $0.visibleFrame.maxY) } ?? 0
        placeBox()
        panels = NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let p = OverlayPanel(screen: screen, displayID: id)
            p.onResignKey = { [weak self] in self?.model.endTyping() }
            let b = CGDisplayBounds(id)
            let host = NSHostingView(rootView: OverlayRootView(model: model, origin: b.origin, size: b.size))
            p.contentView = host
            p.orderFrontRegardless()
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            return p
        }
        applySharing()  // new panels start hidden from capture
    }

    func step() {
        let pointer = Displays.pointer
        model.advance(pointer: pointer)
        model.dragBox(pointer: pointer, pressed: NSEvent.pressedMouseButtons & 1 == 1, screens: screens)
        model.hover(pointer: pointer)
        if wasTyping, !model.typing { giveBackKeyboard() }
        wasTyping = model.typing
        drawing.step(pointer: pointer, now: model.pose.time)
        // Clicks pass through except over a pill.
        let through = model.pose.time < throughUntil && model.confirm == nil
        let pill = through ? nil : model.pillRect?.insetBy(dx: -2, dy: -2)
        // The pill takes clicks once the pointer reaches it, so drive mode
        // treats it as a window on top even while the panel lets clicks through.
        OwnWindows.setTakingClicks(pill.map { [$0] } ?? [])
        let overPill = model.draggingBox || (pill?.contains(pointer) ?? false)
        for p in panels where p.ignoresMouseEvents == overPill {
            p.ignoresMouseEvents = !overPill
        }
    }
}
