import AppKit
import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// Observer mode in the app: which meeting, how it is going, and the capture.
/// The engine keeps the notes (src/handsfree/meeting).
final class MeetingModel: ObservableObject {
    enum Phase: String { case off, notice, tell, recording, writing }

    @Published private(set) var phase = Phase.off
    @Published private(set) var note = ""
    /// The last meeting's folder.
    @Published private(set) var folder: String?
    @Published private(set) var offers: [MeetingApps.Found] = []
    @Published var chosen: Int32 = 0
    /// People in a room: the microphone and everything this Mac plays, no online meeting.
    @Published var room = false
    @Published var title = ""
    /// Who may call Handsfree by name. It depends on the meeting: asked each time.
    @Published var anyone = true
    @Published var slides = true
    @Published var chat: Bool { didSet { defaults.set(chat, forKey: "meetingChat") } }
    /// Handsfree's own participant: its browser window, once opened.
    @Published private(set) var guest: MeetingApps.Found?
    /// Its sound is played on this Mac too.
    @Published var hearGuest = false
    @Published private(set) var problem: String?
    /// Start was pressed, and Live is still coming on or the engine has not answered.
    @Published private(set) var starting = false
    private var waitingForLive = false
    /// Live was off before: cancelling turns it off again.
    private var turnedLiveOn = false

    private let defaults: UserDefaults
    private var capture: MeetingCapture?
    private var watch: Timer?

    init(defaults: UserDefaults) {
        self.defaults = defaults
        chat = defaults.bool(forKey: "meetingChat")  // off until turned on
    }

    var on: Bool { phase != .off && phase != .writing }
    var choices: [MeetingApps.Found] { (guest.map { [$0] } ?? []) + offers.filter { $0.pid != guest?.pid } }
    var picked: MeetingApps.Found? { choices.first { $0.pid == chosen } }

    func look() {
        MeetingCapture.offers { [weak self] found in
            guard let self else { return }
            self.offers = found
            if self.picked == nil { self.chosen = self.choices.first?.pid ?? 0 }
        }
    }

    // MARK: - Handsfree as its own participant

    static let guestName = "Handsfree Notetaker"
    static let chrome = "com.google.Chrome"

    /// Opens the link in a browser window of Handsfree's own, with no account
    /// signed in. The user joins there, under the notetaker's name: nobody is
    /// let in as somebody else, and a lobby or a check is answered by a person.
    func openGuest(_ link: String) {
        problem = nil
        let url: URL
        switch MeetingApps.page(for: link) {
        case .success(let u): url = u
        case .failure(let why):
            problem = why.message
            return
        }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.chrome) else {
            problem = "This needs Google Chrome. Install it, or join the meeting yourself and pick its window."
            return
        }
        let profile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".handsfree-harness/meeting-browser")
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.arguments = ["--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check", "--new-window", url.absoluteString]
        NSWorkspace.shared.openApplication(at: app, configuration: cfg) { [weak self] running, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let running, error == nil else {
                    self.problem = "The browser window could not be opened."
                    return
                }
                let found = MeetingApps.Found(pid: running.processIdentifier, app: "Notetaker window", title: Self.guestName)
                self.guest = found
                self.chosen = found.pid
            }
        }
    }

    // MARK: - Start and stop

    /// Why it cannot start now, in plain words; nil when it can.
    func obstacle(_ state: AppState) -> String? {
        if !MeetingCapture.available { return "This needs macOS 14.2 or later." }
        if state.status != .connected { return "Handsfree is not connected." }
        if !room, picked == nil { return "Pick the meeting first." }
        if case .needs = state.modelChoices.status(.meetings, keySaved: state.keyIsSaved).level {
            return state.modelChoices.status(.meetings, keySaved: state.keyIsSaved).problem
        }
        return nil
    }

    /// Told why a start in the room came to nothing (the wizard shows `note` itself).
    var couldNotStart: (String) -> Void = { _ in }

    /// Nothing left over from the last meeting.
    func prepare(room: Bool) {
        guard phase == .off, !starting else { return }
        self.room = room
        anyone = true
        note = ""
        title = ""
        problem = nil
        if !room { look() }
    }

    /// Notes are part of Live, so that comes on first when it is off.
    func begin(_ state: AppState) {
        guard phase == .off, !starting, obstacle(state) == nil else { return }
        note = ""
        starting = true
        turnedLiveOn = !state.live
        waitingForLive = !state.live || state.liveDetail == "Starting"
        if !waitingForLive { return start(state) }
        if !state.live {
            state.setLive(true)
            if starting, !state.live { failed(state.answerIsProblem ? state.answer ?? "" : "Live could not be turned on.") }
        }
    }

    /// The engine says Live is on (`live.state`).
    func liveIsOn(_ state: AppState) {
        guard starting, waitingForLive else { return }
        waitingForLive = false
        start(state)
    }

    /// Live went off again before the notes began.
    func liveWentOff() {
        if starting { failed("Live went off, so nothing was recorded.") }
    }

    private func failed(_ why: String) {
        starting = false
        waitingForLive = false
        note = why
        if room { couldNotStart(why) }
    }

    /// Nothing is recorded yet, and nothing will be.
    func cancel(_ state: AppState) {
        if starting || phase == .notice || phase == .tell { stop(state) }
        starting = false
        waitingForLive = false
        if turnedLiveOn, state.live { state.setLive(false) }
        turnedLiveOn = false
    }

    private func start(_ state: AppState) {
        if let why = obstacle(state) { return failed(why) }
        problem = nil
        let named = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if room {
            // Nothing to post in: the engine asks the user to tell everyone,
            // who said so before this began (`update`).
            state.session?.startMeeting(MeetingStart(app: "in the room", title: String(named.prefix(200)), who: anyone ? "anyone" : "me",
                                                     chat: false, slides: false, room: true))
            return
        }
        guard let m = picked else { return failed("The meeting is gone.") }
        // The notice goes into the window in front.
        NSRunningApplication(processIdentifier: m.pid)?.activate()
        let ask = MeetingStart(app: String(m.app.prefix(80)), title: String((named.isEmpty ? m.title : named).prefix(200)),
                               who: anyone ? "anyone" : "me", chat: chat, slides: slides)
        phase = .notice
        note = "Telling everyone in the chat"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak state] in state?.session?.startMeeting(ask) }
    }

    func told(_ state: AppState) { state.session?.meetingTold() }
    func ask(_ text: String, _ state: AppState) { state.session?.askMeeting(String(text.prefix(500))) }
    func stop(_ state: AppState) { state.session?.stopMeeting() }

    /// What the engine says (`meeting.state`).
    func update(_ s: MeetingState, session: ClientSession?) {
        if s.phase == "tell", room, starting {
            session?.meetingTold()
            return
        }
        if s.phase == "off", room, starting { return failed(s.note ?? "The notes could not be started.") }
        starting = false
        phase = Phase(rawValue: s.phase) ?? .off
        note = s.note ?? ""
        if let f = s.folder, !f.isEmpty { folder = f }
        if phase == .recording { listen(session) } else { quiet() }
    }

    /// The connection or Live is gone: nothing more is captured.
    func lost() {
        quiet()
        guard phase != .off else { return }
        note = phase == .notice || phase == .tell ? "Handsfree lost its engine. Nothing was recorded."
            : "Handsfree lost its engine, so there may be no summary. The transcript up to then was kept."
        phase = .off
    }

    private func listen(_ session: ClientSession?) {
        guard capture == nil, let session else { return }
        let pid = room ? nil : picked?.pid
        guard room || pid != nil else { return }
        let c = MeetingCapture(pid: pid, silent: !room && pid == guest?.pid && !hearGuest,
                               onSound: { [weak session] in session?.sendMeeting(.meetingSound, $0) },
                               onPicture: { [weak session] in session?.sendMeeting(.meetingPicture, $0) })
        capture = c
        c.start()
        watch = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, let c = self.capture else { return }
            self.note = c.heardNothing
                ? "\(self.room ? "This Mac is playing something, but none of it reaches the notes." : "No sound has come from the meeting yet.") If you can hear it, allow Handsfree under System Settings > Privacy & Security > Screen & System Audio Recording, then start again."
                : ""
        }
    }

    private func quiet() {
        watch?.invalidate()
        watch = nil
        capture?.stop()
        capture = nil
    }

    /// Where the engine keeps them. Not for `--shot` and `--self-test`: those show nothing of the user's.
    static var base: URL {
        guard HistoryStore.enabled else { return FileManager.default.temporaryDirectory.appendingPathComponent("handsfree-no-meetings") }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".handsfree-harness/meetings")
    }
}
