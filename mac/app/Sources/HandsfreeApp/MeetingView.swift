import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// Meetings: the ones notes were taken of, with their notes, and the one
/// going on now. A new one starts in its own window (MeetingWizard.swift).
struct MeetingsView: View {
    static let now = "now"

    @ObservedObject var state: AppState
    @ObservedObject var meeting: MeetingModel
    @ViewState private var past: [PastMeeting] = []
    @ViewState private var selection: String?

    init(state: AppState) {
        self.state = state
        meeting = state.meeting
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Meetings").font(T.page).foregroundStyle(P.ink).accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 14)
                if meeting.phase == .off {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(meeting.starting ? "Starting" : "Take notes of a meeting").font(T.caption).foregroundStyle(P.ink2)
                        HStack(spacing: 8) {
                            Button("Online") { state.takeNotes(false) }.buttonStyle(PrimaryButton())
                            Button("In the room") { state.takeNotes(true) }.buttonStyle(SecondaryButton())
                        }
                        .disabled(meeting.starting).opacity(meeting.starting ? 0.5 : 1)
                    }
                    .padding(.horizontal, 14)
                }
                List(selection: $selection) {
                    if meeting.phase != .off {
                        Label("Now", systemImage: "record.circle").font(T.headline).frame(height: 34).tag(Self.now)
                    }
                    ForEach(past) { m in row(m).tag(m.id) }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
            .padding(.top, 12)
            .frame(width: 230)
            Rectangle().fill(P.hairline).frame(width: 1).ignoresSafeArea()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if meeting.phase != .off { selection = Self.now }
            load()
        }
        .onChange(of: meeting.phase) { old, phase in
            if phase == .off {
                load(select: old == .writing ? meeting.folder.map { URL(fileURLWithPath: $0).lastPathComponent } : nil)
            } else if old == .off {
                selection = Self.now
            }
        }
    }

    private func load(select id: String? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let found = PastMeeting.all(in: MeetingModel.base)
            DispatchQueue.main.async {
                past = meeting.phase == .off ? found : found.filter { $0.folder.path != meeting.folder }  // that one is "Now"
                if let id { selection = id }
                let known = past.contains { $0.id == selection } || (selection == Self.now && meeting.phase != .off)
                if !known { selection = past.first?.id }
            }
        }
    }

    private func row(_ m: PastMeeting) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(m.title).font(T.body).lineLimit(1)
            Text(m.started.formatted(.dateTime.day().month(.abbreviated).hour().minute())).font(T.caption).foregroundStyle(P.ink3)
        }
        .frame(height: 36)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var detail: some View {
        if meeting.phase != .off, selection == Self.now {
            MeetingNow(state: state)
        } else if let m = past.first(where: { $0.id == selection }) {
            PastMeetingView(meeting: m).id(m.id)
        } else {
            VStack(spacing: 10) {
                Badge(symbol: "person.2.wave.2.fill", index: 3, size: 44)
                Text("No meetings yet").font(T.title).foregroundStyle(P.ink)
                Note("Handsfree writes down who said what, then a summary, the decisions and the actions. It keeps text and pictures of shared slides, never the sound.")
                    .multilineTextAlignment(.center).frame(maxWidth: 340)
            }
        }
    }
}

/// One past meeting: its notes, what was said, and the slides.
struct PastMeetingView: View {
    enum Tab: String, CaseIterable { case notes = "Notes", transcript = "Transcript", slides = "Slides" }

    let meeting: PastMeeting
    @ViewState private var tab = Tab.notes
    @ViewState private var notes = ""
    @ViewState private var lines: [PastMeeting.Line] = []
    @ViewState private var slides: [URL] = []
    @ViewState private var loaded = false
    @ViewState private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meeting.title).font(T.page).foregroundStyle(P.ink).lineLimit(2).textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                Text(when).font(T.callout).foregroundStyle(P.ink2)
            }
            HStack(spacing: 8) {
                Picker("Show", selection: $tab) {
                    ForEach(tabs, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if tab != .slides {
                    Button(copied ? "Copied" : "Copy", action: copy).buttonStyle(SecondaryButton())
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([meeting.folder]) }.buttonStyle(SecondaryButton())
            }
            ScrollView { page.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 24) }
        }
        .padding(.horizontal, 28).padding(.top, 12)
        .background(P.surface.ignoresSafeArea())
        .onAppear(perform: load)
        .onChange(of: tab) { copied = false }
    }

    private var tabs: [Tab] { slides.isEmpty ? [.notes, .transcript] : Tab.allCases }

    private var when: String {
        var parts = [meeting.started.formatted(date: .abbreviated, time: .shortened)]
        parts.append(meeting.ended.map { formatDuration($0.timeIntervalSince(meeting.started)) } ?? "cut short")
        if !meeting.app.isEmpty { parts.append(meeting.app) }
        return parts.joined(separator: " · ")
    }

    private func load() {
        let m = meeting
        DispatchQueue.global(qos: .userInitiated).async {
            let (n, l, s) = (m.notes() ?? "", m.lines(), m.slides())
            DispatchQueue.main.async { (notes, lines, slides, loaded) = (n, l, s, true) }
        }
    }

    private func copy() {
        let text = tab == .notes ? notes : lines.map { "[\(clock($0.start))] \($0.who): \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(text, forType: .string)
    }

    private func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

    @ViewBuilder private var page: some View {
        switch tab {
        case .notes:
            if loaded, notes.isEmpty {
                Note("There are no notes: the meeting was cut short. What was heard is under Transcript.")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(PastMeeting.blocks(notes).enumerated()), id: \.offset) { _, b in block(b) }
                }
                .textSelection(.enabled)
            }
        case .transcript:
            if loaded, lines.isEmpty { Note("Nothing was heard.") }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(lines) { l in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(clock(l.start)).font(T.mono).foregroundStyle(P.ink3).frame(width: 62, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(l.who).font(T.label).foregroundStyle(P.ink2)
                            Text(l.text).font(T.body).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .textSelection(.enabled)
        case .slides:
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                ForEach(slides, id: \.self) { u in
                    Button { NSWorkspace.shared.open(u) } label: { Slide(url: u) }.buttonStyle(.plain)
                        .accessibilityLabel("Slide at \(u.deletingPathExtension().lastPathComponent)")
                }
            }
        }
    }

    @ViewBuilder private func block(_ b: PastMeeting.Block) -> some View {
        switch b {
        case .heading(let t):
            Text(t).font(T.title).foregroundStyle(P.ink).padding(.top, 8).accessibilityAddTraits(.isHeader)
        case .bullet(let t):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(P.canopy).frame(width: 5, height: 5).offset(y: -2)
                Text(styled(t)).font(T.body).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
            }
        case .text(let t):
            Text(styled(t)).font(T.body).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Bold and italics, but no links: the words came from other people.
    private func styled(_ t: String) -> AttributedString {
        guard var a = try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(t)
        }
        a.link = nil
        return a
    }
}

private struct Slide: View {
    let url: URL
    @ViewState private var picture: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9).fill(P.surfaceSunken)
            if let picture { Image(nsImage: picture).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 9)) }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(P.hairline, lineWidth: 1))
        .onAppear {
            guard picture == nil else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let p = NSImage(contentsOf: url)
                DispatchQueue.main.async { picture = p }
            }
        }
    }
}

/// The meeting going on now.
struct MeetingNow: View {
    @ObservedObject var state: AppState
    @ObservedObject var meeting: MeetingModel
    @ViewState private var question = ""

    init(state: AppState) {
        self.state = state
        meeting = state.meeting
    }

    var body: some View {
        SettingsPage(meeting.title.isEmpty ? "This meeting" : meeting.title) {
            switch meeting.phase {
            case .off: EmptyView()
            case .notice, .tell: MeetingTelling(state: state)
            case .recording: recording
            case .writing: MeetingProgress(title: "Writing the notes", text: "This can take a few minutes after a long meeting. Live keeps working.")
            }
        }
    }

    @ViewBuilder var recording: some View {
        Card {
            HStack(spacing: 10) {
                Circle().fill(P.cutaway).frame(width: 9, height: 9)
                Text("Taking notes").font(T.headline).foregroundStyle(P.ink)
            }
            if !meeting.note.isEmpty { Note(meeting.note, color: P.holdText) }
            Note(meeting.room ? "The microphone and everything this Mac plays go into the notes. Mute the microphone for private remarks; what the Mac plays is still written down." : "Your microphone is part of the notes, also while you are muted in the meeting. Mute Handsfree too when you talk to someone in the room.")
            HStack(spacing: 10) {
                Button(state.muted ? "Unmute my microphone" : "Mute my microphone") { state.toggleMute() }.buttonStyle(SecondaryButton())
                Button("Stop and write the notes") { meeting.stop(state) }.buttonStyle(PrimaryButton())
            }
        }
        Card("Ask about the meeting") {
            CommitField("Your question", prompt: "What did we decide so far?", value: question, width: 420) { q in
                guard !q.isEmpty else { return }
                question = q
                meeting.ask(q, state)
            }
            Note("Press Return. The answer shows as a caption.")
        }
    }
}

struct MeetingProgress: View {
    let title: String
    let text: String

    var body: some View {
        Card {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(title).font(T.headline).foregroundStyle(P.ink)
            }
            Note(text)
        }
    }
}

/// Before anything is recorded: the notice is being posted, or the user tells
/// everyone. In the wizard, and under Meetings when that was closed.
struct MeetingTelling: View {
    @ObservedObject var state: AppState
    @ObservedObject var meeting: MeetingModel

    init(state: AppState) {
        self.state = state
        meeting = state.meeting
    }

    var body: some View {
        if meeting.phase == .tell {
            Card {
                Text("Tell everyone first").font(T.headline).foregroundStyle(P.ink)
                Note(meeting.note)
                HStack(spacing: 10) {
                    Button("Everyone knows") { meeting.told(state) }.buttonStyle(PrimaryButton())
                    Button("Cancel") { meeting.cancel(state) }.buttonStyle(SecondaryButton())
                }
            }
        } else {
            MeetingProgress(title: "Telling everyone", text: "Handsfree is posting in the meeting\u{2019}s chat that notes are being taken. Nothing is recorded yet.")
            Button("Cancel") { meeting.cancel(state) }.buttonStyle(SecondaryButton())
        }
    }
}
