import CoreGraphics
import Foundation
import HandsfreeCore

/// Listen-only CGEventTap: tells the session when the user touches the mouse
/// or keyboard (stop, NACK) and when Esc is pressed twice (stop everything).
/// It never modifies or blocks events. Events Handsfree posts carry
/// `Handsfree.eventTag` and are ignored.
public final class UserInputTap {
    public var onDecision: ((InputArbiter.Decision, ObservedInput) -> Void)?
    /// Every Esc the user presses (not ours): stops speech and clears ink.
    public var onEscape: (() -> Void)?
    /// Tab, pressed by the user with no modifier held, while Handsfree is
    /// asking for a confirmation: true when it was taken as the "yes" (the
    /// same as pressing Now). The key is then not read as the user taking
    /// over. Listen-only, so the app in front still gets the Tab. A Tab
    /// Handsfree itself posts carries its tag and never gets here.
    public var onConfirmKey: (() -> Bool)?
    public static let confirmKeyCode: UInt16 = 48  // Tab
    /// Off without a rebuild: `defaults write ai.handsfree.harness confirmWithTab -bool false`.
    public static var confirmWithTab: Bool {
        UserDefaults.standard.object(forKey: "confirmWithTab") as? Bool ?? true
    }
    /// The global approve shortcut (Settings > Shortcuts), nil when off. The
    /// app registers it; here its keys are only kept from reading as the user
    /// taking over, which would cancel the very task being approved.
    public static var approveShortcut: Shortcut? = Shortcut.defaultApprove
    /// Handsfree's own global shortcuts: never part of a job the user shows.
    public static var ownShortcuts: Set<Shortcut> = []
    /// Every event of the user as it is, on the main thread (DemonstrationRecorder).
    var onEvent: ((CGEventType, CGEvent) -> Void)?
    /// Is a confirmation showing?
    public var confirmOpen: () -> Bool = { false }
    /// Letting go of the keys comes just after the approval: still not a takeover.
    static let approveReleaseSeconds = 1.5
    private var approveKeysUntil = -Double.infinity

    /// Only the shortcut's own keys, and only while a confirmation shows or
    /// just after it. Every other key and the mouse still take over.
    private func isApproving(_ input: ObservedInput) -> Bool {
        guard !input.isOurs, let s = Self.approveShortcut else { return false }
        if confirmOpen() { approveKeysUntil = input.time + Self.approveReleaseSeconds }
        guard input.time <= approveKeysUntil else { return false }
        switch input.kind {
        case .flagsChanged:
            guard let f = input.flags else { return false }
            return Shortcut.modifiers(fromFlags: f).isSubset(of: s.modifiers)
        case .keyDown:
            return input.keyCode == s.keyCode && Shortcut.modifiers(fromFlags: arbiter.lastFlags) == s.modifiers
        default:
            return false
        }
    }
    /// Whether the session is planning or running a command the user can interrupt.
    public var agentBusy: () -> Bool = { false }
    public private(set) var arbiter = InputArbiter()
    public private(set) var error: String?
    let clock: SessionClock
    var tap: CFMachPort?
    var source: CFRunLoopSource?

    public init(clock: SessionClock) { self.clock = clock }

    public static let mask: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    }()

    /// Reduce a CGEvent to what the arbiter needs. Pure; tests feed synthetic events.
    public static func observe(_ type: CGEventType, _ event: CGEvent, time: Double) -> ObservedInput? {
        let kind: ObservedInput.Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .mouseUp
        case .mouseMoved: kind = .mouseMove
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .mouseDrag
        case .scrollWheel: kind = .scroll
        default: return nil
        }
        let isKey = kind == .keyDown || kind == .keyUp || kind == .flagsChanged
        let code = (kind == .keyDown || kind == .keyUp) ? UInt16(event.getIntegerValueField(.keyboardEventKeycode)) : nil
        let p = isKey ? nil : Optional(event.location)
        let flags = kind == .flagsChanged ? Optional(event.flags.rawValue & modifierMask) : nil
        return ObservedInput(kind: kind, keyCode: code, userData: event.getIntegerValueField(.eventSourceUserData), time: time,
                             x: p.map { Double($0.x) }, y: p.map { Double($0.y) }, flags: flags)
    }

    /// The device-independent modifier bits: caps lock, shift, control,
    /// option, command and fn. Side (left/right) and coalescing bits are left
    /// out, so a remapper's virtual keyboard reporting the same modifiers
    /// counts as the same state (#371).
    public static let modifierMask: UInt64 = (CGEventFlags.maskAlphaShift.rawValue | CGEventFlags.maskShift.rawValue
        | CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskCommand.rawValue
        | CGEventFlags.maskSecondaryFn.rawValue)

    /// How much pointer motion counts as the user taking over.
    public var tolerance: PointerTolerance = .standard {
        didSet { arbiter.apply(tolerance) }
    }

    /// Feed one event through the arbiter (also used by tests).
    @discardableResult
    public func handle(_ input: ObservedInput) -> InputArbiter.Decision {
        if input.kind == .keyDown, input.keyCode == 53, !input.isOurs { onEscape?() }
        if isApproving(input) { return arbiter.observe(input, agentBusy: false) }
        let plain = arbiter.lastFlags & ~CGEventFlags.maskAlphaShift.rawValue == 0
        if input.kind == .keyDown, input.keyCode == Self.confirmKeyCode, !input.isOurs, plain,
           onConfirmKey?() == true {
            return .ignore
        }
        let d = arbiter.observe(input, agentBusy: agentBusy())
        if d != .ignore { onDecision?(d, input) }
        return d
    }

    public func resetKillSwitch() { arbiter.killSwitch.reset() }

    /// Install on the main run loop. Needs Accessibility or Input Monitoring;
    /// returns false (and sets `error`) when the system refuses.
    @discardableResult
    public func start() -> Bool {
        let ref = Unmanaged.passUnretained(self).toOpaque()
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<UserInputTap>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if let o = UserInputTap.observe(type, event, time: me.clock.now()) {
                if !o.isOurs { me.onEvent?(type, event) }
                me.handle(o)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: Self.mask, callback: cb, userInfo: ref)
        else {
            error = "cannot create the input tap (grant Accessibility or Input Monitoring)"
            return false
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    public func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        source = nil
    }
}
