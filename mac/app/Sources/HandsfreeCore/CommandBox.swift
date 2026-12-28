import CoreGraphics
import Foundation

/// Where Handsfree's window opens, and whether its shortcut works. The window
/// also opens from the menu-bar icon, and when Handsfree is opened again from
/// the Dock, Finder or Spotlight (macOS can hide the icon behind the notch).
public enum CommandBox {
    /// Why the open shortcut cannot work on this Mac, in plain words; nil
    /// when it can. `systemHeld`: macOS itself acts on it (an input-source
    /// shortcut, `SystemShortcuts.holds`). `registered`: false when another
    /// app already holds it. Checked every time the shortcuts are registered.
    public static func openShortcutProblem(open: Shortcut?, talk: Shortcut, stop: Shortcut?,
                                           systemHeld: Bool, registered: Bool = true) -> String? {
        guard let open else { return nil }
        let fix = "Pick another in Settings > Shortcuts > Open Handsfree."
        if open == talk { return "\(open.display) is your talk shortcut, so it cannot also open Handsfree. \(fix)" }
        if open == stop { return "\(open.display) is your stop shortcut, so it cannot also open Handsfree. \(fix)" }
        if systemHeld { return "\(open.display) switches the keyboard input source on this Mac. \(fix)" }
        if !registered { return "\(open.display) is already used by another app. \(fix)" }
        return nil
    }

    // Placement (public #1007, #854). Every rect is in AppKit screen
    // coordinates (origin bottom-left of the main display; a display above
    // it has y above its height). `visibleFrame` is NSScreen.visibleFrame:
    // the screen without the menu bar (and the notch strip beside it) and
    // without the Dock.

    /// `frame` moved the least to lie fully inside the visible frame; made
    /// smaller only when it is larger than the visible frame, keeping its top
    /// edge.
    public static func clamped(_ frame: CGRect, to v: CGRect) -> CGRect {
        let w = min(frame.width, v.width), h = min(frame.height, v.height)
        let x = min(max(frame.minX, v.minX), v.maxX - w)
        let top = min(max(frame.maxY, v.minY + h), v.maxY)
        return CGRect(x: x, y: top - h, width: w, height: h)
    }

    /// The visible frame of the display the window opens on: the one
    /// the pointer is on, else the first in `screens` (NSScreen.screens
    /// lists the primary display, the one at the origin, first). `screens`
    /// pairs each display's frame with its visible frame.
    public static func visibleFrame(at pointer: CGPoint, screens: [(frame: CGRect, visible: CGRect)]) -> CGRect? {
        // Every edge counts as on the display: NSEvent.mouseLocation can sit
        // on a top or right edge, which CGRect.contains leaves out. Where two
        // displays touch, the one listed first wins.
        let on = screens.first { s in
            s.frame.minX <= pointer.x && pointer.x <= s.frame.maxX && s.frame.minY <= pointer.y && pointer.y <= s.frame.maxY
        }
        return (on ?? screens.first)?.visible
    }
}
