import Foundation

/// A meeting Handsfree took notes of, read from its folder
/// (src/handsfree/meeting/record.py writes it). Nothing here changes a file.
public struct PastMeeting: Identifiable, Equatable, Sendable {
    public var folder: URL
    public var title: String
    public var app: String
    public var started: Date
    /// Nil: it was cut short, so there are no notes, only what was heard.
    public var ended: Date?
    public var id: String { folder.lastPathComponent }

    /// One thing somebody said.
    public struct Line: Identifiable, Equatable, Sendable {
        public var id: Int
        public var start: Date
        public var who: String
        public var text: String
    }

    private struct Meta: Decodable {
        var title: String
        var app: String?
        var started: Double
        var ended: Double?
    }

    /// Every meeting in `base`, newest first.
    public static func all(in base: URL) -> [PastMeeting] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return folders.compactMap(read).sorted { $0.started > $1.started }
    }

    static func read(_ folder: URL) -> PastMeeting? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("meeting.json")),
              let m = try? JSONDecoder().decode(Meta.self, from: data) else { return nil }
        return PastMeeting(folder: folder, title: m.title, app: m.app ?? "", started: Date(timeIntervalSince1970: m.started),
                           ended: m.ended.map { Date(timeIntervalSince1970: $0) })
    }

    /// The notes without the title and date on top, which the page shows itself.
    public func notes() -> String? {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("notes.md"), encoding: .utf8) else { return nil }
        let parts = text.components(separatedBy: "\n\n")
        let body = parts.first?.hasPrefix("# ") == true ? parts.dropFirst(2).joined(separator: "\n\n") : text
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What was said, in the order it was. A name found later, or an echo
    /// found out, is a later row with the same id.
    public func lines() -> [Line] {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("transcript.jsonl"), encoding: .utf8) else { return [] }
        struct Row: Decodable {
            var id: Int
            var start: Double?
            var who: String?
            var text: String?
            var dropped: Bool?
        }
        var found: [Int: Line] = [:]
        for raw in text.split(separator: "\n") {
            guard let r = try? JSONDecoder().decode(Row.self, from: Data(raw.utf8)) else { continue }
            if r.dropped == true {
                found[r.id] = nil
            } else if let start = r.start, let said = r.text {
                found[r.id] = Line(id: r.id, start: Date(timeIntervalSince1970: start), who: r.who ?? "Someone", text: said)
            } else if let who = r.who {
                found[r.id]?.who = who
            }
        }
        return found.values.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// Pictures of the slides that were shared, in order.
    public func slides() -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("slides"), includingPropertiesForKeys: nil)) ?? []
        return all.filter { $0.pathExtension == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The notes' Markdown, as far as they use it.
    public enum Block: Equatable, Sendable {
        case heading(String), bullet(String), text(String)
    }

    public static func blocks(_ notes: String) -> [Block] {
        notes.split(separator: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return nil }
            if line.hasPrefix("#") { return .heading(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)) }
            if line.hasPrefix("- ") || line.hasPrefix("* ") { return .bullet(String(line.dropFirst(2))) }
            return .text(line)
        }
    }
}
