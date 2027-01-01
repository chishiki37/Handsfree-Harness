import AppKit
import AVFoundation
import Combine
import HandsfreeClient
import HandsfreeCore
import Security

/// One executed line and its six clocks (ms), for Home and History.
struct Step: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case done, active, waiting, todo, failed }
    var id: String  // cmd_id
    var line: String
    var text: String  // plain words: "Typed \"Jev\""
    var status: Status
    var ok = true
    var via = ""
    var see: Double?, send: Double?, think: Double?, act: Double?, app: Double?, check: Double?
    var waitedMs: Double?  // confirmation wait inside Act
    var totalMs: Double { [see, send, think, act, app, check].compactMap { $0 }.reduce(0, +) }
}

struct TaskRecord: Identifiable, Codable, Equatable {
    /// A UUID the app assigns when it first sees the task. Older history.json
    /// records kept the brain's task id here; they still load.
    var id: String
    /// "<brain session>/<task id>": the brain numbers tasks from 1 in every
    /// session, so the raw task id is not unique. Nil in older records.
    var run: String?
    var title: String
    var state: String  // active | queued | done | stopped
    var started: Date
    var ended: Date?
    var mode: String
    var notes: [String] = []
    var steps: [Step] = []
    var duration: Double { (ended ?? Date()).timeIntervalSince(started) }
    var landed: Bool { state == "done" }
}

/// A request waiting for the brain. A string literal is a typed request.
struct PendingText: Equatable, ExpressibleByStringLiteral {
    var text: String
    var replay = false
    init(text: String, replay: Bool = false) {
        self.text = text
        self.replay = replay
    }
    init(stringLiteral value: String) { self.init(text: value) }
}

/// History bookkeeping: brain events land on the record of their own run.
enum TaskBook {
    static func run(session: String?, task: String) -> String { "\(session ?? "")/\(task)" }

    /// Applies a task update; a task first seen gets a new record (fresh
    /// UUID, start time and mode) even when an older run had the same task id.
    static func update(_ t: TaskUpdated, session: String?, mode: String, in tasks: inout [TaskRecord], now: Date = Date()) {
        let key = run(session: session, task: t.task_id)
        if let i = tasks.firstIndex(where: { $0.run == key }) {
            tasks[i].state = t.state
            tasks[i].title = t.title
            if let n = t.notes { tasks[i].notes = n }
            if t.state == "done" || t.state == "stopped" { tasks[i].ended = tasks[i].ended ?? now }
        } else {
            let ended: Date? = t.state == "done" || t.state == "stopped" ? now : nil
            tasks.insert(TaskRecord(id: UUID().uuidString, run: key, title: t.title, state: t.state, started: now, ended: ended,
                                    mode: mode, notes: t.notes ?? []), at: 0)
        }
        tasks = retainingHistory(tasks, session: session)
    }

    /// Keep the newest 200 finished records and this session's unfinished
    /// runs. An unfinished record of an earlier session (the app or the brain
    /// quit mid-task) never finishes, so it counts toward the 200 like a
    /// finished one instead of staying forever.
    static func retainingHistory(_ tasks: [TaskRecord], session: String?) -> [TaskRecord] {
        let prefix = run(session: session, task: "")
        var kept = 0
        return tasks.filter { task in
            if task.state == "active" || task.state == "queued", task.run?.hasPrefix(prefix) ?? false { return true }
            kept += 1
            return kept <= 200
        }
    }

    /// The active task of this session (never a stale record from history).
    static func activeIndex(session: String?, in tasks: [TaskRecord]) -> Int? {
        let prefix = run(session: session, task: "")
        return tasks.firstIndex { $0.state == "active" && ($0.run?.hasPrefix(prefix) ?? false) }
    }

    /// The task to show under Now: active in this session, or sample data
    /// with no session (`run` nil, never saved).
    static func runningTask(session: String?, in tasks: [TaskRecord]) -> TaskRecord? {
        if let i = activeIndex(session: session, in: tasks) { return tasks[i] }
        return session == nil ? tasks.first { $0.state == "active" && $0.run == nil } : nil
    }

    /// Tasks still marked running when the app starts belong to a run that is
    /// over: they are stopped, and lasted as long as their steps took.
    static func closingLeftovers(_ tasks: [TaskRecord]) -> [TaskRecord] {
        tasks.map { t in
            guard t.state == "active" || t.state == "queued" else { return t }
            var t = t
            t.state = "stopped"
            t.ended = t.ended ?? t.started.addingTimeInterval(t.steps.map(\.totalMs).reduce(0, +) / 1000)
            return t
        }
    }

    /// Records a finished command as a step of the active task, matching
    /// command ids within that record only.
    static func record(_ step: Step, session: String?, in tasks: inout [TaskRecord]) {
        guard let i = activeIndex(session: session, in: tasks) else { return }
        if let j = tasks[i].steps.firstIndex(where: { $0.id == step.id }) { tasks[i].steps[j] = step } else { tasks[i].steps.append(step) }
    }

    /// The step a clock report belongs to: command ids restart with each
    /// brain session, so only this session's records are searched.
    static func stepIndex(cmd: String, session: String?, in tasks: [TaskRecord]) -> (Int, Int)? {
        let prefix = run(session: session, task: "")
        for i in tasks.indices where tasks[i].run?.hasPrefix(prefix) ?? false {
            if let j = tasks[i].steps.firstIndex(where: { $0.id == cmd }) { return (i, j) }
        }
        return nil
    }
}

enum ConnectionStatus: Equatable { case off, connecting, connected, unreachable(String) }

/// The brain uses Listening between tasks even when the client microphone is closed.
struct MenuBarActivity {
    let label: BuddyState
    let microphoneOpen: Bool

    var displayLabel: BuddyState {
        guard label == .idle || label == .listening else { return label }
        return microphoneOpen ? .listening : .idle
    }

    var isActive: Bool {
        microphoneOpen || label == .thinking || label == .working || label == .waiting
    }
}

/// App-wide state. Settings persist in UserDefaults, history in Application
/// Support, API keys in the Keychain (never in files).
final class AppState: ObservableObject {
    /// Where settings persist. `--self-test` swaps in a throwaway suite before
    /// `shared` is first touched, so a test never changes the user's settings.
    /// Only the app's entry points set it. Tests pass their own store to
    /// `init(store:)` instead: tests run in parallel, and one that swapped this
    /// global changed the settings another test's AppState read.
    static var store = UserDefaults.standard
    /// Where task memory lives; `--self-test` points it at its own folder.
    static var memoryDirectory = MemoryStore.defaultDirectory
    static let shared = AppState(memory: MemoryStore(directory: memoryDirectory))

    @Published var mode: InputMode {
        didSet {
            defaults.set(mode.rawValue, forKey: "mode")
            if mode != oldValue, let active = session {
                active.close()
                session = nil
                status = .off
                cancelFirstLook("Stopped: the mode changed.")
                // Live sends no request that would reconnect: without a new
                // session its open mic would stream to nothing.
                if live { connect() }
            }
        }
    }
    @Published var brainURL: String { didSet { defaults.set(brainURL, forKey: "brainURL") } }
    @Published var provider: String {
        didSet {
            defaults.set(provider, forKey: "provider")
            if !pickingFirstModel { providerPickedForMe = false }  // the user chose: never picked again
        }
    }
    @Published var model: String {
        didSet {
            defaults.set(model, forKey: "model")
            if !pickingFirstModel { providerPickedForMe = false }  // a typed model is kept at the next launch too
        }
    }
    /// The provider came from `ModelChoice.firstWorking`, not from the user,
    /// so a better one found later (a Codex sign-in, a pulled Ollama model)
    /// may replace it. Any choice the user makes clears it.
    var providerPickedForMe: Bool {
        get { defaults.object(forKey: "providerPickedForMe") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "providerPickedForMe") }
    }
    var pickingFirstModel = false
    @Published var driveConsent: Bool { didSet { defaults.set(driveConsent, forKey: "driveConsent"); if !driveConsent && mode == .drive { mode = .background } } }
    /// Ask before sending, deleting, paying or entering credentials (default
    /// on). Off: Handsfree asks only before quitting an app or closing a window
    /// or tab. Sent to the brain in session.create.
    @Published var confirmRisky: Bool { didSet { defaults.set(confirmRisky, forKey: "confirmRisky"); captureChanged(oldValue != confirmRisky) } }
    @Published var countdown: Int {
        didSet {
            let clamped = min(10, max(1, countdown))
            if clamped != countdown {
                countdown = clamped
                return
            }
            defaults.set(countdown, forKey: "countdown")
            session?.confirmCountdown = Double(countdown)
        }
    }
    /// The bar, always (Settings). Its close button is for now only (`barShown`).
    @Published var showBuddy: Bool { didSet { defaults.set(showBuddy, forKey: "showBar"); overlay.model.visible = showBuddy; reopenBox() } }
    /// Is the bar on the screen now? Home has a switch for it.
    @Published private(set) var barShown = true
    @Published var followCursor: Bool { didSet { defaults.set(followCursor, forKey: "followCursor"); overlay.model.followPointer = followCursor } }
    @Published var speed: Double { didSet { defaults.set(speed, forKey: "speed") } }
    @Published var letModelSeeHandsfree: Bool { didSet { defaults.set(letModelSeeHandsfree, forKey: "seeHandsfree") } }
    /// Recording mode (Settings > Privacy): screen recordings and screen
    /// shares show Handsfree's captions and pills; the model's frames do not.
    @Published var showInRecordings: Bool {
        didSet {
            defaults.set(showInRecordings, forKey: "showInRecordings")
            overlay.setVisibleToRecorders(showInRecordings)
        }
    }
    /// Drawings (Settings > General): the model may draw on screen, sees its
    /// own drawings in the frames (on by default, so it can check them), and
    /// the companion glides at this speed.
    @Published var drawingOn: Bool {
        didSet { defaults.set(drawingOn, forKey: "drawingOn"); overlay.drawing.store.setPaused(!drawingOn) }
    }
    @Published var drawingsVisible: Bool {
        didSet {
            defaults.set(drawingsVisible, forKey: "drawingsVisible")
            overlay.drawing.setVisibleToModel(drawingsVisible)
            captureChanged(oldValue != drawingsVisible)
        }
    }
    @Published var cursorSpeed: Theme.Buddy.Speed {
        didSet { defaults.set(cursorSpeed.rawValue, forKey: "cursorSpeed"); Theme.Buddy.speed = cursorSpeed }
    }
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    /// `screen` (default): the whole display goes to the model. `app`: Private
    /// mode, only the windows of `privateApps`.
    @Published var captureMode: CaptureMode { didSet { defaults.set(captureMode.rawValue, forKey: "captureMode"); captureChanged(oldValue != captureMode) } }
    /// The apps Private mode shares, one or more. Unticking one ends the session at once (`connect`).
    @Published var privateApps: [String] {
        didSet {
            defaults.set(privateApps, forKey: "privateApps")
            defaults.set(privateApps.first ?? "", forKey: "privateApp")  // what older versions read
            captureChanged(oldValue != privateApps && captureMode == .app)
        }
    }
    /// The bundle id each had when it was ticked, by name, so another app that
    /// takes the same name is not shared.
    private(set) var privateAppIDs: [String: String] = [:] { didSet { defaults.set(privateAppIDs, forKey: "privateAppIDs") } }
    /// The companies the user accepted in the disclosure (what Handsfree
    /// sends, and to whom). Stored as a set, so turning Live on or switching
    /// the model to a company not in it asks again before any frame or audio
    /// goes there.
    @Published var consent: Disclosure.Consent {
        didSet { defaults.set(consent.stored, forKey: "disclosureRecipients") }
    }
    /// Live was asked for, but its company is not accepted yet: the
    /// disclosure names it, and accepting turns Live on.
    @Published var wantsLive = false
    /// Who receives data right now (with the Live model while Live is on or asked for).
    var shownRecipients: [String] { recipients(includeLive: live || wantsLive) }
    /// Accepted, and the acceptance covers everyone who would receive data now.
    /// No frame is sent before this (connect() waits for it).
    var disclosureAccepted: Bool { consent.covers(shownRecipients) }
    /// Set when something wanted to connect before the disclosure was accepted.
    @Published var needsDisclosure = false
    /// Shows the disclosure window (set by the app delegate).
    var showDisclosure: () -> Void = {}

    @Published var autoStartBrain: Bool { didSet { defaults.set(autoStartBrain, forKey: "autoStartBrain") } }
    /// Settings > Startup: check GitHub for a signed newer release once a day.
    /// Off by default: until it is on, or the user clicks "Check for Updates...",
    /// Handsfree makes no update request. It only tells; it never downloads by itself.
    @Published var updateDaily: Bool { didSet { defaults.set(updateDaily, forKey: "updateDailyCheck") } }
    /// Set by the update controller: one line on Home when the daily check found a release.
    @Published var updateNote: String?
    /// Told after each brain start (updates: two failures in a row offer the previous version).
    var brainHealth: (Bool) -> Void = { _ in }
    /// Home's "Download…" on the update note (set by the app delegate).
    var openUpdate: () -> Void = {}
    /// "Voice stays on this Mac": speech-to-text on a local Whisper server (README: Voice that stays on your Mac).
    @Published var voiceLocal: Bool { didSet { defaults.set(voiceLocal, forKey: "voiceLocal") } }
    /// Spoken language, ISO 639-1 ("" = detect).
    @Published var voiceLanguage: String { didSet { defaults.set(voiceLanguage, forKey: "voiceLanguage") } }
    /// How much pointer motion counts as "you took control" in Drive and Dry-run.
    @Published var pointerTolerance: PointerTolerance {
        didSet {
            defaults.set(pointerTolerance.rawValue, forKey: "pointerTolerance")
            if pointerTolerance != oldValue, session != nil { connect() }  // the input tap reads it at session start
        }
    }

    // Spoken replies (Settings > Voice). Applied to the next session.
    @Published var voiceOn: Bool { didSet { defaults.set(voiceOn, forKey: "voiceOn"); speechChanged() } }
    /// Who speaks (`SpeechService.id`), and the model and voice picked for each.
    @Published var voiceService: String { didSet { defaults.set(voiceService, forKey: "voiceService"); speechChanged() } }
    @Published var voiceModels: [String: String] { didSet { defaults.set(voiceModels, forKey: "voiceModels"); speechChanged() } }
    @Published var voiceNames: [String: String] { didSet { defaults.set(voiceNames, forKey: "voiceNames"); speechChanged() } }
    @Published var voiceRate: Double { didSet { defaults.set(voiceRate, forKey: "voiceRate"); speechChanged() } }

    /// The Live model's voice plays only with Speak replies on (opt-in, off by
    /// default) and never in a quiet session.
    var liveVoice: Bool { voiceOn && !quietSessions }

    var speechSettings: SpeechSettings {
        SpeechSettings(enabled: voiceOn, service: speechService, model: voiceModel, voice: voiceName.isEmpty ? nil : voiceName, rate: voiceRate)
    }

    /// Everyone who could speak.
    var speechServices: [SpeechService] { SpeechService.all(setup) }

    /// Who speaks now: this Mac again when the one picked was removed.
    var speechService: SpeechService { speechServices.first { $0.id == voiceService } ?? .mac }

    /// The speech model at that service; "" = none picked yet.
    var voiceModel: String {
        get { voiceModels[speechService.id] ?? speechService.models.first ?? "" }
        set { voiceModels[speechService.id] = newValue }
    }

    /// The voice there; "" = its default.
    var voiceName: String {
        get { voiceNames[speechService.id] ?? "" }
        set { voiceNames[speechService.id] = newValue }
    }

    func pickSpeech(_ id: String) {
        speechTrouble = nil
        voiceService = id
    }

    /// Reads the key of the service that speaks, when it is asked to.
    var speechKey: () -> String? {
        let account = speechService.keyAccount
        return { account.flatMap { KeychainStore.read(account: $0) } }
    }

    /// Why this Mac spoke instead of the service picked for it.
    @Published var speechTrouble: String?

    private func tell(speechTrouble why: String?) {
        if speechTrouble != why { speechTrouble = why }
    }

    /// Read aloud on Home, and the shortcut. Silent: the button shows that it is on.
    func toggleSpeech() {
        testVoice?.stop()
        voiceOn.toggle()
    }

    /// The shortcut that stops the reply being read out. Spoken replies stay on.
    func stopReadout() {
        testVoice?.stop()
        session?.silence()
    }

    /// The running session keeps its voice; swap it for the new settings.
    func speechChanged() {
        session?.speakLive = liveVoice
        session?.setSpeech(speechSettings, key: speechKey)
    }

    /// "Play a test reply" (onboarding and Settings > Voice): one fixed line in
    /// the picked voice. No microphone, no brain. A service
    /// is sent only this line; when it fails, this Mac plays it and `speechTrouble` says why.
    static let testReplyText = "Hi, I'm Handsfree. Hold the talk keys and tell me what to do."
    var testVoice: SpeechEngine?

    func playTestReply(_ text: String = AppState.testReplyText) {
        testVoice?.stop()
        session?.stopSpeaking()
        // In the session's own voice when there is one: Live then knows not to listen to it.
        if voiceOn, session?.speakAside(text) == true { return }
        var s = speechSettings
        s.enabled = true
        testVoice = Speech.make(s, key: speechKey)
        (testVoice as? CloudSpeech)?.onTrouble = { [weak self] why in DispatchQueue.main.async { self?.tell(speechTrouble: why) } }
        testVoice?.speak(text)
    }

    /// Opens onboarding again (Settings > General). Set by the app delegate.
    var runOnboarding: () -> Void = {}

    /// Shortcuts, microphone and memory (one JSON value in UserDefaults).
    @Published var companion: CompanionSettings {
        didSet {
            companion.save(to: defaults)
            if companion.talk != oldValue.talk || companion.stop != oldValue.stop || companion.open != oldValue.open
                || companion.live != oldValue.live || companion.mute != oldValue.mute
                || companion.approve != oldValue.approve || companion.fresh != oldValue.fresh
                || companion.part != oldValue.part || companion.speak != oldValue.speak
                || companion.hush != oldValue.hush {
                shortcutsChanged?()
            }
            if companion.memoryEnabled != oldValue.memoryEnabled { sendMemory() }
        }
    }
    /// Set by the app delegate: re-register the global shortcuts.
    var shortcutsChanged: (() -> Void)?
    /// A shortcut another app or macOS already holds, in plain words.
    @Published var shortcutNote: String?
    /// Why the open shortcut does not work on this Mac (set when shortcuts
    /// are registered); nil when it works. Settings and onboarding show it.
    @Published var openShortcutNote: String?
    /// The open shortcut, only when it works on this Mac.
    var workingOpenShortcut: Shortcut? { openShortcutNote == nil ? companion.open : nil }
    /// Set on the launch where a saved ⌃Space was changed to ⌃⇧Space.
    @Published var talkMovedNote: String?
    /// The latest answer Handsfree gave in words (Copy / Insert).
    @Published var answer: String?
    @Published var answerNote: String?
    /// The card holds what went wrong (an error, a lost connection), not an
    /// answer: it says so and offers no Insert.
    @Published var answerIsProblem = false
    /// Tries the brain again by itself after the connection drops.
    let reconnectPolicy = ReconnectPolicy()
    /// The try in progress after a drop; 0 when connected or not recovering.
    private(set) var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    let memory: MemoryStore
    let loginItem: LaunchAtLogin
    let microphones: AudioInputListing
    /// Observer mode (MeetingModel.swift).
    let meeting: MeetingModel
    /// A part of the screen is selected for the next question.
    @Published private(set) var partSelected = false
    private var partPicks = 0
    private let partPicker = PartPicker()
    private let partOutline = PartOutline()
    /// Opens Home to type the question (set by the app delegate).
    var askAboutPart: () -> Void = {}
    var pasteboard: PasteboardWriting = SystemPasteboard()

    @Published var status: ConnectionStatus = .off
    @Published var label: BuddyState = .idle
    @Published var tasks: [TaskRecord] = []
    @Published var draft = ""
    @Published var listening = false
    @Published var live = false
    @Published var liveDetail: String?
    /// Live is on but takes no requests (the Mute button, its shortcut, or
    /// "Handsfree, mute"). The microphone is closed too, unless speech becomes
    /// text on this Mac: then it stays open only to hear "unmute".
    @Published private(set) var muted = false
    private var liveWakes = false
    private var micClosedByMute = false
    /// The model that transcribes on this Mac (LocalSpeechModel id); "" = in the cloud.
    @Published var speechModel: String {
        didSet {
            guard speechModel != oldValue else { return }
            defaults.set(speechModel, forKey: "speechModel")
            if live && !liveMayUseVoice { endLive(notify: true) }
            if !changingModels { brainSettingsChanged() }
        }
    }
    @Published var liveProvider: String {
        didSet {
            guard liveProvider != oldValue else { return }
            defaults.set(liveProvider, forKey: "liveProvider")
            if live { endLive(notify: true) }  // the next Live uses the new model
        }
    }
    /// Every other model choice (Settings > Models). One JSON value.
    @Published var setup: ModelSetup {
        didSet {
            guard setup != oldValue else { return }
            if let d = try? JSONEncoder().encode(setup) { defaults.set(d, forKey: "modelSetup") }
        }
    }
    /// The choices above came from ~/.config/handsfree-harness/config.toml on this launch.
    @Published var importedConfig = false
    /// One line about the brain: who runs it, or what went wrong, in plain words.
    @Published var brainNote: String?
    /// "Use my ChatGPT plan": is the user's Codex CLI there and signed in (category only).
    @Published var chatgptSignIn: ChatGPTPlan.SignIn = .unchecked
    /// Onboarding's "Signed in on this Mac": each agent CLI's own status check (category only).
    @Published var agentAccounts: [AgentCLI: AgentAccount] = [:]
    /// The onboarding page a first run left off on (`OnboardingStep.key`), so a
    /// relaunch (macOS asks to quit and reopen after Screen Recording) resumes there.
    var onboardingResumeStep: String? {
        get { defaults.string(forKey: "onboardingStep") }
        set { defaults.set(newValue, forKey: "onboardingStep") }
    }
    /// The first-run dry run: nil = not run, else what happened.
    @Published var demo: DemoState = .idle
    /// The first look (onboarding's agent page): running now. While it is,
    /// sessions capture nothing and the brain runs the Demo model with no key.
    var firstLook = false
    /// What the first look did, for the agent page.
    @Published var firstLookState: DemoState = .idle
    /// Milliseconds from the button to the task's end, shown on the agent page.
    @Published var firstLookMS: Int?
    var firstLookTaskID: String?
    var firstLookStarted: TimeInterval?

    enum DemoState: Equatable { case idle, running, done(planned: Int, said: String), failed(String) }

    let defaults: UserDefaults
    let overlay = OverlayController()
    let brain = BrainProcess()
    /// Keychain read for the brain we start; `--self-test` reads nothing.
    var brainKeys: ([String]) -> [String: String] = { KeychainStore.keys(for: $0) }
    /// The account names saved in the Keychain (no values); `--self-test` lists none.
    var savedKeyAccounts: () -> [String] = { KeychainStore.accounts() }
    /// Is a key saved for this account (existence only); `--shot` answers without the Keychain.
    var keyIsSaved: (String) -> Bool = { AppState.keyPresence.has($0) }
    /// Remembered for a few seconds: Home's model card asks on every redraw.
    static let keyPresence = KeyPresence(lookup: { KeychainStore.has(account: $0) })
    /// This app's own grants, read without prompting; replaced in tests.
    var readPermissions: () -> InputReadiness.Permissions = { PermissionsModel.current }
    /// Models Ollama has pulled on this Mac (loopback only, no proxy); replaced in tests.
    lazy var listOllamaModels: (@escaping ([String]) -> Void) -> Void = { [unowned self] done in
        AppState.pulledOllamaModels(baseURL: self.localBaseURL, done: done)
    }
    /// `codex login status` into `chatgptSignIn`; replaced in tests (no process runs).
    lazy var checkCodexSignIn: (@escaping () -> Void) -> Void = { [unowned self] done in
        self.checkChatGPTPlan(then: done)
    }
    /// "Sign in with ChatGPT": where `codex login` stands.
    @Published var chatgptSigningIn: ChatGPTPlan.SignInProgress = .idle
    var cancelChatGPTSignIn: (() -> Void)?
    /// Runs `codex login`; replaced in tests (no process, no browser). Calls
    /// `page` with a sign-in link it printed and `done(exit code, timed out)`
    /// on the main queue; returns a cancel action.
    lazy var runCodexLogin: (CodexLaunch, @escaping (URL) -> Void, @escaping (Int32?, Bool) -> Void) -> () -> Void
        = { launch, page, done in AppState.codexLogin(launch, page: page, done: done) }
    /// Where `codex` is and what it runs with; nil when it is not installed. Replaced in tests.
    lazy var findCodex: () -> CodexLaunch? = { AppState.codexLaunch() }
    /// Restart our brain so its Codex app-server reads a new sign-in; replaced in tests.
    lazy var restartBrainForNewSignIn: () -> Void = { [unowned self] in
        DispatchQueue.global().async { [self] in
            brain.stop()
            DispatchQueue.main.async { self.connect() }  // connect() still waits for the disclosure
        }
    }
    /// Writes what the app found for `handsfree-client doctor`; replaced in tests so no file is written.
    var recordReadiness: (InputReadiness.Status) -> Void = { InputReadiness.write($0) }
    /// `--self-test` sessions: no screen capture (plain gray frames instead),
    /// no input tap, no Drop flight and no voice, so its dry run asks for no
    /// permission, records nothing, draws nothing on screen and stays silent.
    var quietSessions = false
    var pendingText: [PendingText] = []
    var forcedMode: InputMode?
    var session: ClientSession?
    let mic: any MicrophoneStreaming
    var audioSeq: UInt32 = 0
    /// Monotonic clock for the microphone arrival watchdog; replaced in tests.
    var audioClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Runs repeated audio arrival checks while capture is active; returns a
    /// cancel function. Replaced in tests so no timer runs.
    var startAudioWatch: (@escaping () -> Void) -> () -> Void = { tick in
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in tick() }
        return { timer.invalidate() }
    }
    private var audioWatch = MicrophoneAudioWatch()
    private let audioWatchLock = NSLock()
    private var stopAudioWatch: (() -> Void)?
    private var audioGeneration = 0
    private var audioWarningShowing = false
    static let noAudioWarning = "No microphone audio"
    var confirmStarted: [String: Date] = [:]
    /// The brain session task and command ids belong to (set on connect).
    var brainSession: String?

    /// `store`: where settings persist (default: `AppState.store`, read once here).
    init(store: UserDefaults = AppState.store, memory: MemoryStore = MemoryStore(),
         loginItem: LaunchAtLogin = LaunchAtLogin(), microphones: AudioInputListing = CoreAudioInputs(),
         mic: any MicrophoneStreaming = MicStreamer()) {
        self.defaults = store
        self.memory = memory
        self.loginItem = loginItem
        self.microphones = microphones
        meeting = MeetingModel(defaults: store)
        self.mic = mic
        let d = store
        // Not ⌃Space on a Mac where macOS switches the input source on it: the
        // default, and a saved ⌃Space once (Home says so). Sample and
        // self-test settings keep the plain default.
        var talkMoved = false
        if d === UserDefaults.standard {
            let loaded = CompanionSettings.load(from: d, symbolicHotKeys: AppState.symbolicHotKeys,
                                                keyboardSources: AppState.keyboardSources)
            companion = loaded.settings
            talkMoved = loaded.moved
        } else {
            companion = CompanionSettings.load(from: d)
        }
        mode = InputMode(rawValue: d.string(forKey: "mode") ?? "") ?? .background
        brainURL = d.string(forKey: "brainURL") ?? Handsfree.defaultBrainURL
        // First launch: take over what the engine's config file already names,
        // so a setup made by hand shows in Settings instead of losing to it.
        let savedSetup = d.data(forKey: "modelSetup").flatMap { try? JSONDecoder().decode(ModelSetup.self, from: $0) }
        let imported = savedSetup == nil && d === UserDefaults.standard && d.string(forKey: "provider") == nil
            ? ModelSetup.importing(configText: Self.configFileText, previous: Self.freefallChoices) : nil
        setup = savedSetup ?? imported?.setup ?? ModelSetup()
        if let imported {
            if let p = imported.provider {
                d.set(p, forKey: "provider")
                d.set(imported.model ?? BrainLaunch.provider(named: p).defaultModel, forKey: "model")
            }
            if let live = imported.live { d.set(live, forKey: "liveProvider") }
            if let m = imported.speechModel { d.set(m, forKey: "speechModel") }
            if imported.whisperServer { d.set(true, forKey: "voiceLocal") }
            if let l = imported.language { d.set(l, forKey: "voiceLanguage") }
            if let data = try? JSONEncoder().encode(imported.setup) { d.set(data, forKey: "modelSetup") }
        }
        if let saved = d.string(forKey: "provider") {
            provider = saved
            model = d.string(forKey: "model") ?? BrainLaunch.provider(named: saved).defaultModel
        } else if Self.existingInstall(d) {
            // An install from before the first-model pick saved the provider
            // only when it changed: its implicit choice was OpenAI. Keep it
            // (and save it), so the consent it gave names the same company.
            let kept = d.string(forKey: "model") ?? "gpt-6-luna"
            provider = "OpenAI"
            model = kept
            d.set("OpenAI", forKey: "provider")
            d.set(kept, forKey: "model")
        } else {
            // Never chosen: the first model that works with what is already on
            // this Mac (saved keys now; the Codex and Ollama checks refine it
            // in pickFirstModel). Nothing is sent before the disclosure names
            // this provider's company.
            let first = ModelChoice.firstWorking(keySaved: { AppState.keyPresence.has($0) }, chatgpt: .unchecked,
                                                 ollamaModels: [])
            provider = first.provider
            model = first.model
            // didSet does not run in init: save the pick, or the next launch
            // would see an existing install and fall back to OpenAI.
            d.set(first.provider, forKey: "provider")
            d.set(first.model, forKey: "model")
            d.set(true, forKey: "providerPickedForMe")
        }
        driveConsent = d.bool(forKey: "driveConsent")
        confirmRisky = d.object(forKey: "confirmRisky") as? Bool ?? true
        let storedCountdown = d.object(forKey: "countdown") as? Int ?? 3
        countdown = min(10, max(1, storedCountdown))
        // A new key: with a close button and the switch on Home, a bar put away
        // in an earlier version comes back once.
        showBuddy = d.object(forKey: "showBar") as? Bool ?? true
        followCursor = d.object(forKey: "followCursor") as? Bool ?? true
        speed = d.object(forKey: "speed") as? Double ?? 0.5
        letModelSeeHandsfree = d.bool(forKey: "seeHandsfree")
        showInRecordings = d.bool(forKey: "showInRecordings")
        drawingOn = d.object(forKey: "drawingOn") as? Bool ?? true
        drawingsVisible = d.object(forKey: "drawingsVisible") as? Bool ?? true
        cursorSpeed = Theme.Buddy.Speed(rawValue: d.string(forKey: "cursorSpeed") ?? "") ?? .normal
        onboarded = d.bool(forKey: "onboarded")
        captureMode = CaptureMode(rawValue: d.string(forKey: "captureMode") ?? "") ?? .defaultMode
        privateApps = SharedApps.stored(d.stringArray(forKey: "privateApps"), legacy: d.string(forKey: "privateApp"))
        privateAppIDs = d.dictionary(forKey: "privateAppIDs") as? [String: String] ?? [:]
        consent = Disclosure.Consent()
        speechModel = LocalSpeechModel.named(d.string(forKey: "speechModel"))?.id ?? ""
        liveProvider = LiveProviders.forApp(d.string(forKey: "liveProvider"))
        autoStartBrain = d.object(forKey: "autoStartBrain") as? Bool ?? true
        updateDaily = d.bool(forKey: "updateDailyCheck")  // off unless turned on
        voiceLocal = d.bool(forKey: "voiceLocal")
        voiceLanguage = d.string(forKey: "voiceLanguage") ?? ""
        // Answers are written on screen; speaking them is opt-in (off until turned on).
        voiceOn = d.object(forKey: "voiceOn") as? Bool ?? false
        // Before there were services: OpenAI or this Mac, and one voice.
        let oldVoice = d.string(forKey: "voiceEngine") == "openai" ? "openai" : "mac"
        voiceService = d.string(forKey: "voiceService") ?? oldVoice  // a service is opt-in
        voiceModels = d.dictionary(forKey: "voiceModels") as? [String: String] ?? [:]
        voiceNames = d.dictionary(forKey: "voiceNames") as? [String: String]
            ?? d.string(forKey: "voiceName").flatMap { $0.isEmpty ? nil : [oldVoice: $0] } ?? [:]
        voiceRate = d.object(forKey: "voiceRate") as? Double ?? 0.5
        pointerTolerance = PointerTolerance(rawValue: d.string(forKey: "pointerTolerance") ?? "") ?? .standard
        tasks = TaskBook.closingLeftovers(HistoryStore.load())
        // Before the set existed a plain flag was stored. An old `true`
        // counts as accepted for the current recipients (Live off): turning
        // Live on, or a new company, asks again.
        consent = Disclosure.Consent.load(stored: d.stringArray(forKey: "disclosureRecipients"),
                                          legacyAccepted: d.bool(forKey: "disclosureAccepted"),
                                          legacyRecipients: { self.recipients(includeLive: false) })
        if d.object(forKey: "disclosureAccepted") != nil {
            d.set(consent.stored, forKey: "disclosureRecipients")
            d.removeObject(forKey: "disclosureAccepted")
        }
        importedConfig = imported != nil
        // The jobs' own addresses become providers, once (didSet does not run in init).
        if !setup.adopted {
            var c = modelChoices
            let config = d === UserDefaults.standard ? Self.configFileText : nil
            c.adoptServers(keySaved: { AppState.keyPresence.has($0) }, address: { vendor in
                Disclosure.baseURL(vendor: vendor, env: ProcessInfo.processInfo.environment, configText: config)
            })
            setup = c.setup
            if let data = try? JSONEncoder().encode(setup) { d.set(data, forKey: "modelSetup") }
        }
        if talkMoved { talkMovedNote = SystemShortcuts.movedNote() }
        Theme.Buddy.speed = cursorSpeed  // didSet does not run in init
        overlay.drawing.setVisibleToModel(drawingsVisible)
        overlay.setVisibleToRecorders(showInRecordings)
        if !drawingOn { overlay.drawing.store.setPaused(true) }
    }

    /// The models picked in Freefall.app on this Mac (read only). Its keys and
    /// its consent are not taken over: Handsfree asks for both itself.
    static var freefallChoices: ModelSetup.Previous {
        let d = UserDefaults(suiteName: "ai.freefall.app")
        return ModelSetup.Previous(provider: d?.string(forKey: "provider"), model: d?.string(forKey: "model"),
                                   live: d?.string(forKey: "liveProvider"), speechModel: d?.string(forKey: "speechModel"))
    }

    /// macOS's own shortcut table and enabled keyboards (read-only preferences).
    static var symbolicHotKeys: [String: Any]? {
        UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
    }
    static var keyboardSources: Int {
        SystemShortcuts.keyboardSources(
            UserDefaults(suiteName: "com.apple.HIToolbox")?.array(forKey: "AppleEnabledInputSources") as? [[String: Any]])
    }

    var providerSpec: String { BrainLaunch.spec(provider: provider, model: model) }

    /// Voice flags for the brain we start (a brain someone else runs keeps its own).
    /// The voice is set to stay on this Mac: the Whisper server or a speech
    /// model downloaded in Settings > Voice. Live, which streams the mic, stays off.
    /// (A Whisper server on another machine is theirs too: `whisperElsewhere`.)
    var voiceKeptLocal: Bool { voiceLocal || !speechModel.isEmpty }

    /// The Whisper server Listening uses when it is on another machine.
    var whisperElsewhere: String? {
        guard voiceLocal, speechModel.isEmpty, let url = brainBaseURL(vendor: ModelServer.whisper.rawValue) else { return nil }
        return ModelServer.elsewhere(url)
    }

    /// ... and the user allowed it to get their voice; the engine refuses it otherwise.
    var whisperAllowed: Bool { whisperElsewhere.map { $0 == setup.whisperAllowed } ?? false }

    /// Live's model elsewhere gets the sound of the voice too, not only the
    /// words Listening made of it.
    func liveHearsToo(withLive: Bool) -> Bool {
        withLive && setup.liveCloudVoice && !liveStaysOnMac && !(modelChoices.liveIsChat && setup.hears == .text)
    }

    /// Who gets the voice and nothing else: the allowed Whisper server on
    /// another machine, as `recipients` names it. nil when the voice stays
    /// here, or when the connected brain reported another speech-to-text.
    var voiceTo: String? {
        guard whisperAllowed,
              brainReportsSpecs.isEmpty || brainReportsSpecs.contains(where: { ModelSetup.split($0).vendor == ModelServer.whisper.rawValue })
        else { return nil }
        return Disclosure.recipient(spec: ModelServer.whisper.rawValue, baseURL: { self.brainBaseURL(vendor: $0) })
    }

    /// Speech becomes text on this Mac, as far as Live is concerned (Settings > Voice).
    var hearsHere: Bool {
        if whisperElsewhere != nil, modelChoices.liveIsChat, setup.hears != .audio { return false }
        return liveStaysOnMac || (voiceKeptLocal && whisperElsewhere == nil && setup.hears == .text)
    }

    /// The Live model is a self-hosted server (local-realtime or local-omni)
    /// on this Mac's loopback interface: Live never sends the microphone off the Mac.
    var liveStaysOnMac: Bool {
        guard let vendor = LiveProviders.selfHostedVendor(liveProvider) else { return false }
        return LiveProviders.staysOnMac(liveProvider, baseURL: brainBaseURL(vendor: vendor))
    }

    /// Live may have the microphone as things are set: Listening is in the
    /// cloud anyway, the Live model is on this Mac, or the user allowed it.
    var liveMayUseVoice: Bool {
        liveStaysOnMac || setup.liveCloudVoice || !(voiceKeptLocal || voiceStaysLocal)
    }

    /// What may be said about the voice: with Live sending it to a model
    /// elsewhere, never that it stays on this Mac.
    func voiceStaysLocal(withLive: Bool) -> Bool {
        voiceStaysLocal && !(withLive && setup.liveCloudVoice && !liveStaysOnMac)
    }

    /// Every model choice, for Settings > Models.
    var modelChoices: ModelChoices {
        ModelChoices(provider: provider, model: model, live: LiveProviders.forApp(liveProvider), speechModel: speechModel,
                     whisperServer: voiceLocal && speechModel.isEmpty, speaks: voiceOn, speech: speechService, setup: setup)
    }

    /// Model settings for the engine the app starts; none during the first look.
    var brainSettings: [String: String] {
        firstLook ? [:] : setup.environment(plannerSpec: providerSpec, live: LiveProviders.forApp(liveProvider))
    }

    /// Which page the window shows, and which part of Settings.
    @Published var page = MainPage.home
    @Published var settingsPane = SettingsView.Pane.general
    private var changingModels = false

    /// Changes model choices, and restarts our engine only when it would get
    /// something else (naming a provider no job uses changes nothing for it).
    func changeModels(_ change: (AppState) -> Void) {
        let before = (brainSettings, brainArguments, keyAccountsForBrain)
        let voice = speechService
        changingModels = true
        change(self)
        changingModels = false
        if voice != speechService { speechChanged() }  // another address, or it was removed
        if before != (brainSettings, brainArguments, keyAccountsForBrain) { applyBrainSettings() }
    }

    /// Settings > Models: the provider of a job, and a model to start with.
    func choose(_ job: ModelJob, provider id: String) {
        // The Planner's built-in providers have steps of their own (the
        // ChatGPT plan, the Demo), shared with onboarding.
        if job == .planner, setup.providers.first(where: { $0.id == id }) == nil,
           let known = BrainLaunch.providers.first(where: { $0.vendor == id && $0.name != BrainLaunch.ownServerName }) {
            guard known.name != provider else { return }
            chooseModel(known.name)
            return
        }
        changeModels { s in
            var c = s.modelChoices
            c.choose(job, provider: id)
            s.take(c)
        }
    }

    /// Settings > Models: the model of a job; "" = whichever its server serves.
    func setModel(_ job: ModelJob, _ name: String) {
        var c = modelChoices
        c.setModel(job, name)
        take(c)
    }

    /// Stores the choices the provider menus can change.
    func take(_ c: ModelChoices) {
        if c.setup != setup { setup = c.setup }
        if c.provider != provider { provider = c.provider }
        if c.model != model { model = c.model }
        if c.live != LiveProviders.forApp(liveProvider) { liveProvider = c.live }
    }

    /// Adds a provider and its key. False: the Keychain refused, nothing was added.
    func addProvider(_ p: CustomProvider, key: String) -> Bool {
        if !key.isEmpty {
            guard KeychainStore.save(key, account: p.keyAccount) else { return false }
            AppState.keyPresence.clear()
        }
        changeModels { $0.setup.providers.append(p) }
        return true
    }

    /// Settings > Providers: remove one the user added, and its key.
    func removeProvider(_ p: CustomProvider) {
        KeychainStore.delete(account: p.keyAccount)
        AppState.keyPresence.clear()
        changeModels { $0.setup.removeProvider(p.id) }
        voiceNames[p.id] = nil
        voiceModels[p.id] = nil
    }

    func apply(_ preset: ModelPreset) {
        changeModels { s in
            let v = preset.values(keeping: s.setup)
            s.setup = v.setup
            s.provider = v.provider
            s.model = ModelChoice.preselectedModel(provider: v.provider)
            s.liveProvider = v.live
            s.voiceLocal = false
            s.speechModel = v.speechModel
            // A server the preset just put to use is a provider like any other.
            var c = s.modelChoices
            c.adoptSlots(keySaved: { AppState.keyPresence.has($0) })
            s.take(c)
        }
    }
    var brainArguments: [String] { BrainLaunch.Voice(local: voiceLocal, language: voiceLanguage, model: speechModel).serveArguments }

    /// What the connected brain says about its speech-to-text
    /// (`session.created.voice_local`); nil before it says so or for an older brain.
    @Published var brainReportsVoiceLocal: Bool?
    /// The planner, safety check and speech-to-text the connected brain
    /// reported (`session.created`; speech-to-text only when it leaves the
    /// Mac). A brain the app did not start can use other companies than the
    /// settings say, so the disclosure names these too (public #1250).
    @Published var brainReportsSpecs: [String] = []

    /// True only when the connected brain reported that the voice stays on
    /// this Mac: what the disclosure says, and what drops the Live model's
    /// company from the recipients. The setting alone never counts.
    var voiceStaysLocal: Bool { BrainLaunch.Voice.staysLocal(brainReported: brainReportsVoiceLocal) }

    /// "Voice stays on this Mac" turned on or off: Live streams the microphone
    /// to its model, so turning it on ends Live; then restart our brain.
    func setVoiceLocal(_ on: Bool) {
        voiceLocal = on
        if on && live && !liveMayUseVoice { endLive(notify: true) }
        brainSettingsChanged()
    }

    // MARK: - What leaves the Mac

    /// Who receives data: the model's company, the Live model's (only while
    /// Live is on), OpenAI when its key is saved (speech-to-text and the
    /// safety check), and whoever the connected brain reported it uses.
    func recipients(includeLive: Bool) -> [String] {
        var out = Disclosure.recipients(provider: provider, model: model, liveProvider: includeLive ? LiveProviders.forApp(liveProvider) : nil,
                              openAIKey: KeychainStore.has(account: "OPENAI_API_KEY"), localBaseURL: localBaseURL,
                              voiceLocal: voiceStaysLocal(withLive: includeLive), decider: deciderSpec,
                              brainSpecs: brainReportsSpecs,
                              baseURL: { self.brainBaseURL(vendor: $0) })
        // The choices in Settings > Models: your own servers off this Mac,
        // a picked speech service, and what helps Live while it is on. A
        // cloud helper with no key saved gets nothing, so it is not named.
        var specs: [String] = []
        if ModelSetup.plannerServer(vendor: BrainLaunch.provider(named: provider).vendor) != nil { specs.append(providerSpec) }
        if !voiceKeptLocal, !setup.cloudListening.isEmpty { specs.append(setup.cloudListening) }
        if whisperAllowed { specs.append(ModelServer.whisper.rawValue) }
        if includeLive {
            if LiveProviders.selfHostedVendor(liveProvider) != nil { specs.append(liveProvider) }
            specs += setup.liveHelpers(plannerSpec: providerSpec)
            if !setup.meetings.isEmpty { specs.append(setup.meetings) }  // observer mode is part of Live
        }
        // A company reached through another address (Settings > Providers) is not all of it.
        for p in BrainLaunch.providers {
            guard let account = p.keyAccount, p.name == provider || !modelChoices.jobs(using: account).isEmpty,
                  let name = Disclosure.customServer(provider: p.name, address: brainBaseURL(vendor: p.vendor)), !out.contains(name)
            else { continue }
            out.append(name)
        }
        for spec in specs {
            let ownServer = ModelServer(rawValue: ModelSetup.split(spec).vendor) != nil
            if !ownServer, let account = ModelSetup.keyAccount(spec: spec), !keyIsSaved(account) { continue }
            if let name = Disclosure.recipient(spec: spec, baseURL: { self.brainBaseURL(vendor: $0) }), !out.contains(name) {
                out.append(name)
            }
        }
        return out
    }

    /// Where the Local (Ollama) model runs, as the brain will read it.
    var localBaseURL: String? { brainBaseURL(vendor: "ollama") }

    /// What the connected brain says its safety checker is
    /// (`session.created.decider`); nil before it says so.
    @Published var brainReportsDecider: String?

    /// The safety checker: what the connected brain reported, else what the
    /// brain the app starts will read (environment, then its config file).
    var deciderSpec: String? {
        if let reported = brainReportsDecider { return reported }
        if !setup.safety.isEmpty { return setup.safety }
        return Disclosure.deciderSpec(env: ProcessInfo.processInfo.environment, configText: brainConfigText)
    }

    var brainConfigText: String? { Self.configFileText }

    /// Read at most once a second: Home asks for it several times per redraw.
    static var configFileText: String? {
        let now = ProcessInfo.processInfo.systemUptime
        if let c = configCache, now - c.at < 1 { return c.text }
        let text = readConfigFile()
        configCache = (now, text)
        return text
    }
    private static var configCache: (at: TimeInterval, text: String?)?

    private static func readConfigFile() -> String? {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/handsfree-harness/config.toml")
        return try? String(contentsOf: config, encoding: .utf8)
    }

    /// A vendor's custom base URL as the brain will read it (environment, then
    /// its config file); nil for the company's own API. The onboarding key
    /// check sends the key there, as the brain will.
    func brainBaseURL(vendor: String) -> String? {
        setup.customURL(vendor) ?? Disclosure.baseURL(vendor: vendor, env: ProcessInfo.processInfo.environment, configText: brainConfigText)
    }

    /// Who receives per-app notes (the planner only), named like the disclosure.
    var notesRecipient: String? {
        Disclosure.notesRecipient(provider: provider, model: model, localBaseURL: localBaseURL)
    }

    var disclosureText: String {
        let speaks = voiceOn && !speechService.isLocal ? " " + speechService.disclosure : ""
        return Disclosure.firstRun(recipients: shownRecipients, voiceLocal: voiceStaysLocal(withLive: live || wantsLive),
                                   voiceTo: voiceTo, othersHear: liveHearsToo(withLive: live || wantsLive),
                                   memoryOn: companion.memoryEnabled) + speaks
    }

    /// The apps Private mode shares, as said in a sentence; nil when none is picked.
    var sharedApp: String? { SharedApps.phrase(privateApps) }

    /// Tick or untick an app in Private mode's list.
    func toggleShared(_ name: String) {
        var ids = privateAppIDs
        ids[name] = SharedApps.contains(privateApps, name) ? nil : Self.bundleID(of: name)
        privateAppIDs = ids
        privateApps = SharedApps.toggle(name, in: privateApps)
    }

    /// The bundle id of the running app with this name; nil when two different apps have it.
    static func bundleID(of name: String) -> String? {
        let ids = Set(NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.localizedName == name }
            .map { $0.bundleIdentifier ?? "" })
        return ids.count == 1 ? ids.first.flatMap { $0.isEmpty ? nil : $0 } : nil
    }

    var menuBarActivity: MenuBarActivity {
        MenuBarActivity(label: status == .connected ? label : .idle, microphoneOpen: listening || (live && !muted))
    }

    /// The streaming indicator line, while connected.
    var sendingText: String {
        Disclosure.indicator(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: live),
                             active: menuBarActivity.isActive, voiceLocal: voiceStaysLocal(withLive: live),
                             voiceTo: voiceTo, othersHear: liveHearsToo(withLive: live))
    }

    /// Apps Private mode can share: running apps with a Dock icon, not Handsfree.
    static func shareableApps() -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        let names = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
            .compactMap(\.localizedName)
        return Array(Set(names)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A capture change takes effect on a fresh session.
    func captureChanged(_ changed: Bool) {
        guard changed, session != nil else { return }
        connect()
    }

    func acceptDisclosure() {
        let wanted = needsDisclosure  // something tried to connect before
        let liveWanted = wantsLive
        consent.accept(shownRecipients)
        needsDisclosure = false
        wantsLive = false
        if liveWanted {
            setLive(true)  // connects too when needed
        } else if wanted || !pendingText.isEmpty || demo == .running {
            connect()
        }
    }

    /// Shown under the disclosure when it comes back: the companies added
    /// since the user last agreed (nil on the first run).
    var disclosureNewLine: String? {
        consent.accepted == nil ? nil : Disclosure.newRecipientsLine(consent.unaccepted(shownRecipients))
    }

    var menuBarTitle: String {
        Disclosure.menuBarTitle(capture: captureMode, targetApp: SharedApps.short(privateApps), recipients: recipients(includeLive: live),
                                active: menuBarActivity.isActive, voiceTo: voiceTo)
    }

    /// What the session gets: Demo forces dry run whatever the mode switch says.
    var effectiveMode: InputMode {
        BrainLaunch.effectiveMode(requested: forcedMode ?? mode, provider: provider, driveConsent: driveConsent)
    }

    /// Keychain accounts handed to the brain we start, as environment variables
    /// of that process only: the selected provider's, the Live model's, and
    /// OpenAI's (speech-to-text, safety checker). Read only for our own brain.
    var keyAccountsForBrain: [String] {
        var out = BrainLaunch.brainKeyAccounts(provider: provider, liveProvider: LiveProviders.forApp(liveProvider))
        let more = setup.keyAccounts(plannerVendor: BrainLaunch.provider(named: provider).vendor, live: LiveProviders.forApp(liveProvider),
                                     whisper: voiceLocal && speechModel.isEmpty)
        for a in more where !out.contains(a) { out.append(a) }
        return out
    }

    /// What to say when the app uses a brain it did not start.
    var externalBrainNote: String {
        let account = BrainLaunch.provider(named: provider).keyAccount
        return BrainLaunch.externalBrainNote(brainURL: brainURL, provider: provider,
                                             keySaved: account.map { KeychainStore.has(account: $0) } ?? false)
    }

    /// Checks this app's own permissions for a request, records what it found
    /// for `handsfree-client doctor`, and returns the problem that stops the request.
    /// `--self-test` sessions use gray frames and ask for nothing, so nothing stops them.
    func checkReadiness(for input: InputReadiness.Input) -> InputReadiness.Problem? {
        let permissions = currentPermissions()
        recordStatus(permissions)
        guard !quietSessions else { return nil }
        return InputReadiness.blocking(permissions, for: input)
    }

    /// The grants macOS reports, plus whether this session's capture just
    /// delivered a real frame: the Screen Recording preflight can say no
    /// while capture works, and a frame is the better evidence.
    func currentPermissions(now: Date = Date()) -> InputReadiness.Permissions {
        var p = readPermissions()
        p.screenFramesSeen = InputReadiness.framesSeen(lastFrame: session?.lastScreenFrameAt, now: now)
        return p
    }

    /// Writes the status file `handsfree-client doctor` reads (no keys, no text).
    func recordStatus(_ permissions: InputReadiness.Permissions? = nil) {
        let account = BrainLaunch.provider(named: provider).keyAccount
        let key = account.map { keyIsSaved($0) ? "saved" : "missing" } ?? "not-needed"
        recordReadiness(InputReadiness.Status(checkedAt: Date(), appPath: Bundle.main.bundlePath,
                                              permissions: permissions ?? currentPermissions(), provider: provider,
                                              modelKey: key, talkShortcutProblem: shortcutNote))
    }

    /// Plain-words check before a real run: does the picked provider have a key?
    var missingKey: String? {
        let p = BrainLaunch.provider(named: provider)
        guard let account = p.keyAccount, !KeychainStore.has(account: account) else { return nil }
        return "\(p.name) needs a key. Paste it in Settings > Models."
    }

    /// The task running now. A record a dropped or earlier session left
    /// "active" is not running: showing it left a timer counting for good.
    var current: TaskRecord? { TaskBook.runningTask(session: brainSession, in: tasks) }
    var recent: [TaskRecord] { Array(tasks.filter { $0.state != "active" }.prefix(3)) }

    // MARK: - Session

    private var connectionAttempt = UUID()

    /// Start the local brain if needed (and allowed), then open the session.
    func connect() {
        reconnectWork?.cancel()  // a connect now replaces a scheduled retry
        reconnectWork = nil
        let attempt = UUID()
        connectionAttempt = attempt
        session?.close()
        session = nil
        brainReportsVoiceLocal = nil  // the next brain says for itself
        brainReportsSpecs = []
        brainReportsDecider = nil
        // Nothing is captured or sent before the user accepted the disclosure.
        // The first look is the one exception: it captures nothing, its brain
        // runs the Demo model with no keys on this Mac (OnboardingFlow.firstLookAllowed).
        guard disclosureAccepted || firstLook else {
            status = .off
            needsDisclosure = true
            showDisclosure()
            return
        }
        guard let url = BrainLaunch.sessionURL(brainURL) else {
            let why = "Enter a valid ws:// or wss:// address in Settings > Advanced."
            status = .unreachable(why)
            brainNote = why
            failPending(why)
            endLiveWithoutSession()
            return
        }
        if firstLook, !OnboardingFlow.firstLookAllowed(autoStartBrain: autoStartBrain, brainURL: url.absoluteString,
                                                       sessionOpen: false) {
            status = .off
            failPending("The first look needs Handsfree to start its own engine on this Mac (Settings > Advanced).")
            return
        }
        status = .connecting
        guard autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil else {
            brainNote = brain.running ? nil : externalBrainNote  // keys are never pushed to a brain we did not start
            openSession(at: url)
            return
        }
        brainNote = brain.running ? nil : "Starting the engine"
        ensureBrain(url.absoluteString) { [weak self] outcome in
            // A newer connect() owns the session now; this completion is stale.
            guard let self, self.connectionAttempt == attempt else { return }
            if case .failed = outcome { self.brainHealth(false) } else if outcome == .started { self.brainHealth(true) }
            switch outcome {
            case .started:
                self.brainNote = self.brain.movedNote  // nil unless another program held the port
                self.openSession(at: url)
            case .alreadyRunning where !self.brain.running:
                // Something this app did not start holds the brain's port: it
                // could be another user's process or a sandboxed app, so it
                // gets no session. A brain the user runs
                // on purpose works with "Start the brain automatically" off.
                let why = BrainLaunch.foreignListenerNote(url: url.absoluteString)
                self.brainNote = why
                self.status = .unreachable(why)
                self.failPending(why)
                self.endLiveWithoutSession()
            case .alreadyRunning:
                self.brainNote = nil
                self.openSession(at: url)
            case .failed(let why):
                self.brainNote = why
                self.status = .unreachable(why)
                self.failPending(why)
                self.endLiveWithoutSession()
                if self.reconnectAttempt > 0 { self.recover(after: why) }  // a retry that failed: the next one
            }
        }
    }

    /// Starts the brain we own (or finds one running), then calls `done` on
    /// the main queue; replaced in tests so no real brain starts.
    lazy var ensureBrain: (String, @escaping (BrainProcess.Outcome) -> Void) -> Void = { [unowned self] url, done in
        let accounts = self.brainAccounts
        let read = self.brainKeys
        let (setup, vendor) = (self.setup, BrainLaunch.provider(named: self.provider).vendor)
        self.brain.ensure(brainURL: url, providerSpec: self.brainProviderSpec, arguments: self.brainArguments,
                          settings: self.brainSettings,
                          keys: { setup.engineKeys(read(accounts), plannerVendor: vendor) }, done: done)
    }

    /// No session can open (the brain did not start, for example after a
    /// mode change reconnected Live): Live turns off and closes the mic
    /// instead of showing Listening with audio going nowhere.
    private func endLiveWithoutSession() {
        guard live else { return }
        endLive(notify: false)
        overlay.model.showError("No engine to talk to: Live is off")
    }

    /// A key or the model changed: restart the brain we started so it picks them up.
    func brainSettingsChanged() {
        // Before the consent (a brain left from the first look), never connect:
        // connect() would ask for the disclosure, and accepting it would start
        // a capturing session before the permissions page. Stop the brain; the
        // first connect after the consent starts it with the chosen model.
        if !disclosureAccepted && !firstLook {
            if brainIsRunning() { stopOwnBrain() }
            return
        }
        switch BrainLaunch.settingsChange(brainRunning: brainIsRunning(), sessionOpen: session != nil) {
        case .nothing:
            return
        case .reconnect:
            connect()  // re-apply the effective mode (Demo = dry run)
        case .restart:
            DispatchQueue.global().async { [self] in
                brain.stop()
                DispatchQueue.main.async { self.connect() }
            }
        }
    }

    /// Is the brain this app started running; replaced in tests.
    lazy var brainIsRunning: () -> Bool = { [unowned self] in self.brain.running }
    /// Stops the brain this app started, off the main thread; replaced in tests.
    lazy var stopOwnBrain: () -> Void = { [unowned self] in
        DispatchQueue.global().async { self.brain.stop() }
    }

    /// Applies a provider or model change; replaced in tests to count calls.
    lazy var applyBrainSettings: () -> Void = { [unowned self] in self.brainSettingsChanged() }

    /// Onboarding's model cards. On Run onboarding again while connected, the
    /// running brain and session switch to the new model at once, so frames
    /// never keep going to the old company while the menu bar names the new
    /// one; on a first run nothing is connected yet and nothing else happens.
    /// ChatGPT plan restarts through `setUseChatGPTPlan`.
    func chooseModel(_ name: String) {
        providerPickedForMe = false  // the user chose, even the card the app had picked
        if name == ChatGPTPlan.providerName { setUseChatGPTPlan(true); return }
        guard provider != name else { return }
        if name == "Demo" {
            useDemoModel()
        } else {
            provider = name
            model = ModelChoice.preselectedModel(provider: name)
        }
        applyBrainSettings()
    }

    func failPending(_ why: String) {
        pendingText.removeAll()
        if firstLook {
            firstLookState = .failed(why)
            endFirstLook()
            return
        }
        if demo == .running {
            demo = .failed(why)
            forcedMode = nil  // the next session uses the mode the user picked
        }
    }

    func openSession(at url: URL) {
        session?.close()
        session = nil
        var cfg = SessionConfig()
        if let own = brain.ownerConnection(for: url) {
            // Only the brain this app started, at the address it bound.
            cfg.brainURL = own.url
            cfg.ownerToken = own.token
        } else if autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil {
            // Auto-start on and a local address, but no brain of ours to prove
            // itself (it exited, or never started): never fall back to a
            // session without the proof.
            let why = BrainLaunch.ownBrainMissingNote
            brainNote = why
            status = .unreachable(why)
            failPending(why)
            endLiveWithoutSession()
            if reconnectAttempt > 0 { recover(after: why) }
            return
        } else {
            cfg.brainURL = url
        }
        cfg.mode = effectiveMode
        cfg.driveConsent = driveConsent
        cfg.captureMode = captureMode
        cfg.targetApps = captureMode == .app ? privateApps : []  // Private mode: input and capture stay in those apps
        cfg.targetIDs = privateAppIDs
        cfg.confirmations = confirmRisky
        cfg.confirmCountdown = Double(countdown)
        cfg.captureEnabled = disclosureAccepted
        cfg.pointerTolerance = pointerTolerance
        cfg.capture.includeOwnWindows = letModelSeeHandsfree
        overlay.setVisibleToCapture(letModelSeeHandsfree)
        overlay.setVisibleToRecorders(showInRecordings)
        cfg.drawingsVisible = drawingsVisible
        overlay.drawing.setVisibleToModel(drawingsVisible)
        cfg.speakLive = liveVoice
        cfg.speech = speechSettings
        // Read only when a service speaks; it stays in this process.
        cfg.speechKey = speechKey
        // Push to talk's last path: Apple's speech, on this Mac only.
        cfg.onDeviceSpeech = AppleOnDeviceSpeech()
        cfg.speechLocale = SpeechFallback.locale(voiceLanguage: voiceLanguage)
        if quietSessions || firstLook {
            cfg = Self.withoutCapture(cfg, drawOnScreen: !quietSessions)
        }
        let s = ClientSession(config: cfg, overlay: overlay)
        wire(s)
        status = .connecting
        session = s
        s.start()
    }

    /// What the app does with a session's events. Separate from opening it,
    /// so tests can drive a session that never connects anywhere.
    func wire(_ s: ClientSession) {
        s.events.speechTrouble = { [weak self] why in self?.tell(speechTrouble: why) }
        s.events.connected = { [weak self, weak s] created in
            guard let self, let s, self.session === s else { return }
            self.status = .connected
            self.partGone()  // selected for the engine session before this one
            self.brainSession = created.session
            self.brainReportsVoiceLocal = created.voice_local
            self.brainReportsDecider = created.decider
            // An older brain reports its planner and checker but not `stt`:
            // its speech-to-text is named as unknown unless the voice stays here.
            let reportsJobs = created.provider != nil || created.decider != nil
            var stt = created.voice_local == true
                ? nil : created.stt ?? (reportsJobs ? Disclosure.unknownSpeechSpec : nil)
            // A brain the app did not start uses a Whisper server elsewhere
            // whose address the app does not know: named as unknown.
            if created.voice_local == false, let s = stt, ModelSetup.split(s).vendor == ModelServer.whisper.rawValue,
               Disclosure.recipient(spec: s, baseURL: { self.brainBaseURL(vendor: $0) }) == nil {
                stt = Disclosure.unknownSpeechSpec
            }
            self.brainReportsSpecs = [created.provider, created.decider, stt].compactMap { $0 }
            // The brain sends screen, text or audio to a company the user
            // has not accepted (a hand-started brain with a key in its shell,
            // or a safety checker set outside the config file the app reads):
            // close before anything is sent, and ask with that company named.
            // Queued requests wait for the answer.
            guard self.disclosureAccepted else {
                s.close()
                self.session = nil
                self.status = .off
                if self.live { self.endLive(notify: false) }
                self.needsDisclosure = true
                self.showDisclosure()
                return
            }
            self.rememberedTaskIDs.removeAll()
            if !self.firstLook { self.sendMemory() }  // before any queued request, so its plan gets it
            let queued = self.pendingText
            self.pendingText.removeAll()
            queued.forEach { self.session?.sendText($0.text, replay: $0.replay) }
            if self.reconnectAttempt > 0 {  // back after a drop: say so
                self.reconnectAttempt = 0
                self.notify(.reconnected, state: .done)
            }
            // A reconnect keeps Live on, unless the voice now stays on this Mac.
            if self.live && self.liveMayUseVoice {
                s.startLive(provider: LiveProviders.forApp(self.liveProvider))
                if self.muted { s.setLiveMuted(true) }
            } else if self.live {
                self.endLive(notify: false)
            }
        }
        s.events.disconnected = { [weak self, weak s] why in
            // A session we closed on purpose (reconnect, demo) reports late; ignore it.
            guard let self, let s, self.session === s else { return }
            // Only a connection that was up, or a retry, recovers by itself:
            // a session refused before it opened (Drive without Input
            // Monitoring) would only fail again.
            let lost = self.status == .connected || self.reconnectAttempt > 0
            self.status = .unreachable(why)
            self.failPending(why)
            self.stopMicCheck("The engine stopped.")
            if self.live { self.endLive(notify: false) }
            self.meeting.lost()
            self.partGone()
            if lost { self.recover(after: why) }
        }
        s.events.liveState = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            self.liveDetail = l.error ?? l.provider.map { "\($0.split(separator: ":").last ?? "") · \(Int((l.fps ?? 1).rounded())) fps" }
            self.liveWakes = l.wakes == true
            if self.muted, l.on { self.applyMute() }  // a reconnect while muted
            if !l.on && self.live { self.endLive(notify: false) }
            if l.on { self.meeting.liveIsOn(self) }
        }
        s.events.micLevel = { [weak self, weak s] m in
            guard let self, let s, self.session === s, self.micCheck != nil else { return }
            if m.on { self.micCheck = m } else { self.stopMicCheck(m.note.isEmpty ? "The check ended." : m.note) }
        }
        s.events.partUsed = { [weak self, weak s] in
            guard let self, let s, self.session === s else { return }
            self.partGone()
        }
        s.events.meeting = { [weak self, weak s] m in
            guard let self, let s, self.session === s else { return }
            self.meeting.update(m, session: s)
        }
        s.events.liveSwitch = { [weak self, weak s] said in
            guard let self, let s, self.session === s else { return }
            switch said.to {
            case "mute": self.setMuted(true)
            case "off": self.setLive(false)
            case "on": if self.live { self.setMuted(false) } else { self.setLive(true) }
            default: break
            }
        }
        s.events.say = { [weak self] text in
            self?.demoSaid = text
            self?.showAnswer(text)
        }
        s.events.label = { [weak self] l in self?.label = BuddyState(label: l.label) }
        // The companion shows the brain's resting Listening only while the
        // mic is open; the stall stop (`checkMicrophoneAudio`) closes it too.
        s.microphoneOpen = { [weak self] in self.map { $0.listening || ($0.live && !$0.muted) } ?? false }
        s.events.task = { [weak self] t in self?.taskUpdated(t) }
        s.events.commandDone = { [weak self] c, out in
            if c.line.hasPrefix("type ") { self?.insertFinished(ok: out.ok, dryRun: c.mode == InputMode.dryRun.rawValue) }
            self?.commandDone(c, out)
        }
        s.events.error = { [weak self] e in
            if e.code == "insert" || e.code == "bad_event" { self?.insertFinished(ok: false, dryRun: false) }
            // The overlay shows the short line (ClientSession); when that
            // line could not say it all, the card has the whole reason.
            let n = CompanionNotice.error(code: e.code, message: e.message)
            if n.full != n.short { self?.showProblem(n.full) }
        }
        s.events.willAct = { [weak self] p in self?.uncover(p) }
        s.events.clock = { [weak self] c in self?.clock(c) }
        s.events.log = { NSLog("Handsfree: %@", $0) }
    }

    /// `replay`: History's "Replay in Dry-run". The title may have been written
    /// by the model or the Live model, so the brain starts it as a model task
    /// (origin "model") and it never becomes a remembered task or preference.
    /// A command typed in the box. What is being written on Home stays there.
    func askFromBox(_ text: String) -> Bool {
        let kept = draft
        guard ask(text) else { return false }
        draft = kept
        overlay.model.transcript(text)
        return true
    }

    /// False when it could not be sent; it was said why.
    @discardableResult
    func ask(_ text: String, replay: Bool = false) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        reopenBox()
        // Name a missing permission now, instead of sending a request no frame can follow.
        if let problem = checkReadiness(for: .typed) {
            notify(CompanionNotice(short: problem.short, full: problem.full), state: .error)
            return false  // the draft stays, so the request can be sent again once it is fixed
        }
        if let session, status == .connected, disclosureAccepted {
            session.sendText(t, replay: replay)  // also resumes input after a stop
        } else {
            // Sent once the session is up (the brain may take a few seconds to start).
            pendingText.append(PendingText(text: t, replay: replay))
            if status != .connecting { connect() }
        }
        draft = ""
        return true
    }

    // MARK: - First-run dry run

    var demoSaid = ""
    var demoTaskID: String?

    /// Onboarding's "Use the Demo model": the scripted model, no key, no network.
    func useDemoModel() {
        provider = "Demo"
        model = BrainLaunch.provider(named: "Demo").defaultModel
    }

    /// A safe first run: a dry-run session (nothing is posted to any app) with
    /// the picked model, or the scripted Demo model when no key is set.
    func runDemo() {
        if let missing = missingKey {
            demo = .failed(missing + " Or go back and pick the Demo model.")
            return
        }
        demo = .running
        demoInstant = false
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = ["Find the most obvious button on screen and say what it does. Dry run: do not change anything."]
        connect()
    }

    /// The first value moment, before any key: an instant command in a dry
    /// run. The brain matches "scroll down" before any model call, so it
    /// works with no model key and makes no network call.
    var demoInstant = false
    static let instantDemoText = "scroll down"

    func runInstantDemo() {
        demo = .running
        demoInstant = true
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = [PendingText(text: Self.instantDemoText)]
        connect()
    }

    // MARK: - First look (agent page, before the disclosure)

    /// Offered when the app can start its own brain on this Mac and nothing is connected.
    var firstLookAvailable: Bool {
        OnboardingFlow.firstLookAllowed(autoStartBrain: autoStartBrain, brainURL: brainURL, sessionOpen: session != nil)
    }

    /// Keychain accounts read for the brain we start: none during the first look.
    var brainAccounts: [String] { firstLook ? [] : keyAccountsForBrain }

    /// The model spec the brain we start gets: the Demo model during the first look.
    var brainProviderSpec: String {
        firstLook ? BrainLaunch.spec(provider: OnboardingFlow.firstLookProvider, model: "") : providerSpec
    }

    /// A session that captures nothing: plain gray frames, no input tap, no
    /// voice and no Keychain read. `drawOnScreen`: the companion may still
    /// show where it would act (the first look); the self-test draws nothing.
    static func withoutCapture(_ base: SessionConfig, drawOnScreen: Bool) -> SessionConfig {
        var cfg = base
        cfg.captureEnabled = false
        cfg.blankFrames = true
        cfg.inputTap = false
        cfg.flyToTargets = drawOnScreen && base.flyToTargets
        cfg.speakLive = false
        cfg.speech = nil  // silent: no spoken `say`, no Keychain read for a cloud voice
        cfg.speechKey = { nil }
        cfg.onDeviceSpeech = nil
        return cfg
    }

    /// "See it work first": "scroll down" as a dry run, before any key,
    /// consent or permission. The brain matches it before any model call.
    func runFirstLook() {
        guard firstLookAvailable, !firstLook else { return }
        firstLook = true
        firstLookState = .running
        firstLookMS = nil
        firstLookTaskID = nil
        firstLookStarted = audioClock()
        forcedMode = .dryRun
        pendingText = [PendingText(text: Self.instantDemoText)]
        connect()
    }

    /// Closes the first look's session, and stops its brain while the consent
    /// is not given. After the consent the next connect restarts the brain
    /// with the chosen model and its keys (BrainProcess.ensure restarts on a
    /// new model spec or new keys).
    func endFirstLook() {
        firstLook = false
        forcedMode = nil
        pendingText.removeAll()
        session?.close()
        session = nil
        status = .off
        // No Demo brain stays behind before the consent; after it, the next
        // connect restarts the brain with the chosen model anyway.
        if !disclosureAccepted && brainIsRunning() { stopOwnBrain() }
    }

    /// Called from task updates; finishes the demo and returns to the chosen mode.
    func demoProgress(_ t: TaskUpdated) {
        if firstLook {
            if firstLookTaskID == nil { firstLookTaskID = t.task_id }
            guard t.task_id == firstLookTaskID, t.state == "done" || t.state == "stopped" else { return }
            firstLookMS = firstLookStarted.map { Int(((audioClock() - $0) * 1000).rounded()) }
            firstLookState = t.state == "done" ? .done(planned: 0, said: "")
                : .failed(t.notes?.last ?? "The first look stopped before it finished.")
            endFirstLook()
            return
        }
        guard demo == .running else { return }
        if demoTaskID == nil { demoTaskID = t.task_id }
        guard t.task_id == demoTaskID, t.state == "done" || t.state == "stopped" else { return }
        let key = TaskBook.run(session: brainSession, task: t.task_id)
        let planned = tasks.first { $0.run == key }?.steps.count ?? 0
        demo = t.state == "done" ? .done(planned: planned, said: demoSaid)
            : .failed(t.notes?.last ?? "The dry run stopped before it finished.")
        forcedMode = nil
        connect()
    }

    func stop() {
        pendingText.removeAll()  // a request still waiting for the brain is dropped too
        session?.userStop()
        dropPart()
        cancelFirstLook("Stopped before it finished.")
    }

    /// Ends a first look that did not finish (Stop, a mode change).
    func cancelFirstLook(_ why: String) {
        guard firstLook else { return }
        firstLookState = .failed(why)
        endFirstLook()
    }

    /// What the microphone check hears; nil while it is off.
    @Published private(set) var micCheck: MicLevel?
    /// Why it ended or did not start.
    @Published private(set) var micCheckNote: String?

    // MARK: - Microphone audio arrival

    /// Starts the watchdog for one capture run and wires the mic callbacks to
    /// that run's generation, so a late callback from an earlier run is ignored.
    private func beginAudioCapture(requiresLive: Bool) {
        audioWarningShowing = false
        audioWatchLock.lock()
        audioGeneration &+= 1
        let gen = audioGeneration
        audioWatch.start(now: audioClock())
        audioWatchLock.unlock()
        mic.onLevel = { [weak self] lv in
            DispatchQueue.main.async {
                guard let self, self.audioGeneration == gen else { return }
                // Muted with the mic open (it waits for "unmute"): the meter rests.
                self.overlay.model.setMicLevel(self.muted ? 0 : lv)
            }
        }
        mic.onChunk = { [weak self] c in
            guard let self else { return }
            self.audioWatchLock.lock()
            let current = self.audioGeneration
            self.audioWatchLock.unlock()
            guard current == gen else { return }
            if requiresLive && !self.live { return }
            self.audioSeq &+= 1
            // Without echo cancellation it would hear itself speak, and answer itself.
            let deaf = requiresLive && !self.mic.cancelsEcho && self.session?.speaking == true
            self.session?.sendAudio(deaf ? Data(count: c.count) : c, seq: self.audioSeq)
            self.noteAudio(gen, at: self.audioClock())
        }
        stopAudioWatch?()
        stopAudioWatch = startAudioWatch { [weak self] in self?.checkMicrophoneAudio() }
    }

    private func endAudioCapture() {
        stopAudioWatch?()
        stopAudioWatch = nil
        audioWarningShowing = false
        audioWatchLock.lock()
        audioGeneration &+= 1
        audioWatch.stop()
        audioWatchLock.unlock()
    }

    private func noteAudio(_ gen: Int, at t: TimeInterval) {
        audioWatchLock.lock()
        let recovered = gen == audioGeneration ? audioWatch.pcm(now: t) : false
        audioWatchLock.unlock()
        guard recovered else { return }
        if Thread.isMainThread {
            clearAudioWarning()
        } else {
            DispatchQueue.main.async { [weak self] in self?.clearAudioWarning() }
        }
    }

    /// The pill may show the warning, or Idle once the overlay's 4 s error
    /// reset ran, or Listening: in any of these the mic is the news.
    /// Never over a pending confirmation (leaving Waiting answers it no) or
    /// the agent's own Thinking or Working.
    private var pillShowsMicState: Bool {
        let m = overlay.model
        return m.state == .idle || m.state == .listening || (m.state == .error && m.labelText == Self.noAudioWarning)
    }

    private func clearAudioWarning() {
        guard audioWarningShowing else { return }
        audioWarningShowing = false
        if listening || live, pillShowsMicState {
            overlay.model.set(state: .listening)
        }
    }

    /// No PCM for this long (the warning came at `MicrophoneAudioWatch`'s
    /// 2 s, then 10 s more): the capture is stopped, with a clear message.
    static let micStopAfter: TimeInterval = MicrophoneAudioWatch.defaultTimeout + 10
    static let liveMicStopped = "Microphone stopped: Live is off"
    static let talkMicStopped = "Microphone stopped: no sound"

    /// Called while capture is active: warns once no PCM arrived for the
    /// watchdog's timeout, keeps the warning on the pill while the stall goes
    /// on (the overlay clears errors after 4 s), and after `micStopAfter`
    /// without PCM stops: Live ends, push to talk stops listening. Quiet
    /// audio still delivers PCM, so it stays healthy.
    func checkMicrophoneAudio() {
        guard listening || live else { return }
        let now = audioClock()
        audioWatchLock.lock()
        let stalled = audioWatch.check(now: now)
        let stalledFor = audioWatch.stalledFor(now: now)
        audioWatchLock.unlock()
        if let stalledFor, stalledFor >= Self.micStopAfter {
            if live {
                endLive(notify: true)
                overlay.model.showError(Self.liveMicStopped)
            } else {
                stopListening()
                overlay.model.showError(Self.talkMicStopped)
            }
            return
        }
        // The first warning too waits for a free pill: over Waiting it would
        // answer the pending confirmation no. Once the pill is free, the next
        // check shows it (audioWarningShowing is set either way).
        if stalled { audioWarningShowing = true }
        if audioWarningShowing, stalledFor != nil, pillShowsMicState, overlay.model.labelText != Self.noAudioWarning {
            overlay.model.showError(Self.noAudioWarning)
        }
    }

    // MARK: - Live

    /// Live on: the mic streams continuously to the live model, which watches
    /// the screen and acts through the same safety gate and modes.
    func setLive(_ on: Bool) {
        if on == live { return }
        if !on { wantsLive = false; endLive(notify: true); return }
        stopMicCheck()
        reopenBox()
        // Live streams the mic to its model: refused while the voice stays on
        // this Mac (the brain refuses it too), before asking for any consent,
        // unless the Live model itself runs on this Mac (local-realtime on loopback).
        if !liveMayUseVoice {
            wantsLive = false
            notify(.liveRefused(model: LocalSpeechModel.named(speechModel), whisperServer: voiceLocal,
                                elsewhere: whisperElsewhere != nil), state: .error)
            return
        }
        // The Live model's company must be in what the user accepted; if it
        // is new, ask first (accepting turns Live on). No audio or frame before.
        guard consent.covers(recipients(includeLive: true)) else {
            wantsLive = true
            needsDisclosure = true
            showDisclosure()
            return
        }
        if listening { stopListening() }
        mic.deviceID = chosenMicrophone
        beginAudioCapture(requiresLive: true)
        do { try mic.start() } catch {
            endAudioCapture()
            overlay.model.showError("Microphone unavailable")
            return
        }
        live = true
        liveDetail = "Starting"
        if let session, status == .connected { session.startLive(provider: LiveProviders.forApp(liveProvider)) } else if status != .connecting { connect() }
        overlay.model.set(state: .listening)
    }

    func endLive(notify: Bool) {
        guard live else { return }
        live = false
        muted = false
        micClosedByMute = false
        liveDetail = nil
        // Stopped by the user, the engine still answers with the notes; else it is gone.
        if !notify { meeting.lost() }
        meeting.liveWentOff()
        mic.stop()
        endAudioCapture()
        if notify { session?.stopLive() }
        overlay.model.setMicLevel(0)
        overlay.model.set(state: .idle)
    }

    // MARK: - A part of the screen to ask about

    /// The shortcut: drag over a part of the screen, then ask about it, by
    /// typing or by voice. Pressed again, or with Esc, it drops the last one.
    func selectPart() {
        if partPicker.picking { return partPicker.cancel() }
        reopenBox()
        dropPart()
        guard let session, status == .connected, disclosureAccepted else {
            overlay.model.showError("Handsfree is not connected")
            if status != .connecting { connect() }
            return
        }
        session.resumeInput()  // as any new request after a stop
        partPicker.pick { [weak self, weak session] rect in
            guard let self, let rect, let session, self.session === session else { return }
            session.selectPart(rect) { [weak self] taken in
                guard let self, self.session === session else { return }
                guard taken else {
                    self.overlay.model.showError("That part could not be captured")
                    return
                }
                self.partSelected = true
                self.partOutline.show(rect)
                self.partPicks += 1
                let pick = self.partPicks
                // Forgotten: the engine drops it after five minutes too (server/part.py).
                DispatchQueue.main.asyncAfter(deadline: .now() + 290) { [weak self] in
                    if let self, self.partPicks == pick { self.dropPart() }
                }
                if self.listening || (self.live && !self.muted) {
                    self.overlay.model.say("Ask about the part you selected.")
                } else {
                    self.askAboutPart()
                }
            }
        }
    }

    /// Forgets the selected part, here and in the engine.
    func dropPart() {
        guard partSelected else { return }
        partGone()
        session?.clearPart()
    }

    /// Its question was asked, or the engine that had it is gone.
    func partGone() {
        partSelected = false
        partOutline.hide()
    }

    /// The Live shortcut.
    func toggleLive() { setLive(!live) }

    /// The approve shortcut: "Now" on the confirmation that is showing. The
    /// pill's own checks still apply (not in its first half second, never
    /// while Handsfree itself is posting input).
    func approvePending() {
        guard overlay.model.confirm != nil else {
            overlay.model.say("Nothing is waiting for your OK.")
            return
        }
        overlay.model.answerConfirm(true, source: .key)
    }

    /// The microphone in the box: mute or unmute while Live is on, else
    /// speak, and press again to send.
    func microphoneButton() {
        if live { return toggleMute() }
        if listening { stopListening() } else { startListening() }
    }

    /// The box was closed. Nothing goes on out of sight: Live goes off, and
    /// what runs stops. (While notes are taken there is no close button.)
    func closeBox() {
        barShown = false
        let running = listening || [.thinking, .working, .waiting].contains(overlay.model.state)
        if listening { stopListening() }
        if live { setLive(false) }
        if running { stop() }
    }

    /// Handsfree is opened or used again, so its box is back (unless Settings has it off).
    func reopenBox() {
        if overlay.model.closed { overlay.model.closed = false }
        if barShown != showBuddy { barShown = showBuddy }
        if showBuddy { overlay.raise() }
    }

    /// The switch on Home and the menu-bar icon's menu.
    func setBar(_ on: Bool) {
        if !on { return overlay.model.close() }
        if showBuddy { reopenBox() } else { showBuddy = true }
    }

    /// Starts meeting notes: in the room (true), or of an online meeting (set by the app delegate).
    var takeNotes: (Bool) -> Void = { _ in }

    /// Gets the app's window out of the way of a place on the screen (set by the app delegate).
    var uncover: (CGPoint) -> Void = { _ in }

    /// Where the user left the box on the screen (global points), nil = its own place.
    var savedBox: CGPoint? {
        get {
            guard let a = defaults.array(forKey: "boxAt") as? [Double], a.count == 2 else { return nil }
            return CGPoint(x: a[0], y: a[1])
        }
        set {
            if let p = newValue {
                defaults.set([Double(p.x), Double(p.y)], forKey: "boxAt")
            } else {
                defaults.removeObject(forKey: "boxAt")
            }
            overlay.savedBox = newValue
        }
    }

    /// The text in the box: what was heard and what it says.
    var showWords: Bool {
        get { defaults.object(forKey: "showWords") as? Bool ?? true }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: "showWords")
        }
    }

    /// Captions on Home and in Settings.
    func setCaptions(_ on: Bool) {
        if overlay.model.showsWords == on { showWords = on } else { overlay.model.toggleWords() }
    }

    func resetBox() {
        reopenBox()
        savedBox = nil
        overlay.placeBox()
    }

    /// A new topic (the button beside Live, or the shortcut): Live starts
    /// empty. Works with Live off too, for the next time it is on. The engine
    /// answers in the bubble.
    func freshTopic() {
        guard let session, status == .connected else {
            overlay.model.showError("Handsfree is not connected")
            return
        }
        session.freshTopic()
    }

    /// The mute shortcut. Without Live there is nothing to mute: say how to start it.
    func toggleMute() {
        guard live else {
            overlay.model.set(state: .idle, text: "Live is off")
            return
        }
        setMuted(!muted)
    }

    func setMuted(_ on: Bool) {
        guard live, on != muted else { return }
        muted = on
        session?.setLiveMuted(on)
        applyMute()
    }

    /// The microphone and the companion, as `muted` says.
    private func applyMute() {
        if muted {
            if !liveWakes, !micClosedByMute {
                mic.stop()
                endAudioCapture()
                micClosedByMute = true
            }
            overlay.model.setMicLevel(0)
            // Never over a pending confirmation: leaving Waiting answers it no.
            if pillShowsMicState { overlay.model.set(state: .idle, text: "Muted") }
            overlay.model.say(unmuteHint)
        } else {
            if micClosedByMute {
                micClosedByMute = false
                mic.deviceID = chosenMicrophone
                beginAudioCapture(requiresLive: true)
                do { try mic.start() } catch {
                    endLive(notify: true)
                    overlay.model.showError("Microphone unavailable")
                    return
                }
            }
            if pillShowsMicState { overlay.model.set(state: .listening) }
        }
    }

    /// How to be heard again.
    var unmuteHint: String {
        let keys = companion.mute.map { "press \($0.display)" }
        let voice = liveWakes ? "say \u{201C}Handsfree, unmute\u{201D}" : nil
        let ways = [keys, voice].compactMap { $0 }
        return ways.isEmpty ? "Muted. Unmute on Handsfree\u{2019}s Home page." : "Muted. To unmute, \(ways.joined(separator: " or "))."
    }

    /// Push to talk: hold ⌃Space. In Live mode the mic is already open.
    func startListening() {
        stopMicCheck()
        session?.stopSpeaking()  // the talk shortcut silences Handsfree at once
        testVoice?.stop()
        guard !listening, !live else { return }
        reopenBox()
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        // A denied microphone records silence: say so instead of showing Listening.
        if let problem = checkReadiness(for: .spoken) {
            notify(CompanionNotice(short: problem.short, full: problem.full), state: .error)
            return
        }
        if session == nil || status != .connected { connect() }
        session?.resumeInput()
        mic.deviceID = chosenMicrophone
        session?.beginTalk()
        beginAudioCapture(requiresLive: false)
        do {
            try mic.start()
            listening = true
            overlay.model.set(state: .listening)
        } catch {
            endAudioCapture()
            overlay.model.showError("Microphone unavailable")
        }
    }

    func stopListening() {
        guard listening, !live else { return }
        mic.stop()
        endAudioCapture()
        listening = false
        session?.endAudio()
        overlay.model.set(state: .thinking)
    }

    // MARK: - The microphone check (Settings > Voice)

    /// Opens the microphone to show how loud it is and whether Live would
    /// hear it. The engine only measures the sound, and ends it after a minute.
    func startMicCheck() {
        guard micCheck == nil else { return }
        micCheckNote = nil
        guard !live, !listening else { micCheckNote = "Turn off Live first, then check again."; return }
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        if let problem = checkReadiness(for: .spoken) { micCheckNote = problem.full; return }
        guard let session, status == .connected else {
            micCheckNote = "Handsfree is still starting. Try again in a moment."
            if status != .connecting { connect() }
            return
        }
        micCheck = MicLevel(on: true)
        session.checkMicrophone(true)  // first: from here the sound is for the check alone
        mic.deviceID = chosenMicrophone
        beginAudioCapture(requiresLive: false)
        do { try mic.start() } catch {
            endAudioCapture()
            session.checkMicrophone(false)
            micCheck = nil
            micCheckNote = "Microphone unavailable"
        }
    }

    func stopMicCheck(_ note: String? = nil) {
        guard micCheck != nil else { return }
        mic.stop()  // its last piece goes out before the engine is told
        endAudioCapture()
        session?.checkMicrophone(false)
        micCheck = nil
        micCheckNote = note
        overlay.model.setMicLevel(0)
    }

    // MARK: - Companion: microphone, answer, memory

    /// The saved microphone when it is connected; nil = system default.
    var chosenMicrophone: UInt32? {
        guard companion.microphoneUID != nil else { return nil }
        return MicrophoneChoice.resolve(uid: companion.microphoneUID, in: microphones.inputDevices())?.id
    }

    func showAnswer(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, forcedMode == nil else { return }  // the first-run dry run shows its own result
        answer = t
        answerNote = nil
        answerIsProblem = false
    }

    /// What went wrong, in full, in the answer card ("What happened").
    func showProblem(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        answer = t
        answerNote = nil
        answerIsProblem = true
    }

    /// The companion says it in a few words (40 characters at most), the
    /// bubble next to it and the card say it in full.
    func notify(_ n: CompanionNotice, state: BuddyState) {
        overlay.model.set(state: state, text: n.short)
        overlay.model.say(n.full)
        showProblem(n.full)
    }

    /// The connection dropped: say so, and try again by itself on the
    /// policy's schedule. After the last try it says it gave up, and the
    /// next request (or Settings) tries again.
    func recover(after why: String) {
        guard disclosureAccepted else {
            reconnectAttempt = 0
            return
        }
        reconnectAttempt += 1
        guard let delay = reconnectPolicy.delay(before: reconnectAttempt) else {
            reconnectAttempt = 0
            notify(.gaveUp(reason: why, tries: reconnectPolicy.tries), state: .error)
            return
        }
        notify(.reconnecting(reason: why, attempt: reconnectAttempt, of: reconnectPolicy.tries), state: .error)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.reconnectAttempt > 0 else { return }
            self.connect()
        }
        reconnectWork = work
        scheduleReconnect(delay, work)
    }

    /// Runs a retry after its delay; replaced in tests so it runs at once.
    lazy var scheduleReconnect: (Double, DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func copyAnswer() {
        guard let answer else { return }
        answerNote = AnswerActions.copy(answer, to: pasteboard) ? "Copied" : "Could not copy"
    }

    /// Type the answer into the focused field of the app the user was in.
    /// The brain runs it as a `type` command through the safety gate, in the
    /// current mode (Dry run only shows it). Handsfree steps back first so
    /// focus goes back to that app.
    func insertAnswer(after delay: TimeInterval = 0.35) {
        guard let answer else { return }
        guard let session, status == .connected else {
            answerNote = "Not connected to the engine."
            return
        }
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.session === session else { return }
            self.insertPending = session.insertAnswer(answer)
            self.answerNote = self.insertPending ? "Inserting" : "Nothing to insert"
        }
    }

    /// An Insert waits for its `type` command or for the brain's error.
    var insertPending = false

    func insertFinished(ok: Bool, dryRun: Bool) {
        guard insertPending else { return }
        insertPending = false
        answerNote = !ok ? "Insert did not run" : dryRun ? "Dry run: planned, nothing typed" : "Inserted"
    }

    /// Task ids of this session already in memory (ids restart per brain session).
    var rememberedTaskIDs = Set<String>()

    func remember(task: String) {
        memory.record(task: task)
        sendMemory()
    }

    /// The planner context for the brain: the memory when on, else "".
    var memoryContext: String { companion.memoryEnabled ? memory.context() : "" }

    func sendMemory() {
        guard status == .connected else { return }
        session?.setMemory(memoryContext)
    }

    func clearMemory() {
        try? memory.clear()
        sendMemory()
        objectWillChange.send()
    }

    // MARK: - Task bookkeeping

    func taskUpdated(_ t: TaskUpdated) {
        TaskBook.update(t, session: brainSession, mode: effectiveMode.rawValue, in: &tasks)
        // Task ids restart with each brain session; this set is cleared on connect.
        if MemoryPolicy.remembers(t, memoryOn: companion.memoryEnabled, firstRun: forcedMode != nil),
           rememberedTaskIDs.insert(t.task_id).inserted {
            remember(task: t.title)
        }
        HistoryStore.save(tasks, session: brainSession)
        demoProgress(t)
    }

    func commandDone(_ c: WireCommand, _ out: ExecOutcome) {
        var s = Step(id: c.cmd_id, line: c.line, text: Step.words(for: c.line), status: out.ok ? .done : .failed, ok: out.ok, via: out.via)
        if let w = confirmStarted.removeValue(forKey: c.cmd_id) { s.waitedMs = Date().timeIntervalSince(w) * 1000 }
        TaskBook.record(s, session: brainSession, in: &tasks)
    }

    func clock(_ c: ClockReport) {
        guard let (i, j) = TaskBook.stepIndex(cmd: c.cmd_id, session: brainSession, in: tasks) else { return }
        tasks[i].steps[j].see = c.obs
        tasks[i].steps[j].send = c.net
        tasks[i].steps[j].think = c.inf
        tasks[i].steps[j].act = c.disp
        tasks[i].steps[j].app = c.app
        tasks[i].steps[j].check = c.fb
        HistoryStore.save(tasks, session: brainSession)
    }
}

extension Step {
    /// Plain words for a command line ("click 712 116" -> "Clicked").
    static func words(for line: String) -> String {
        guard let c = CommandParser.parse(line)?.command else { return line }
        switch c {
        case .type(let t): return "Typed \"\(t)\""
        case .click: return "Clicked"
        case .double: return "Double-clicked"
        case .press(let k): return "Pressed \(k.joined(separator: "+"))"
        case .scroll: return "Scrolled"
        case .drag: return "Dragged"
        case .move: return "Moved"
        case .wait(let ms): return "Waited \(ms) ms"
        case .say(let t): return "Said \"\(t)\""
        case .done(let t): return t.isEmpty ? "Done" : t
        case .inspect: return "Looked closer"
        case .pressElement: return "Pressed"
        case .typeElement(_, let t): return "Typed \"\(t)\""
        case .focusElement: return "Focused"
        case .open(let name): return "Opened \(name)"
        case .pointAt(_, _, let l), .pointElement(_, let l): return l.isEmpty ? "Pointed" : "Pointed at \"\(l)\""
        case .draw(let d): return DrawWords.done(d)
        case .clearInk: return "Cleared the drawings"
        default: return line
        }
    }
}

enum HistoryStore {
    /// Off for `--self-test`: its dry run never reads or joins the user's history.
    static var enabled = true
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("HandsfreeHarness")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }
    static func load() -> [TaskRecord] {
        guard enabled, let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([TaskRecord].self, from: d)) ?? []
    }
    static func save(_ t: [TaskRecord], session: String?) {
        guard enabled else { return }
        if let d = try? JSONEncoder().encode(TaskBook.retainingHistory(t, session: session)) { try? d.write(to: url, options: .atomic) }
    }
}

/// Permission checks; none of these prompt.
final class PermissionsModel: ObservableObject {
    @Published var screen = CGPreflightScreenCaptureAccess()
    @Published var accessibility = AXIsProcessTrusted()
    // Microphone state lives in MicrophonePermission (HandsfreeClient/Audio.swift).
    private var timer: Timer?

    func poll() {
        stopPolling()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }
    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }
    /// This app's grants as `InputReadiness` reads them (no prompt).
    static var current: InputReadiness.Permissions {
        let mic: InputReadiness.Microphone = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .allowed
        case .denied: .denied
        case .restricted: .restricted
        default: .notAsked
        }
        return InputReadiness.Permissions(screenRecording: CGPreflightScreenCaptureAccess(),
                                          accessibility: AXIsProcessTrusted(), microphone: mic)
    }
    /// Accessibility, Screen Recording and Microphone are all allowed (no prompt).
    static var allGranted: Bool {
        AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
    static func open(_ pane: String) {
        // macOS lists an app under a privacy setting only after the app has asked for it.
        switch pane {
        case "Privacy_Microphone":
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
                return
            }
        case "Privacy_ScreenCapture":
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        case "Privacy_Accessibility":
            if !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        default: break
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}
