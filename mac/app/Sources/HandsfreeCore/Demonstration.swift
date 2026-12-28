import Foundation

/// What is kept of a job the user shows by doing it once ("watch me do this"),
/// decided without touching the screen. `DemonstrationRecorder` (HandsfreeClient)
/// reads the controls; the engine makes a skill of the steps.
public enum Demonstration {
    /// Nothing is seen in these: terminals, where every line can run or hold a
    /// key, and password managers.
    static let closedApps: [String] = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty",
        "com.github.wez.wezterm", "com.mitchellh.ghostty", "co.zeit.hyper", "org.tabby",
        "com.1password.", "com.agilebits.", "com.apple.passwords", "com.apple.keychainaccess", "com.bitwarden.", "com.dashlane.",
        "com.lastpass.", "org.keepassxc.", "me.proton.pass", "in.sinew.enpass", "com.apple.securityagent", "com.apple.loginwindow",
    ]

    public static func isClosed(bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        return closedApps.contains { id.hasPrefix($0) }
    }

    /// A document longer than this is not read: that it was written in is all that counts.
    public static let longText = 5000

    /// What typing changed in a field. `value` is what it says now, or with
    /// `added` only what was put into the text that was there. nil: nothing new.
    public struct Edit: Equatable, Sendable {
        public var value: String
        public var added: Bool
        public init(value: String, added: Bool) {
            self.value = value
            self.added = added
        }
    }

    public static func edit(from before: String, to now: String) -> Edit? {
        guard now != before else { return nil }
        let old = Array(before), new = Array(now)
        if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, new.count > old.count {
            var head = 0
            while head < old.count, old[head] == new[head] { head += 1 }
            var tail = 0
            while tail < old.count - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
            if head + tail == old.count { return Edit(value: String(new[head ..< new.count - tail]), added: true) }
        }
        return Edit(value: now, added: false)
    }

    public enum KeyUse: Equatable, Sendable {
        /// Letters: the field is read afterwards, the key itself is not noted.
        case typing
        /// Return, or a shortcut: a step of its own, as `press` writes it.
        case step(String)
        /// Moves on to another field.
        case leaves
        case nothing
    }

    /// Shortcuts that only move text about: what the field says in the end counts.
    static let quiet: Set<String> = ["a", "c", "v", "x", "z"]
    static let names: [UInt16: String] = {
        var out: [UInt16: String] = [:]
        for (name, code) in Keys.codes where !Keys.isModifier(name) && name != "+" { out[code] = name }
        return out
    }()

    /// What a key press means for the demonstration. `own`: Handsfree's own shortcuts.
    public static func use(keyCode: UInt16, modifiers: Set<Shortcut.Modifier>, own: Set<Shortcut> = []) -> KeyUse {
        if own.contains(Shortcut(keyCode: keyCode, modifiers: modifiers)) { return .nothing }
        guard let name = names[keyCode] ?? (keyCode == 76 ? "return" : nil) else { return modifiers.contains(.cmd) ? .nothing : .typing }
        if modifiers.contains(.cmd) || modifiers.contains(.control) {
            if modifiers == [.cmd], quiet.contains(name) { return .typing }
            if modifiers == [.cmd, .shift], name == "z" || name == "v" { return .typing }
            // Going to another app, and Spotlight: which app is used next shows by itself.
            if name == "space" || name == "tab" { return .nothing }
            return .step((modifiers.sorted().map(\.rawValue) + [name]).joined(separator: "+"))
        }
        switch name {
        case "return": return modifiers.isEmpty ? .step("return") : .typing
        case "tab": return .leaves
        case "escape", "capslock", "volumeup", "volumedown", "mute", "left", "right", "up", "down", "pageup", "pagedown", "home", "end":
            return .nothing
        default: return .typing
        }
    }

    /// The name the engine's element tables use: AXTextField is textfield.
    public static func role(_ ax: String) -> String {
        (ax.hasPrefix("AX") ? String(ax.dropFirst(2)) : ax).lowercased().filter { $0.isASCII && $0.isLetter }
    }

    /// One line, at most `limit` characters.
    public static func line(_ text: String, _ limit: Int = 160) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
    }

    /// The text nearest to a control without a name: on its line first, then above it.
    public static func beside(_ control: CGRect, _ texts: [(text: String, frame: CGRect)]) -> String? {
        var best: (String, CGFloat)?
        for t in texts where !t.text.isEmpty {
            let f = t.frame
            let shared = min(control.maxY, f.maxY) - max(control.minY, f.minY)
            var far: CGFloat
            if shared > 0.5 * min(control.height, f.height) {
                far = max(f.minX - control.maxX, control.minX - f.maxX, 0)
            } else if control.minY >= f.maxY - 5, min(control.maxX, f.maxX) > max(control.minX, f.minX) {
                far = 1.5 * (control.minY - f.maxY)
            } else {
                continue
            }
            far = max(0, far)
            if far < 300, far < best?.1 ?? .infinity { best = (t.text, far) }
        }
        return best?.0
    }
}
