import HandsfreeCore
import SwiftUI

/// Taking notes of an online meeting, in a window of its own: which one, and
/// what it may do. Then everyone is told, and only then it records. Notes in
/// the room need one question only (`AppDelegate.askAboutRoom`).
struct MeetingWizard: View {
    static let size = CGSize(width: 560, height: 560)

    enum Step: CaseIterable { case meeting, options }

    @ObservedObject var state: AppState
    @ObservedObject var meeting: MeetingModel
    var close: () -> Void
    @ViewState private var step = Step.meeting
    @ViewState private var link = ""

    init(state: AppState, close: @escaping () -> Void) {
        self.state = state
        meeting = state.meeting
        self.close = close
    }

    private let steps = Step.allCases
    private var index: Int { steps.firstIndex(of: step) ?? 0 }
    /// Start was pressed: the steps are over.
    private var started: Bool { meeting.starting || meeting.phase != .off }

    private var title: String {
        if started { return "Starting" }
        switch step {
        case .meeting: return "Which meeting?"
        case .options: return "What may it do?"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    ForEach(steps.indices, id: \.self) { i in
                        Capsule().fill(started || i <= index ? P.canopy : P.hairlineStrong).frame(width: 26, height: 4)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(started ? "Starting" : "Step \(index + 1) of \(steps.count)")
                Text(title).font(T.page).foregroundStyle(P.ink).accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 28).padding(.top, 8).padding(.bottom, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { page }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28).padding(.vertical, 2).padding(.bottom, 16)
            }
            if !started {
                Rectangle().fill(P.hairline).frame(height: 1)
                footer.padding(.horizontal, 28).padding(.vertical, 14)
            }
        }
        .toggleStyle(CanopySwitch())
        .tint(P.canopy)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(P.surfaceSunken.ignoresSafeArea())
    }

    @ViewBuilder private var page: some View {
        if meeting.phase == .notice || meeting.phase == .tell {
            MeetingTelling(state: state)
        } else if meeting.starting {
            MeetingProgress(title: state.live ? "Getting ready" : "Turning Live on", text: "Nothing is recorded yet. Everyone is told first.")
            Button("Cancel") { meeting.cancel(state) }.buttonStyle(SecondaryButton())
        } else if meeting.phase != .off {
            Note("Notes are being taken. They are under Meetings.")
        } else {
            switch step {
            case .meeting: which
            case .options: options
            }
        }
    }

    // MARK: The steps

    @ViewBuilder private var which: some View {
        if meeting.choices.isEmpty {
            Card {
                Text("No meeting found").font(T.headline).foregroundStyle(P.ink)
                Note("Join it in Zoom, Teams or Slack first. Still not listed? Unmute yourself there for a moment, then look again.")
            }
        } else {
            VStack(spacing: 8) {
                ForEach(meeting.choices) { m in
                    Button { meeting.chosen = m.pid } label: {
                        HStack(spacing: 10) {
                            Image(systemName: meeting.chosen == m.pid ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15)).foregroundStyle(meeting.chosen == m.pid ? P.canopy : P.ink3)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(m.title).font(T.body).foregroundStyle(P.ink).lineLimit(1)
                                Text(m.app).font(T.caption).foregroundStyle(P.ink2)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(Tile(on: meeting.chosen == m.pid))
                    .accessibilityAddTraits(meeting.chosen == m.pid ? .isSelected : [])
                }
            }
        }
        Button("Look again") { meeting.look() }.buttonStyle(SecondaryButton())
        Card("Or let it join by itself") {
            Note("It opens the link in its own Chrome window. Join there as a guest named \u{201C}\(MeetingModel.guestName)\u{201D}, with microphone and camera off. The organizer may have to let it in. Slack huddles need an account for it in your workspace.")
            HStack(spacing: 8) {
                field("Meeting link", prompt: "https://", text: $link)
                Button("Open its window") { meeting.openGuest(link) }.buttonStyle(SecondaryButton())
                    .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let p = meeting.problem { Note(p, color: P.cutaway) }
        }
    }

    @ViewBuilder private var options: some View {
        if !meeting.note.isEmpty { Note(meeting.note, color: P.holdText) }  // why the last try did not start
        Card {
            SettingRow("Name for the notes") {
                field("Name for the notes", prompt: meeting.picked?.title ?? "The window\u{2019}s title", text: $meeting.title)
                    .frame(width: 250)
            }
            SettingRow("Who can ask it", note: "By saying \u{201C}Handsfree\u{201D} first. Others get answers only. They can never control your Mac.") {
                PillPicker("Who can ask it", selection: $meeting.anyone, options: [(value: true, title: "Anyone"), (value: false, title: "Only me")])
            }
            SwitchRow("Also answer in the meeting\u{2019}s chat", note: "Answers always show as captions on your screen. This posts them for everyone too, without asking you each time.", isOn: $meeting.chat)
            SwitchRow("Keep pictures of shared slides", isOn: $meeting.slides)
            if meeting.guest != nil {
                SwitchRow("Play its sound on this Mac", note: "Leave this off when you are in the same meeting yourself.", isOn: $meeting.hearGuest)
            }
        }
        Note((state.live ? "" : "This turns Live on. ")
            + "First it posts in the meeting\u{2019}s chat that notes are being taken. Recording starts after that, and Live does not act on what is said meanwhile.")
        if let why = meeting.obstacle(state) { Note(why, color: P.holdText) }
    }

    // MARK: Moving on

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Cancel", action: close).buttonStyle(SecondaryButton())
            Spacer()
            if index > 0 { Button("Back") { step = steps[index - 1] }.buttonStyle(SecondaryButton()) }
            if step == .options {
                Button("Tell everyone and start") { meeting.begin(state) }
                    .buttonStyle(PrimaryButton()).disabled(meeting.obstacle(state) != nil)
                    .opacity(meeting.obstacle(state) == nil ? 1 : 0.5)
            } else {
                let ready = step != .meeting || meeting.picked != nil
                Button("Next") { step = steps[min(index + 1, steps.count - 1)] }
                    .buttonStyle(PrimaryButton()).disabled(!ready).opacity(ready ? 1 : 0.5)
            }
        }
    }

    private func field(_ label: String, prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain).font(T.body).foregroundStyle(P.ink)
            .padding(.horizontal, 10).frame(height: 28)
            .modifier(PillOutline())
            .accessibilityLabel(label)
    }
}
