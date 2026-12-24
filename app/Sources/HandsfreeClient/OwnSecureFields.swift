import AppKit
import ApplicationServices

/// Password fields in Handsfree's own windows, read from AppKit on the main
/// thread. Asking Accessibility about our own process runs SwiftUI's code on
/// the calling thread: from the capture queues that raced the main thread, and
/// the app froze (main waiting for SwiftUI's lock) or crashed.
enum OwnSecureFields {
    /// The focused element of our app, for the frame check. Asks main and
    /// waits at most `limit`; a busy main is `unknown`, so the frame is held.
    static func focused(limit: Double = 0.08) -> SecureFieldMask.FocusedField {
        if Thread.isMainThread { return MainActor.assumeIsolated { focusedOnMain() } }
        let done = DispatchSemaphore(value: 0)
        let box = Prober.Box()
        DispatchQueue.main.async {
            box.value = MainActor.assumeIsolated { focusedOnMain() }
            done.signal()
        }
        return done.wait(timeout: .now() + limit) == .success ? box.value : .unknown
    }

    @MainActor static func focusedOnMain() -> SecureFieldMask.FocusedField {
        // The field being typed in is its window's field editor; its delegate is the field.
        guard let editor = (NSApp as NSApplication?)?.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSSecureTextField else { return .none }
        guard let r = rect(of: field) else { return .noBounds }
        return .secure(r)
    }

    /// Every password field shown in our windows, in Quartz points.
    @MainActor static func all() -> [CGRect] {
        var out: [CGRect] = []
        for w in (NSApp as NSApplication?)?.windows ?? [] where w.isVisible {
            var stack = [w.contentView].compactMap { $0 }
            while let v = stack.popLast() {
                if let field = v as? NSSecureTextField, !field.isHiddenOrHasHiddenAncestor, let r = rect(of: field) {
                    out.append(r)
                }
                stack += v.subviews
            }
        }
        return out
    }

    @MainActor private static func rect(of view: NSView) -> CGRect? {
        guard let w = view.window, let main = NSScreen.screens.first else { return nil }
        let r = w.convertToScreen(view.convert(view.bounds, to: nil))
        guard r.width > 0, r.height > 0 else { return nil }
        return CGRect(x: r.minX, y: main.frame.maxY - r.maxY, width: r.width, height: r.height)
    }

    /// False for an element of our own process off the main thread: reading
    /// it there is what froze and crashed the app.
    static func maySafelyRead(_ el: AXUIElement) -> Bool {
        if Thread.isMainThread { return true }
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) != .success || pid != getpid()
    }
}
