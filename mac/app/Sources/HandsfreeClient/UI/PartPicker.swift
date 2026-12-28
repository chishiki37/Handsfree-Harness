import AppKit
import HandsfreeCore

/// Drag a rectangle over the screen, on any display, as with a macOS
/// screenshot. Esc or a click cancels. Handsfree is not made the active app,
/// so the app in front stays in front. Main thread only.
public final class PartPicker {
    private var panels: [Panel] = []
    private var done: ((CGRect?) -> Void)?
    public var picking: Bool { done != nil }

    public init() {}

    /// `done` gets the rectangle in Quartz global points, nil when cancelled.
    public func pick(_ done: @escaping (CGRect?) -> Void) {
        cancel()
        self.done = done
        panels = NSScreen.screens.map { screen in
            let p = Panel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            p.sharingType = .none  // never in a picture
            let v = PickView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.finished = { [weak self] local in
                guard let local else { self?.finish(nil); return }
                // The view's points (bottom-left origin) to Quartz global ones.
                let f = screen.frame, top = CGDisplayBounds(CGMainDisplayID()).height
                self?.finish(CGRect(x: f.minX + local.minX, y: top - (f.minY + local.maxY), width: local.width, height: local.height))
            }
            p.contentView = v
            p.setFrame(screen.frame, display: true)
            p.orderFrontRegardless()
            return p
        }
        // Keys (Esc) go to the one under the pointer.
        let at = NSEvent.mouseLocation
        let key = panels.first { $0.frame.contains(at) } ?? panels.first
        key?.makeKey()
        key?.makeFirstResponder(key?.contentView)
        NSCursor.crosshair.set()
    }

    public func cancel() { finish(nil) }

    private func finish(_ r: CGRect?) {
        guard let done else { return }
        self.done = nil
        panels.forEach { $0.orderOut(nil) }
        panels = []
        NSCursor.arrow.set()
        done(r)
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        /// Input Handsfree posted itself selects nothing.
        override func sendEvent(_ event: NSEvent) {
            if OverlayPanel.dropsInjected(event.type, event.cgEvent) { return }
            super.sendEvent(event)
        }
    }

    private final class PickView: NSView {
        var finished: ((CGRect?) -> Void)?
        private var from: CGPoint?
        private var to: CGPoint?

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == Shortcut.escapeKeyCode { finished?(nil) }
        }

        override func mouseDown(with event: NSEvent) {
            from = convert(event.locationInWindow, from: nil)
            to = from
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            let p = convert(event.locationInWindow, from: nil)
            to = CGPoint(x: min(max(p.x, 0), bounds.maxX), y: min(max(p.y, 0), bounds.maxY))
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            guard let from, let to else { finished?(nil); return }
            finished?(ScreenPart.rect(from: from, to: to))
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.28).setFill()
            bounds.fill()
            guard let from, let to, let r = ScreenPart.rect(from: from, to: to) else { return hint() }
            NSColor.clear.setFill()
            r.fill(using: .copy)
            NSColor.white.setStroke()
            let edge = NSBezierPath(rect: r.insetBy(dx: -1, dy: -1))
            edge.lineWidth = 2
            edge.stroke()
        }

        private func hint() {
            guard from == nil else { return }
            let text = "Drag over the part you want to ask about.  Esc cancels." as NSString
            let look: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.white]
            let size = text.size(withAttributes: look)
            let box = NSRect(x: bounds.midX - size.width / 2 - 16, y: bounds.maxY * 0.8, width: size.width + 32, height: size.height + 18)
            NSColor.black.withAlphaComponent(0.72).setFill()
            NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
            text.draw(at: NSPoint(x: box.minX + 16, y: box.minY + 9), withAttributes: look)
        }
    }
}

/// A dashed frame round the selected part until its question is asked. It
/// lets clicks through and is in no picture. Main thread only.
public final class PartOutline {
    private var panel: NSPanel?

    public init() {}

    public func show(_ rect: CGRect) {
        hide()
        let top = CGDisplayBounds(CGMainDisplayID()).height
        let frame = NSRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height).insetBy(dx: -4, dy: -4)
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.sharingType = .none
        p.contentView = DashView(frame: NSRect(origin: .zero, size: frame.size))
        p.orderFrontRegardless()
        OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
        panel = p
    }

    public func hide() {
        guard let p = panel else { return }
        OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)  // the number may go to another window of ours
        p.orderOut(nil)
        panel = nil
    }

    private final class DashView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let line = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
            line.lineWidth = 3
            NSColor.black.withAlphaComponent(0.45).setStroke()
            line.stroke()
            line.lineWidth = 1.5
            line.setLineDash([6, 4], count: 2, phase: 0)
            NSColor.white.setStroke()
            line.stroke()
        }
    }
}
