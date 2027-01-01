import Foundation

/// The apps Private mode shares: one or more, by the name macOS shows for
/// them. Pure, so the rules that keep every other app out are testable.
public enum SharedApps {
    /// As many as the engine keeps notes for (app_notes.py MAX_APPS).
    public static let limit = 10

    /// Trimmed, each app once (upper and lower case count as the same), at most `limit`.
    public static func clean(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in names where out.count < limit {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            out.append(name)
        }
        return out
    }

    public static func contains(_ names: [String], _ name: String) -> Bool {
        names.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Ticked or unticked in the list. The order they were picked in stays.
    public static func toggle(_ name: String, in names: [String]) -> [String] {
        contains(names, name) ? names.filter { $0.caseInsensitiveCompare(name) != .orderedSame } : clean(names + [name])
    }

    /// What was saved. `legacy`: the one app versions before the list kept.
    public static func stored(_ names: [String]?, legacy: String?) -> [String] {
        clean(names ?? legacy.map { [$0] } ?? [])
    }

    /// The list Settings shows: running apps, after picked ones that are not running.
    public static func listed(running: [String], picked: [String]) -> [String] {
        picked.filter { !contains(running, $0) } + running
    }

    /// "Safari", "Safari and Notes", "Safari, Notes and Mail"; nil for none.
    public static func phrase(_ names: [String]) -> String? {
        guard let last = names.last else { return nil }
        guard names.count > 1 else { return last }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Short enough for the menu bar: up to two names, then how many.
    public static func short(_ names: [String]) -> String? {
        names.count > 2 ? "\(names.count) apps" : phrase(names)
    }

    // MARK: - Which process

    /// One running app as macOS lists it.
    public struct Running: Equatable, Sendable {
        public var pid: Int32
        public var name: String?
        public var bundle: String?
        /// Has a Dock icon (not a helper or an agent).
        public var regular: Bool
        public init(pid: Int32, name: String?, bundle: String?, regular: Bool = true) {
            self.pid = pid
            self.name = name
            self.bundle = bundle
            self.regular = regular
        }
    }

    /// The process a shared app means. `bundle`: the bundle id it had when it
    /// was picked; then only that app counts, whatever others call themselves.
    /// Without one the name decides, and two different apps of one name are
    /// no answer: nil, so nothing is captured rather than the wrong one.
    public static func match(_ name: String, bundle: String?, running: [Running]) -> Int32? {
        func same(_ a: String?, _ b: String) -> Bool { a.map { $0.caseInsensitiveCompare(b) == .orderedSame } ?? false }
        if let bundle { return running.first { same($0.bundle, bundle) }?.pid }
        if let hit = running.first(where: { same($0.bundle, name) }) { return hit.pid }
        var hits = running.filter { same($0.name, name) }
        if hits.contains(where: \.regular) { hits = hits.filter(\.regular) }
        let apps = Set(hits.map { $0.bundle?.lowercased() ?? "pid \($0.pid)" })
        return apps.count == 1 ? hits.first?.pid : nil
    }

    /// The shared process input goes to: the first of `wanted` that is shared.
    /// Several shared and none of them wanted: nil, never a guess.
    public static func active(_ shared: [Int32], wanted: [Int32?]) -> Int32? {
        for case let pid? in wanted where shared.contains(pid) { return pid }
        return shared.count == 1 ? shared.first : nil
    }

    /// The shared app whose window shows at a point of the picture. Windows
    /// of other apps are not in the picture, so they are looked through; this
    /// is only for input posted to that app's own process, never for a click
    /// that lands on whatever is on top.
    public static func owner(atX x: Double, y: Double, stack: [StackedWindow]) -> Int32? {
        stack.first { $0.isTarget && $0.contains(x, y) }?.pid
    }

    /// The process that takes the last press of `planned` (it comes forward).
    public static func pressed(_ planned: [OSEvent], stack: [StackedWindow], pointer: (x: Double, y: Double)) -> Int32? {
        guard let e = planned.last(where: { $0.kind == .mouseDown }) else { return nil }
        let x = e.x ?? pointer.x, y = e.y ?? pointer.y
        return stack.first { $0.contains(x, y) }?.pid
    }

    /// Only `pid`'s windows of `stack` count as the target (an element's click
    /// may land in that element's app only, not in another shared one).
    public static func narrowed(_ stack: [StackedWindow], to pid: Int32) -> [StackedWindow] {
        stack.map { w in
            var w = w
            w.isTarget = w.isTarget && w.pid == pid
            return w
        }
    }
}
