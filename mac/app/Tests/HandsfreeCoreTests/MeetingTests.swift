import Foundation
import Testing
@testable import HandsfreeCore

@Suite struct MeetingTests {
    @Test func theMeetingWindowIsOfferedFirstAndOneApiece() {
        let got = MeetingApps.offers([
            (1, "com.tinyspeck.slackmacgap", "Slack", "general - Acme", true),
            (2, "us.zoom.xos", "zoom.us", "Zoom Workplace", true),
            (2, "us.zoom.xos", "zoom.us", "Zoom Meeting", true),
            (3, "com.google.Chrome", "Google Chrome", "News", true),
            (4, "com.google.Chrome", "Google Chrome", "Weekly sync | Microsoft Teams", true),
            (5, "com.apple.TextEdit", "TextEdit", "Meeting notes", true),
        ])
        #expect(got.map(\.pid) == [2, 4, 1])
        #expect(got[0] == MeetingApps.Found(pid: 2, app: "Zoom", title: "Zoom Meeting"))
    }

    @Test func anOpenAppIsNotACall() {
        let got = MeetingApps.offers([
            (1, "com.tinyspeck.slackmacgap", "Slack", "general (Channel) - Acme - Slack", false),
            (2, "com.microsoft.teams2", "Microsoft Teams", "Chat | Meeting notes | Microsoft Teams", false),
            (3, "com.google.Chrome", "Chrome", "Zoom pricing - Google Chrome", false),
            (4, "us.zoom.xos", "zoom.us", "Zoom Workplace", false),
            (5, "us.zoom.xos", "zoom.us", "Zoom Meeting", false),
            (6, "com.microsoft.teams2", "Microsoft Teams", "Weekly sync | Microsoft Teams", true),
        ])
        #expect(Set(got.map(\.pid)) == [5, 6])
    }

    @Test func anAppsHelperRecordsForIt() {
        #expect(MeetingApps.records("com.microsoft.teams2.modulehost", for: "com.microsoft.teams2"))
        #expect(MeetingApps.records("com.google.Chrome.helper", for: "com.google.Chrome"))
        #expect(MeetingApps.records("com.apple.WebKit.GPU", for: "com.apple.Safari"))
        #expect(!MeetingApps.records("com.google.Chrome.helper", for: "com.tinyspeck.slackmacgap"))
        #expect(!MeetingApps.records("com.microsoft.teams2", for: "com.microsoft.teams"))
    }

    @Test func onlyMeetingLinksAreOpened() throws {
        #expect(try MeetingApps.page(for: " https://acme.zoom.us/j/123456?pwd=ab ").get().absoluteString == "https://app.zoom.us/wc/join/123456?pwd=ab")
        #expect(try MeetingApps.page(for: "https://teams.microsoft.com/l/meetup-join/x").get().host == "teams.microsoft.com")
        #expect(try MeetingApps.page(for: "https://app.slack.com/huddle/T1/C1").get().path == "/huddle/T1/C1")
        for bad in ["https://zoom.us.evil.com/j/1", "https://evilzoom.us/j/1", "https://example.com"] {
            #expect(throws: MeetingApps.LinkProblem.notAMeeting) { try MeetingApps.page(for: bad).get() }
        }
        for bad in ["http://zoom.us/j/1", "file:///etc/passwd", "zoom", "https://me:pw@zoom.us/j/1"] {
            #expect(throws: MeetingApps.LinkProblem.notALink) { try MeetingApps.page(for: bad).get() }
        }
    }

    @Test func aBrowsersSoundHelperBelongsToIt() {
        let up: [Int32: Int32] = [10: 1, 11: 10, 12: 11, 20: 1, 21: 20]
        #expect(MeetingApps.family(of: 10, among: [10, 11, 12, 20, 21]) { up[$0] } == [10, 11, 12])
    }
}

/// Past meetings, from folders as the engine writes them.
@Suite struct PastMeetingTests {
    private func folder(_ base: URL, _ name: String, _ files: [String: String]) throws {
        let d = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: d.appendingPathComponent("slides"), withIntermediateDirectories: true)
        for (file, text) in files { try Data(text.utf8).write(to: d.appendingPathComponent(file)) }
    }

    @Test func theyAreListedNewestFirstWithTheirNotesAndWhatWasSaid() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("meetings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try folder(base, "2026-12-25 1430 Weekly sync", [
            "meeting.json": #"{"title": "Weekly sync", "app": "Zoom", "started": 1000.0, "ended": 1600.0}"#,
            "notes.md": "# Weekly sync\n\nFriday, 25 December 2026, 14:30 to 14:40, Zoom\n\n## Summary\nWe agreed.\n\n## Actions\n- **Ana** sends it\n",
            "transcript.jsonl": #"""
            {"id": 1, "start": 1010.0, "end": 1012.0, "side": "them", "who": "Someone", "text": "Hello"}
            {"id": 2, "start": 1005.0, "end": 1006.0, "side": "me", "who": "Me", "text": "Hi"}
            {"id": 3, "start": 1011.0, "end": 1012.0, "side": "me", "who": "Me", "text": "Hello"}
            {"id": 1, "who": "Ana"}
            {"id": 3, "dropped": true}
            """#,
            "slides/00-20-01.jpg": "x",
        ])
        try folder(base, "2026-12-26 0900 Cut short", ["meeting.json": #"{"title": "Cut short", "app": "Teams", "started": 2000.0, "ended": null}"#])
        try folder(base, "something else", ["readme.txt": "no"])

        let all = PastMeeting.all(in: base)
        #expect(all.map(\.title) == ["Cut short", "Weekly sync"])
        #expect(all[0].ended == nil && all[0].notes() == nil && all[0].lines().isEmpty && all[0].slides().isEmpty)
        #expect(all[1].notes() == "## Summary\nWe agreed.\n\n## Actions\n- **Ana** sends it")
        #expect(all[1].lines().map { "\($0.who): \($0.text)" } == ["Me: Hi", "Ana: Hello"])
        #expect(all[1].slides().count == 1)
        #expect(PastMeeting.all(in: base.appendingPathComponent("none")).isEmpty)
    }

    @Test func notesAreReadAsHeadingsAndPoints() {
        #expect(PastMeeting.blocks("## Summary\nWe agreed.\n\n* one\n- two") == [.heading("Summary"), .text("We agreed."), .bullet("one"), .bullet("two")])
    }
}
