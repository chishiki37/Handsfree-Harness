import AppKit
import HandsfreeCore

/// Sees a job the user shows by doing it once, as steps the engine can keep:
/// which control was used, by its name, and what a field says after typing.
///
/// It runs only while the engine says `watching` (after "watch me do this").
/// It listens to the same input tap as Esc twice, and changes nothing. Keys
/// are never noted: they only say when to read the field. A password field is
/// reported as one, unread; terminals, password managers and Handsfree's own
/// windows are left out. In Private mode only the shared apps are seen.
///
/// Controls are read on a queue of its own, so a slow app never holds up
/// input. Every element read belongs to an app with another pid than ours
/// (our own windows are never read through Accessibility off the main thread).
final class DemonstrationRecorder: @unchecked Sendable {
    private let send: (WatchStep) -> Void
    /// Private mode: the only processes whose controls may be read.
    private let only: () -> Set<pid_t>
    private let bound: Bool
    private let work = DispatchQueue(label: "handsfree.watch")
    /// Main thread: the input tap's side.
    private var pressedAt: CGPoint?
    private var on = false

    // On `work`.
    private var running = false
    private var pending: WatchStep?
    private var field: Field?
    private var serial = 0
    private var readDue = false

    /// The field being typed in.
    private struct Field {
        let node: AXNode
        let id: Int
        let step: WatchStep
        var before: String
        var sent: Demonstration.Edit?
        /// Password field or long document: said once, never read.
        var closed: Bool
    }

    /// `only` is asked on the main thread. `bound`: Private mode, where no answer means nothing may be read.
    init(bound: Bool, only: @escaping () -> Set<pid_t>, send: @escaping (WatchStep) -> Void) {
        self.bound = bound
        self.only = only
        self.send = send
    }

    func start() {
        guard !on else { return }
        on = true
        pressedAt = nil
        guard AXPermission.trusted else {
            on = false
            send(WatchStep("blind"))
            return
        }
        work.async {
            self.running = true
            self.pending = nil
            self.field = nil
        }
        // What the field in front says before anything is typed.
        settle(after: 0)
    }

    func stop() {
        guard on else { return }
        on = false
        work.async {
            self.running = false
            self.pending = nil
            self.field = nil
        }
    }

    // MARK: - From the input tap (main thread)

    /// A mouse or key event of the user. Ones Handsfree posted never get here.
    func saw(_ type: CGEventType, _ event: CGEvent) {
        guard on else { return }
        switch type {
        case .leftMouseDown:
            let p = event.location, double = event.getIntegerValueField(.mouseEventClickState) == 2
            pressedAt = p
            // Read now: a press can close what it was on.
            look(at: p) { me, target in
                me.leave()
                me.pending = target.flatMap { me.control(at: p, in: $0, double: double) }
            }
        case .leftMouseUp:
            guard let from = pressedAt else { return }
            pressedAt = nil
            let p = event.location
            let dragged = hypot(p.x - from.x, p.y - from.y) > 24
            look(at: p) { me, target in
                let step = me.pending
                me.pending = nil
                if !dragged {
                    if let step { me.report(step) }
                } else if let target, let item = me.control(at: p, in: target, double: false), item.role == "menuitem" {
                    // Pressed on the menu's title, let go on the item.
                    if step?.role == "menubaritem", let step { me.report(step) }
                    me.report(item)
                }
            }
            settle(after: 0.15)  // the field the click went into
        case .keyDown:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let mods = Shortcut.modifiers(fromFlags: event.flags.rawValue)
            switch Demonstration.use(keyCode: code, modifiers: mods, own: UserInputTap.ownShortcuts) {
            case .nothing: break
            case .typing: settle(after: 0.06)
            case .leaves: settle(after: 0.12)
            case .step(let keys):
                inFront { me, target in
                    guard let target else { return }
                    me.leave()
                    me.report(WatchStep("key", app: target.name, keys: keys))
                }
                settle(after: 0.3)
            }
        default: break
        }
    }

    // MARK: - Which app

    private struct Target {
        let pid: pid_t
        let name: String
    }

    /// Main thread. nil: an app nothing is seen in.
    private func target(_ app: NSRunningApplication?) -> Target? {
        guard let app, app.processIdentifier != getpid(), !Demonstration.isClosed(bundleID: app.bundleIdentifier) else { return nil }
        if bound, !only().contains(app.processIdentifier) { return nil }
        return Target(pid: app.processIdentifier, name: app.localizedName ?? "")
    }

    private func inFront(_ then: @escaping (DemonstrationRecorder, Target?) -> Void) {
        let t = target(Apps.frontmost)
        work.async { if self.running { then(self, t) } }
    }

    private func look(at p: CGPoint, _ then: @escaping (DemonstrationRecorder, Target?) -> Void) {
        let t = Self.owner(at: p).flatMap { target(NSRunningApplication(processIdentifier: $0)) }
        work.async { if self.running { then(self, t) } }
    }

    /// The app whose window takes a click there; nil for Handsfree's own.
    static func owner(at p: CGPoint) -> pid_t? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let own = OwnWindows.snapshot()
        return owner(at: p, rows: rows, own: getpid(), clickThrough: own.clickThrough, takingClicks: own.takingClicks,
                     front: Apps.frontmost?.processIdentifier)
    }

    /// `rows`: CGWindowListCopyWindowInfo, front to back. The menu bar belongs
    /// to the system: a press there is for the app in front.
    static func owner(at p: CGPoint, rows: [[String: Any]], own: pid_t, clickThrough: Set<Int>, takingClicks: [CGRect], front: pid_t?) -> pid_t? {
        for w in rows {
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.contains(p),
                  (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0
            else { continue }
            if pid == own {
                let number = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
                if clickThrough.contains(number), !takingClicks.contains(where: { $0.contains(p) }) { continue }
                return nil
            }
            if w[kCGWindowOwnerName as String] as? String == "Window Server" { return front }
            return pid
        }
        return front  // the desktop
    }

    // MARK: - Reading controls (work queue)

    private func report(_ step: WatchStep) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.on else { return }
            self.send(step)
        }
    }

    private static func root(_ pid: pid_t) -> AXNode {
        let n = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(n.element, 0.5)
        return n
    }

    /// The control a press at `p` is for: the icon or the words inside a button stand for the button.
    private func control(at p: CGPoint, in target: Target, double: Bool) -> WatchStep? {
        guard let hit = Self.root(target.pid).element(at: p), hit.pid == target.pid else { return nil }
        let wanted = AXNode.textRoles.union(AXNode.pressRoles).union(["AXRow", "AXCell"])
        var n: AXNode? = hit, found: AXNode?
        for _ in 0 ..< 7 {
            guard let node = n, !["AXWindow", "AXApplication", "AXWebArea", "AXSheet"].contains(node.role) else { break }
            if wanted.contains(node.role) {
                found = node
                break
            }
            n = node.parent
        }
        let node = found ?? hit
        if found == nil, ["AXWindow", "AXApplication", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXSheet", ""].contains(node.role) { return nil }
        if node.isSecure { return nil }  // seen as a field once the cursor is in it
        var s = describe(node, in: target)
        s.kind = "click"
        if double { s.double = true }
        return s
    }

    private func describe(_ node: AXNode, in target: Target) -> WatchStep {
        let role = AXSearch.reportedRole(role: node.role, subrole: node.subrole)
        let name = Self.name(of: node)
        var s = WatchStep("click", app: target.name, role: Demonstration.role(role), name: name.isEmpty ? nil : name)
        if node.role != "AXRow", let row = Self.ancestor(node, role: "AXRow") {
            let says = Demonstration.line(Self.texts(row, limit: 60).map(\.text).filter { $0 != name }.joined(separator: ", "))
            if !says.isEmpty, node.role != "AXCell" || name.isEmpty { s.row = says }
        }
        if name.isEmpty, let frame = node.frame, let around = node.parent {
            let near = Self.texts(around, limit: 80) + (around.parent.map { Self.texts($0, limit: 80) } ?? [])
            s.near = Demonstration.beside(frame, near).map { Demonstration.line($0, 80) }
        }
        return s
    }

    private static func name(of n: AXNode) -> String {
        var names = [n.title, n.label]
        if n.isText { names += [n.string("AXPlaceholderValue") ?? ""] }
        if let label = n.node(kAXTitleUIElementAttribute) { names.append(label.value ?? label.title) }
        if ["AXStaticText"].contains(n.role) { names.insert(n.value ?? "", at: 0) }
        if ["AXRow", "AXCell", "AXLink", "AXButton"].contains(n.role) {
            names.append(texts(n, limit: 40).prefix(3).map(\.text).joined(separator: ", "))
        }
        return names.lazy.map { Demonstration.line($0) }.first { !$0.isEmpty } ?? ""
    }

    private static func ancestor(_ n: AXNode, role: String) -> AXNode? {
        var up = n.parent
        for _ in 0 ..< 7 {
            guard let node = up else { return nil }
            if node.role == role { return node }
            up = node.parent
        }
        return nil
    }

    /// The words shown under `n`, never what a field holds.
    private static func texts(_ n: AXNode, limit: Int) -> [(text: String, frame: CGRect)] {
        var out: [(text: String, frame: CGRect)] = []
        var stack: [AXNode] = Array(n.children.reversed())
        var seen = 0
        while let c = stack.popLast(), seen < limit {
            seen += 1
            if c.role == "AXStaticText" {
                let t = Demonstration.line(c.value ?? c.title, 80)
                if !t.isEmpty { out.append((t, c.frame ?? .zero)) }
            } else if !c.isText {
                stack.append(contentsOf: c.children.reversed())
            }
        }
        return out
    }

    // MARK: - What a field says

    /// Read the field with the cursor a moment from now, once for many keys.
    private func settle(after delay: Double) {
        inFront { me, target in
            guard !me.readDue else { return }
            me.readDue = true
            me.work.asyncAfter(deadline: .now() + delay) {
                me.readDue = false
                if me.running { me.read(target) }
            }
        }
    }

    private func read(_ target: Target?) {
        guard let target, let node = Self.root(target.pid).focused, node.pid == target.pid, node.isText else {
            field = nil
            return
        }
        if let f = field, CFEqual(f.node.element, node.element) {
            update()
            return
        }
        field = nil
        serial += 1
        var step = describe(node, in: target)
        step.kind = "type"
        step.field = serial
        if node.isSecure {
            step.secret = true
            report(step)
            field = Field(node: node, id: serial, step: step, before: "", sent: nil, closed: true)
            return
        }
        let long = (node.string(kAXNumberOfCharactersAttribute).flatMap { Int($0) } ?? 0) > Demonstration.longText
        field = Field(node: node, id: serial, step: step, before: long ? "" : node.value ?? "", sent: nil, closed: false)
    }

    /// The field again: tell the engine when it says something else.
    private func update() {
        guard var f = field, !f.closed else { return }
        if (f.node.string(kAXNumberOfCharactersAttribute).flatMap { Int($0) } ?? 0) > Demonstration.longText {
            var step = f.step
            step.long = true
            report(step)
            f.closed = true
            field = f
            return
        }
        guard let now = f.node.value else { return }
        let edit = Demonstration.edit(from: f.before, to: now)
        guard edit != f.sent else { return }
        f.sent = edit
        field = f
        var step = f.step
        step.value = String((edit?.value ?? "").prefix(2000))  // back to what it was: no step
        step.add = edit?.added == true ? true : nil
        report(step)
    }

    /// Before a press or Return: the last letters, then the field is done.
    /// One that is empty by now was sent (a chat): what it said before counts.
    private func leave() {
        if let f = field, !f.closed, !(f.node.value ?? "").isEmpty { update() }
        field = nil
    }
}
