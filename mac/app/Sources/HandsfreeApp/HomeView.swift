import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// Home: how Handsfree works now, what it is doing, and the field to ask in,
/// always at the bottom. The page never scrolls: what it is doing takes the
/// room that is left, and shows less when there is less of it.
struct HomeView: View {
    @ObservedObject var state: AppState
    @FocusState var askFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let note = state.brainNote, state.status != .connected { brainProblem(note) }
            if let offer = state.modelOffer { modelOffer(offer) }
            if let note = state.updateNote { updateNotice(note) }
            HStack(spacing: 10) {
                liveTile
                MeetingTile(state: state)
            }
            quickActions
            modes
            activity.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            composer
        }
        .frame(maxWidth: 720, maxHeight: .infinity)
        .padding(.horizontal, 32).padding(.top, 6).padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .onAppear { DispatchQueue.main.async { askFocused = true } }  // once the window is there
    }

    /// A part of Settings.
    private func openSettings(_ pane: SettingsView.Pane) {
        state.settingsPane = pane
        state.page = .settings
    }

    var statusText: (String, Color) {
        switch state.status {
        case .off: return ("Not connected", P.ink3)
        case .connecting: return ("Connecting", P.hold)
        case .unreachable: return ("Not reachable", P.cutaway)
        case .connected:
            let s = state.menuBarActivity.displayLabel
            return s == .idle ? ("Ready", P.landed) : (s.word, s.dot)
        }
    }

    /// Why the brain is not there, in plain words, with a retry.
    func brainProblem(_ note: String) -> some View {
        let failed: Bool = { if case .unreachable = state.status { return true }; return false }()
        return HStack(alignment: .top, spacing: 8) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.cutaway)
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(note).font(T.callout).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if failed { Button("Retry") { state.connect() }.buttonStyle(LinkButton()) }
        }
        .accessibilityElement(children: .combine)
    }

    /// The selected model cannot do real work (the Demo model, or no key):
    /// say so plainly and offer one click to a model that can.
    func modelOffer(_ offer: ModelChoice.Offer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.hold)
                Text(offer.note).font(T.callout).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 10) {
                Button(offer.title) { if !state.acceptModelOffer() { openSettings(.models) } }.buttonStyle(PrimaryButton())
                if offer.provider != nil {
                    Button("Other models") { openSettings(.models) }.buttonStyle(LinkButton())
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surface))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hold.opacity(0.6), lineWidth: 1))
        .onAppear { if state.chatgptSignIn == .unchecked { state.checkChatGPTPlan() } }
    }

    var header: some View {
        HStack(spacing: 10) {
            Text("What can I do for you?").font(T.page).foregroundStyle(P.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Circle().fill(statusText.1).frame(width: 7, height: 7)
                Text(statusText.0).font(T.caption).foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10).frame(height: 24)
            .background(Capsule().fill(P.surface))
            .overlay(Capsule().strokeBorder(P.hairline, lineWidth: 1))
            .help("What Handsfree is doing now")
            .accessibilityElement(children: .combine)
        }
    }

    private var tips: HomeTips { HomeTips(state.companion) }

    /// What is on or off now, one click each. The microphone is one of them
    /// only in Live; without it you talk from the bar or the field below.
    var quickActions: some View {
        FlowLayout() {
            QuickToggle(state.showWords ? "captions.bubble.fill" : "captions.bubble", "Captions", on: state.showWords,
                        tip: tips.captions(on: state.showWords)) { state.setCaptions(!state.showWords) }
            QuickToggle(state.voiceOn ? "speaker.wave.2.fill" : "speaker.slash", "Read aloud", on: state.voiceOn,
                        tip: tips.voice(on: state.voiceOn, notes: state.meeting.on)) { state.toggleSpeech() }
            QuickToggle("capsule", "Show the bar", on: state.barShown, tip: tips.bar(on: state.barShown, notes: state.meeting.on)) { switchBar() }
            if state.live {  // last, so the others stay where they are
                QuickToggle(state.muted ? "mic.slash" : "mic.fill", "Microphone", on: !state.muted,
                            tip: tips.microphone(live: true, muted: state.muted, listening: false)) { state.toggleMute() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick actions")
    }

    /// Off is the bar's close button, which is not there while notes are taken.
    private func switchBar() {
        if state.barShown, state.meeting.on { state.page = .meetings } else { state.setBar(!state.barShown) }
    }

    /// The running task, else the latest answer; under it the last few tasks,
    /// as many as there is room for.
    var activity: some View {
        VStack(spacing: 14) {
            if let t = state.current {
                now(t).layoutPriority(1)
            } else if let a = state.answer {
                answerCard(a).layoutPriority(1)
            }
            ViewThatFits(in: .vertical) {
                recent(3)
                recent(2)
                recent(1)
                Color.clear.frame(height: 0)
            }
        }
    }

    /// Everything about the next request, at the bottom of the page.
    var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.partSelected { selectedPart } else if state.current == nil { suggestions }
            if let note = state.talkMovedNote ?? state.shortcutNote {
                shortcutNotice(note, dismissable: state.talkMovedNote != nil)
            }
            askField
            if state.status == .connected {
                Text(state.sendingText).font(T.caption).foregroundStyle(P.ink3)
                    .lineLimit(1).truncationMode(.tail).help(state.sendingText)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    var askField: some View {
        HStack(spacing: 8) {
            TextField(state.partSelected ? "Ask about the part you selected" : "Ask Handsfree to do something", text: $state.draft)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(P.ink)
                .focused($askFocused)
                .onSubmit { state.ask(state.draft) }
            if state.draft.trimmingCharacters(in: .whitespaces).isEmpty || state.listening {
                RoundButton(state.listening ? "stop.fill" : "mic.fill", label: state.listening ? "Stop listening" : "Talk",
                            filled: true, size: 36, tip: state.live ? (state.muted ? state.unmuteHint : "Live is on: just talk.") : tips.microphone(live: false, muted: false, listening: state.listening)) {
                    state.listening ? state.stopListening() : state.startListening()
                }
            } else {
                RoundButton("arrow.up", label: "Send", filled: true, size: 36, tip: "Send (Return)") { state.ask(state.draft) }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 6)
        .frame(height: 48)
        .background(Capsule().fill(P.surface))
        .overlay(Capsule().stroke(askFocused ? P.canopy.opacity(0.6) : P.hairline, lineWidth: askFocused ? 1.5 : 1))
    }

    /// The next question is about the part of the screen the user selected.
    var selectedPart: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.dashed").font(.system(size: 11)).foregroundStyle(P.canopy)
            Text("About the part you selected").font(T.caption).foregroundStyle(P.ink2)
            Spacer(minLength: 4)
            Button("Remove") { state.dropPart() }.buttonStyle(LinkButton())
        }
    }

    struct Suggestion: Identifiable {
        let icon: String
        let text: String
        var id: String { text }
    }

    /// The same for everyone for now.
    static let suggested = [
        Suggestion(icon: "safari", text: "Open Safari"),
        Suggestion(icon: "square.on.square", text: "Go to the next tab"),
        Suggestion(icon: "doc.text", text: "Summarize this page"),
        Suggestion(icon: "envelope", text: "Draft a reply to this email"),
        Suggestion(icon: "arrow.down.circle", text: "Find my newest download"),
        Suggestion(icon: "moon", text: "Turn on dark mode"),
    ]

    /// Things to try. A click only fills the field: nothing runs until you send it.
    var suggestions: some View {
        FlowLayout() {
            ForEach(Self.suggested) { s in
                Chip(s.icon, s.text) { fill(s.text) }.help("Puts this in the field. Nothing runs until you send it.")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Things to try")
    }

    private func fill(_ text: String) {
        state.draft = text
        askFocused = true
    }

    /// Above the field: the shortcut was changed for this Mac, or the
    /// chosen one is held by macOS or another app (also in Settings > Shortcuts).
    func shortcutNotice(_ note: String, dismissable: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "keyboard").font(.system(size: 10)).foregroundStyle(P.hold)
            Text(note).font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if dismissable {
                Button("OK") { state.talkMovedNote = nil }.buttonStyle(LinkButton())
            } else {
                Button("Change") { openSettings(.shortcuts) }.buttonStyle(LinkButton())
            }
        }
    }

    /// The opt-in daily check found a newer release: it only tells, the user downloads.
    func updateNotice(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.down.circle").font(.system(size: 10)).foregroundStyle(P.sky)
            Text(note).font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Download…") { state.openUpdate() }.buttonStyle(LinkButton())
            Button("Later") { state.updateNote = nil }.buttonStyle(LinkButton())
        }
        .accessibilityElement(children: .contain)
    }

    /// Live: always-on voice + screen session (README: Live mode). Blue while it is on.
    var liveTile: some View {
        HStack(spacing: 10) {
            Button { switchLive(!state.live) } label: {
                HStack(spacing: 10) {
                    Badge(symbol: "bolt.fill", index: state.live ? ModelJob.live.badge : 5, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(state.live ? "Live is on" : "Live").font(T.headline).foregroundStyle(P.ink)
                        Text(state.muted ? "Muted" : state.live ? (state.liveDetail ?? "Listening and watching") : "Talk while it watches and acts")
                            .font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)  // the switch says it
            if state.live {
                RoundButton("arrow.counterclockwise", label: "New topic", tip: tips.newTopic()) { state.freshTopic() }
            }
            Toggle("", isOn: Binding(get: { state.live }, set: { switchLive($0) }))
                .toggleStyle(CanopySwitch()).labelsHidden().fixedSize()
                .accessibilityLabel("Live mode")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .modifier(Tile(on: state.live))
        .help(tips.liveMode(on: state.live, notes: state.meeting.on))
        .animation(Theme.Motion.snappy, value: state.live)
    }

    /// Notes are taken in Live: while they are, the switch shows them instead
    /// of ending them by a stray click.
    private func switchLive(_ on: Bool) {
        if !on, state.meeting.on { state.page = .meetings } else { state.setLive(on) }
    }

    /// One of these is always picked, with Live on or off.
    var modes: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                Text("How it acts").font(T.label).foregroundStyle(P.ink2).accessibilityAddTraits(.isHeader)
            }
            HStack(spacing: 10) {
                ForEach(InputMode.allCases, id: \.self) { m in modeTile(m) }
            }
            .animation(Theme.Motion.snappy, value: state.mode)
            if BrainLaunch.provider(named: state.provider).scripted, state.mode != .guide {
                Note("The Demo model always runs as a dry run (or Guide): it plans and clicks nothing.")
            }
        }
    }

    func modeTile(_ m: InputMode) -> some View {
        let on = state.mode == m
        let allowed = m != .drive || state.driveConsent
        return Button {
            if allowed { state.mode = m } else { openSettings(.safety) }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Image(systemName: m.icon).font(.system(size: 15, weight: .medium)).foregroundStyle(on ? P.canopy : P.ink2)
                    Spacer(minLength: 0)
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14)).foregroundStyle(on ? P.canopy : P.hairlineStrong)
                }
                .frame(height: 18)
                Text(m.title).font(T.headline).foregroundStyle(P.ink)
                Text(allowed ? m.short : "Allow it in Settings first").font(T.caption).foregroundStyle(P.ink2)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2, reservesSpace: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(Tile(on: on))
        .help(m.note)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(m.title)
        .accessibilityHint(m.note)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { if allowed { state.mode = m } else { openSettings(.safety) } }
    }

    /// The latest answer in words: copy it, or type it into the field you were in.
    func answerCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(text: state.answerIsProblem ? "What happened" : "Answer",
                          trailing: AnyView(Button("Dismiss") { state.answer = nil }.buttonStyle(LinkButton())))
            ViewThatFits(in: .vertical) {  // a long one scrolls in its card
                words(text)
                ScrollView { words(text) }
            }
            HStack(spacing: 8) {
                Button("Copy") { state.copyAnswer() }.buttonStyle(SecondaryButton())
                if !state.answerIsProblem {  // an error is for reading, never for typing into an app
                    Button("Insert") { state.insertAnswer() }.buttonStyle(SecondaryButton())
                        .help("Types the answer into the field you were in, through the safety checks, in the current mode.")
                } else {
                    Button("Copy a report") { state.copyReport() }.buttonStyle(SecondaryButton())
                        .help(DiagnosticReport.contents)
                }
                Spacer()
                if let note = state.answerNote { Text(note).font(T.caption).foregroundStyle(P.ink2) }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .modifier(Tile())
    }

    private func words(_ text: String) -> some View {
        Text(text).font(T.body).foregroundStyle(P.ink).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The running task, with as many of its steps as there is room for.
    func now(_ t: TaskRecord) -> some View {
        ViewThatFits(in: .vertical) {
            now(t, steps: Self.latest(t.steps, 10))
            now(t, steps: Self.latest(t.steps, 7))
            now(t, steps: Self.latest(t.steps, 4))
            now(t, steps: Self.latest(t.steps, 2))
            now(t, steps: Self.latest(t.steps, 1))
        }
    }

    /// The step it is at, the ones before it and, with room for it, the next one.
    static func latest(_ steps: [Step], _ n: Int) -> [Step] {
        let at = steps.lastIndex { $0.status != .todo } ?? 0
        let end = min(steps.count, at + (n > 2 ? 2 : 1))
        return Array(steps[max(0, end - n)..<end])
    }

    private func now(_ t: TaskRecord, steps: [Step]) -> some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(text: "Now")
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(t.title).font(T.headline).foregroundStyle(P.ink).lineLimit(1)
                        Spacer()
                        Text(elapsed(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink2)
                        Button { state.stop() } label: {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 1.5).fill(P.cutaway).frame(width: 7, height: 7)
                                Text("Stop").font(T.label).foregroundStyle(P.ink)
                            }
                            .padding(.horizontal, 7).frame(height: 22)
                            .background(Capsule().fill(P.surface))
                            .overlay(Capsule().stroke(P.hairlineStrong, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .help("Stop it (or press Esc twice)")
                        .accessibilityLabel("Stop task")
                    }
                    .padding(.bottom, 8)
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(P.hairlineStrong).frame(width: 1).padding(.leading, 7.5).padding(.vertical, 8)
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(steps) { s in
                                stepRow(s, time: ctx.date.timeIntervalSinceReferenceDate)
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .modifier(Tile())
                .animation(Theme.Motion.soft, value: steps)
            }
        }
    }

    func stepRow(_ s: Step, time: Double) -> some View {
        HStack(spacing: 8) {
            StepGlyph(status: s.status, time: time).background(Circle().fill(P.surface))
            Text(s.text).font(s.status == .active || s.status == .waiting ? T.headline : T.body)
                .foregroundStyle(s.status == .todo ? P.ink3 : P.ink).lineLimit(1)
            Spacer()
            if s.status == .waiting {
                Text("in \(state.countdown) s").font(T.mono).foregroundStyle(P.hold)
            } else if s.totalMs > 0 {
                Text(String(format: "%.1f s", s.totalMs / 1000)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink3)
            }
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(s.status.rawValue), \(String(format: "%.1f", s.totalMs / 1000)) seconds")
    }

    /// The last few tasks. A click puts one in the field, to ask again.
    func recent(_ n: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Recent").font(T.label).foregroundStyle(P.ink2).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { state.page = .history } label: {
                    HStack(spacing: 4) {
                        Text("History")
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(LinkButton(color: P.canopy))
                .help("Every task, with its steps")
            }
            .padding(.bottom, 2)
            if state.recent.isEmpty {
                Text("Nothing yet. Ask for something below.").font(T.callout).foregroundStyle(P.ink2).frame(height: 30)
            }
            ForEach(state.recent.prefix(n)) { t in recentRow(t) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .modifier(Tile())
    }

    private func recentRow(_ t: TaskRecord) -> some View {
        Button { fill(t.title) } label: {
            HStack(spacing: 10) {
                Badge(symbol: t.landed ? "checkmark" : "xmark", index: t.landed ? 1 : 5, size: 22)
                Text(t.title).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Text("\(t.landed ? "Done" : "Stopped") in \(formatDuration(t.duration))")
                    .font(T.caption).foregroundStyle(P.ink2).fixedSize()
                Text(ago(t.started)).font(T.caption).foregroundStyle(P.ink3).fixedSize()
                    .frame(width: 40, alignment: .trailing)
            }
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Put this in the field, to ask it again")
    }

    func elapsed(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    func ago(_ d: Date) -> String {
        let s = Date().timeIntervalSince(d)
        if s < 3600 { return "\(max(1, Int(s / 60))) m" }
        if s < 86400 { return "\(Int(s / 3600)) h" }
        let f = DateFormatter()
        f.dateFormat = "EEE"
        return f.string(from: d)
    }
}

/// Meeting notes from Home: a wizard for an online meeting, one question for
/// a room. The rest of the tile opens Meetings.
struct MeetingTile: View {
    @ObservedObject var state: AppState
    @ObservedObject var meeting: MeetingModel

    init(state: AppState) {
        self.state = state
        meeting = state.meeting
    }

    private var words: (title: String, note: String) {
        switch meeting.phase {
        case .off where meeting.starting: return ("Starting", "Nothing is recorded yet")
        case .off: return ("Meeting notes", "Who said what")
        case .notice: return ("Telling everyone", "Nothing is recorded yet")
        case .tell: return ("Tell everyone first", "Nothing is recorded yet")
        case .recording: return ("Taking notes", "Click to ask about the meeting")
        case .writing: return ("Writing the notes", "This can take a few minutes")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button { state.page = .meetings } label: {
                HStack(spacing: 10) {
                    Badge(symbol: "person.2.wave.2.fill", index: meeting.phase == .off && !meeting.starting ? 5 : 3, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(words.title).font(T.headline).foregroundStyle(P.ink)
                        Text(words.note).font(T.caption).foregroundStyle(P.ink2)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(meeting.on ? "Open Meetings: ask about this one, or stop the notes" : "Writes down who said what, and the notes. Click to see past meetings.")
            .accessibilityLabel("\(words.title). \(words.note)")
            .accessibilityHint("Opens Meetings")
            switch meeting.phase {
            case .off where meeting.starting:
                Button("Cancel") { meeting.cancel(state) }.buttonStyle(SecondaryButton())
                    .help("Do not take notes")
            case .off:
                Button("Online") { state.takeNotes(false) }.buttonStyle(SecondaryButton()).fixedSize()
                    .help("A meeting in Zoom, Teams or Slack: pick it, and everyone in it is told first")
                    .accessibilityLabel("Take notes of an online meeting")
                Button("In room") { state.takeNotes(true) }.buttonStyle(SecondaryButton()).fixedSize()
                    .help("People around this Mac. It asks first whether everyone was told.")
                    .accessibilityLabel("Take notes in the room")
            case .writing:
                ProgressView().controlSize(.small)
            case .notice, .tell, .recording:
                Button("Stop") { meeting.stop(state) }.buttonStyle(SecondaryButton())
                    .help("Stop, and write the notes")
                    .accessibilityLabel("Stop meeting notes")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .modifier(Tile(on: meeting.phase != .off || meeting.starting))
        .animation(Theme.Motion.snappy, value: meeting.phase)
    }
}
