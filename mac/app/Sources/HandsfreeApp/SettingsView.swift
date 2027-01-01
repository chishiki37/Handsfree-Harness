import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// Settings: one page of cards at a time, picked in the sidebar (`MainView`).
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", models = "Models", providers = "Providers", harness = "Harness", voice = "Voice", safety = "Safety", privacy = "Privacy"
        case shortcuts = "Shortcuts", advanced = "Advanced", about = "About"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: return "switch.2"
            case .models: return "square.stack.3d.up"
            case .providers: return "building.2"
            case .harness: return "brain"
            case .voice: return "mic"
            case .safety: return "checkmark.shield"
            case .privacy: return "lock"
            case .shortcuts: return "command"
            case .advanced: return "slider.horizontal.3"
            case .about: return "info.circle"
            }
        }
    }

    @ObservedObject var state: AppState
    @StateObject var appNotes = AppNotesModel()
    @ViewState var reportNote: String?
    /// The apps ticked for instructions, and what is being written for each.
    @ViewState var noteApps: [String] = []
    @ViewState var noteTexts: [String: String] = [:]
    /// The app whose notes Remove is about to delete (asks first).
    @ViewState var removeNotesApp: String?

    var body: some View {
        page.toggleStyle(CanopySwitch())
    }

    @ViewBuilder var page: some View {
        switch state.settingsPane {
        case .general: general
        case .models: ModelsPane(state: state)
        case .providers: ProvidersPane(state: state)
        case .harness: HarnessPane(state: state)
        case .voice: voice
        case .safety: safety
        case .privacy: privacy
        case .shortcuts: shortcuts
        case .advanced: advanced
        case .about: about
        }
    }

    // MARK: - General

    var general: some View {
        SettingsPage("General") {
            Card("Behaviour") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("How it acts").font(T.body).foregroundStyle(P.ink)
                    ModeSegments(mode: $state.mode, driveAllowed: state.driveConsent)
                    Note(state.mode.note)
                }
                SettingRow("Speed", note: "Careful waits for the screen to settle after every step.") {
                    HStack(spacing: 6) {
                        Text("Careful").font(T.caption).foregroundStyle(P.ink3)
                        Slider(value: $state.speed, in: 0...1, step: 0.5).frame(width: 120).accessibilityLabel("Speed")
                        Text("Fast").font(T.caption).foregroundStyle(P.ink3)
                    }
                }
            }
            Card("On screen") {
                SwitchRow("Show the bar", note: "What Handsfree is doing. Click its text to type a command, talk (in Live: mute), stop what runs, or open Home, where the other options are. Point at it for a close button: closed, it comes back when you next open or use Handsfree. Questions still show when this is off.",
                          isOn: $state.showBuddy)
                SettingRow("Where the bar is", note: "Drag it anywhere. It stays there.") {
                    Button("Put it back") { state.resetBox() }.buttonStyle(SecondaryButton())
                }
                SwitchRow("Let Handsfree draw on my screen",
                          note: "Boxes, arrows, numbered steps, notes and written answers. Esc clears them; click one to dismiss it.",
                          isOn: $state.drawingOn)
                SwitchRow("Let the model see its drawings",
                          note: "On: the drawings are in the screenshots, so the model can check where it drew. Private mode never includes them.",
                          isOn: $state.drawingsVisible)
            }
            Card("Startup") {
                SwitchRow("Open Handsfree at login", note: launchNote, isOn: Binding(get: { launchAtLogin }, set: { on in
                    state.loginItem.set(on)
                    launchAtLogin = state.loginItem.isOn
                    launchNote = state.loginItem.note
                }))
                SettingRow("Setup", note: "Opens the first-run setup from the start. Your settings and consent stay.") {
                    Button("Run setup again") { state.runOnboarding() }.buttonStyle(SecondaryButton())
                }
            }
            .onAppear {
                launchAtLogin = state.loginItem.isOn
                launchNote = state.loginItem.note
            }
        }
    }

    @ViewState var launchAtLogin = false
    @ViewState var launchNote: String?

    // MARK: - Safety

    var safety: some View {
        SettingsPage("Safety") {
            Card("Before it acts") {
                SwitchRow("Ask before sending, deleting, paying or entering a password",
                          note: "Off: Handsfree asks only before quitting an app or closing a window or tab.", isOn: $state.confirmRisky)
                SettingRow("Countdown", note: "How long a confirmation waits. If you don't choose Now, Handsfree does not do it.") {
                    Stepper(value: $state.countdown, in: 1...10) {
                        Text("\(state.countdown) s").font(T.mono.monospacedDigit()).foregroundStyle(P.ink)
                    }
                }
            }
            Card("Taking control") {
                SwitchRow("Allow Drive mode", note: "Drive uses your real mouse and keyboard. Press Esc twice to stop.", isOn: $state.driveConsent)
                SettingRow("Pointer tolerance", note: state.pointerTolerance.note + " Used in Drive and Dry-run.") {
                    PillPicker("Pointer tolerance", selection: $state.pointerTolerance,
                               options: PointerTolerance.allCases.map { (value: $0, title: $0.title) })
                }
                SettingRow("Stop") { Text("Esc twice, always on").font(T.body).foregroundStyle(P.ink2) }
            }
        }
    }

    // MARK: - Advanced

    var advanced: some View {
        SettingsPage("Advanced") {
            Card("Engine") {
                Note("The engine is the background program that runs your requests and calls the models. It is not a model itself. Handsfree starts it for you, so you should not need to change anything here.")
                SettingRow("Status") {
                    HStack(spacing: 10) {
                        statusDot
                        if case .unreachable = state.status { Button("Retry") { state.connect() }.buttonStyle(SecondaryButton()) }
                    }
                }
                if let note = state.brainNote { Note(note).textSelection(.enabled) }
                SwitchRow("Start the engine automatically",
                          note: "Off: Handsfree uses an engine you started yourself, with that engine's own models and keys. The choices under Models then have no effect.",
                          isOn: $state.autoStartBrain)
                SettingRow("Address") {
                    CommitField("Engine address", prompt: Handsfree.defaultBrainURL, value: state.brainURL, width: 290) { url in
                        state.brainURL = url.isEmpty ? Handsfree.defaultBrainURL : url
                        state.connect()
                    }
                }
            }
            Card("Other options") {
                Note("Names it should spell your way, a wake word and more are in ~/.config/handsfree-harness/config.toml. SETUP.md lists them. Model choices there are read once, on the first launch. After that, set them under Models.")
            }
        }
    }

    var statusDot: some View {
        let (text, color): (String, Color) = {
            switch state.status {
            case .connected: return ("Connected", P.landed)
            case .connecting: return ("Connecting", P.hold)
            case .unreachable: return ("Not reachable", P.cutaway)
            case .off: return ("Not connected", P.ink3)
            }
        }()
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(T.caption).foregroundStyle(P.ink2)
        }
    }

    // MARK: - Voice

    @ViewState var microphoneList: [AudioInputDevice] = []

    var voice: some View {
        SettingsPage("Voice") {
            Card("Microphone") {
                SettingRow("Microphone", note: "Open while you hold the talk keys, and while Live is on. If it is unplugged, the system default is used.") {
                    PillPicker("Microphone", selection: Binding(get: { state.companion.microphoneUID ?? "" },
                                                                set: { state.companion.microphoneUID = $0.isEmpty ? nil : $0 }),
                               options: microphoneOptions)
                }
                SwitchRow("Cancel echo", note: "Keeps the sound of videos out of what you say. While another app uses the microphone, such as a call, it pauses by itself so that app can hear you.",
                          isOn: Binding(get: { MicStreamer.echoCancellation }, set: { on in
                              MicStreamer.echoCancellation = on
                              state.objectWillChange.send()
                          }))
                MicrophoneReachRows(state: state,
                                    reach: Binding(get: { state.setup.reach }, set: { r in state.changeModels { $0.setup.reach = r } }),
                                    hearsHere: state.hearsHere)
                SettingRow("Turning speech into text", note: "Which model listens, and your language, are under Models > Listening.") {
                    Button("Open Models") { state.settingsPane = .models }.buttonStyle(SecondaryButton())
                }
            }
            SpeechCard(state: state)
        }
        .onAppear { microphoneList = state.microphones.inputDevices() }
        .onDisappear { state.stopMicCheck() }
    }

    var microphoneOptions: [(value: String, title: String)] {
        var out: [(value: String, title: String)] = [(value: "", title: "System default")]
        for m in microphoneList { out.append((value: m.uid, title: m.name)) }
        if let uid = state.companion.microphoneUID, MicrophoneChoice.resolve(uid: uid, in: microphoneList) == nil {
            out.append((value: uid, title: "Not connected (system default)"))
        }
        return out
    }

    // MARK: - Privacy

    var privacy: some View {
        SettingsPage("Privacy") {
            Card("What leaves your Mac") {
                SettingRow("Share") {
                    PillPicker("Share", selection: $state.captureMode,
                               options: [(value: CaptureMode.screen, title: "Whole screen"), (value: .app, title: "Private mode: chosen apps")])
                }
                if state.captureMode == .app {
                    SettingRow("Apps to share", note: "One or more. You can give instructions for each below.") {
                        AppsPicker("Apps to share: \(AppsPicker.title)", running: AppState.shareableApps(), picked: state.privateApps,
                                   toggle: state.toggleShared)
                    }
                }
                Note(state.sendingText + ".")
                if state.voiceOn, !state.speechService.isLocal { Note(state.speechService.disclosure) }
                Note(state.captureMode == .screen
                     ? "Every window on the display you are using streams to the model while Handsfree runs, plus your voice and the text of the app you are using."
                     : "Only the windows of the apps you ticked are sent; everything else is blacked out, and Handsfree reads and acts in those apps only.")
                if state.companion.memoryEnabled {
                    Note(state.shownRecipients.allSatisfy { $0 == state.voiceTo } ? Disclosure.memoryLocal : Disclosure.memorySent)
                }
                if appNotes.answer.enabled, !appNotes.answer.apps.isEmpty {
                    Note(Disclosure.appNotesLine(recipient: state.notesRecipient))
                }
            }
            Card("What the model sees") {
                SwitchRow("Let the model see Handsfree", note: "Off: the bar, the captions and this window are left out of the pictures it gets.",
                          isOn: $state.letModelSeeHandsfree)
                SwitchRow("Show Handsfree in screen recordings",
                          note: "Screen recordings and screen shares show Handsfree's captions. The model still does not see them.",
                          isOn: $state.showInRecordings)
            }
            memorySection
            appNotesSection
            PermissionsCard(state: state)
        }
    }

    var shortcuts: some View {
        SettingsPage("Shortcuts") {
            Card("Keys") {
                SettingRow("Push to talk (hold)") {
                    ShortcutRecorder(current: state.companion.talk, others: [state.companion.stop, state.companion.open, state.companion.live, state.companion.mute, state.companion.approve, state.companion.fresh, state.companion.part, state.companion.speak, state.companion.hush],
                                     clearable: false) { s in
                        if let s { state.companion.talk = s }
                    }
                }
                SettingRow("Open Handsfree") {
                    ShortcutRecorder(current: state.companion.open, others: [state.companion.talk, state.companion.stop, state.companion.live, state.companion.mute, state.companion.approve, state.companion.fresh, state.companion.part, state.companion.speak, state.companion.hush],
                                     clearable: true) { s in
                        state.companion.open = s
                    }
                }
                if let note = state.openShortcutNote { Note(note, color: P.cutaway) }
                SettingRow("Turn Live on or off") {
                    ShortcutRecorder(current: state.companion.live,
                                     others: [state.companion.talk, state.companion.stop, state.companion.open, state.companion.mute, state.companion.approve, state.companion.fresh, state.companion.part, state.companion.speak, state.companion.hush],
                                     clearable: true) { s in state.companion.live = s }
                }
                SettingRow("Mute or unmute Live") {
                    ShortcutRecorder(current: state.companion.mute,
                                     others: [state.companion.talk, state.companion.stop, state.companion.open, state.companion.live, state.companion.approve, state.companion.fresh, state.companion.part, state.companion.speak, state.companion.hush],
                                     clearable: true) { s in state.companion.mute = s }
                }
                SettingRow("Start a new topic in Live", note: "Live forgets the conversation so far. What was said stays in the log.") {
                    ShortcutRecorder(current: state.companion.fresh,
                                     others: [state.companion.talk, state.companion.stop, state.companion.open, state.companion.live, state.companion.mute, state.companion.approve, state.companion.part, state.companion.speak, state.companion.hush],
                                     clearable: true) { s in state.companion.fresh = s }
                }
                SettingRow("Ask about a part of the screen", note: "Drag over the part, then type or say your question. Esc cancels.") {
                    ShortcutRecorder(current: state.companion.part,
                                     others: [state.companion.talk, state.companion.stop, state.companion.open, state.companion.live, state.companion.mute, state.companion.approve, state.companion.fresh, state.companion.speak, state.companion.hush],
                                     clearable: true) { s in state.companion.part = s }
                }
                SettingRow("Speak replies or stop", note: "Turns spoken replies on or off, like Read aloud on Home.") {
                    ShortcutRecorder(current: state.companion.speak,
                                     others: [state.companion.talk, state.companion.stop, state.companion.open, state.companion.live, state.companion.mute, state.companion.approve, state.companion.fresh, state.companion.part, state.companion.hush],
                                     clearable: true) { s in state.companion.speak = s }
                }
                SettingRow("Stop the reply being read", note: "Only that one. The next reply is read out again.") {
                    ShortcutRecorder(current: state.companion.hush,
                                     others: [state.companion.talk, state.companion.stop, state.companion.open, state.companion.live, state.companion.mute, state.companion.approve, state.companion.fresh, state.companion.part, state.companion.speak],
                                     clearable: true) { s in state.companion.hush = s }
                }
                Note("By voice, in Live: \u{201C}new topic\u{201D}, \u{201C}Handsfree, mute\u{201D} or \u{201C}turn off live mode\u{201D}. To start Live by voice, hold the talk keys and say \u{201C}turn on live mode\u{201D}. While muted, only \u{201C}Handsfree, unmute\u{201D} is heard, and only when a speech model on this Mac does the listening.")
                SettingRow("Stop everything") { Keycap(text: "Esc Esc") }
                SettingRow("Also stop with") {
                    ShortcutRecorder(current: state.companion.stop, others: [state.companion.talk, state.companion.open, state.companion.live, state.companion.mute, state.companion.approve, state.companion.fresh, state.companion.part, state.companion.speak, state.companion.hush],
                                     clearable: true) { s in
                        state.companion.stop = s
                    }
                }
                SettingRow("Approve what it asks", note: "Works from any app while Handsfree is waiting for your OK. Return, Enter, Space or Tab can be used alone; other keys need ⌃, ⌥ or ⌘.") {
                    ShortcutRecorder(current: state.companion.approve,
                                     others: [state.companion.talk, state.companion.stop, state.companion.open, state.companion.live, state.companion.mute, state.companion.fresh, state.companion.part, state.companion.speak, state.companion.hush],
                                     clearable: true, whileAsking: true) { s in state.companion.approve = s }
                }
                SettingRow("Say no to what it asks") { Keycap(text: "Esc") }
                if let note = state.shortcutNote { Note(note, color: P.cutaway) }
                Note("Esc twice always stops everything and cannot be changed. Shortcuts macOS already uses (Spotlight, screenshots, app switching and others) are refused.")
                if state.companion.talk != .defaultTalk {
                    Button("Restore ⌃Space") { state.companion.talk = .defaultTalk }.buttonStyle(LinkButton())
                }
            }
        }
    }

    @ViewState var memoryContents = MemoryStore.Contents()

    var memorySection: some View {
        Card("Memory") {
            SwitchRow("Remember my recent tasks and preferences",
                      note: "Kept only on this Mac in ~/.handsfree-harness/memory.json (readable by you alone). A short summary goes to the model you picked with each request, so it plans with your context. Nothing else leaves the Mac.",
                      isOn: $state.companion.memoryEnabled)
            if memoryContents.isEmpty {
                Note("Nothing remembered yet.", color: P.ink3)
            } else {
                ForEach(memoryContents.preferences) { e in
                    SettingRow("Preference") { Text(e.text).font(T.callout).lineLimit(2).textSelection(.enabled) }
                }
                ForEach(memoryContents.tasks) { e in
                    SettingRow("Task") { Text(e.text).font(T.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                }
            }
            Button("Clear memory") {
                state.clearMemory()
                memoryContents = state.memory.load()
            }
            .buttonStyle(SecondaryButton())
            .disabled(memoryContents.isEmpty)
        }
        .onAppear { memoryContents = state.memory.load() }
    }

    /// Per-app notes (#143): the brain keeps them and sends an app's notes
    /// only while that app is the one Handsfree works in or the one in front.
    var appNotesSection: some View {
        Card("Instructions for each app") {
            Note("Tick one or more running apps, then say how Handsfree should work in each, such as how to sign emails in your mail app. An app's instructions are followed in that app only. They are sent while it is the one Handsfree works in, the one in front, or one you share in Private mode. They never turn confirmations off.")
            Note(Disclosure.appNotesLine(recipient: state.notesRecipient))
            if !appNotes.answer.enabled {
                Note("Notes are off in the engine's config (app_notes = false), so none are sent.", color: P.ink3)
            }
            ForEach(appNotes.answer.appNames, id: \.self) { app in
                SettingRow(app) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            // Keyed by position, never by the text: two equal notes
                            // would make SwiftUI log a fault that quotes them.
                            ForEach(Array((appNotes.answer.apps[app] ?? []).enumerated()), id: \.offset) { _, line in
                                Text(line).font(T.callout).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        Button("Remove") { removeNotesApp = app }
                            .disabled(appNotes.working)
                    }
                }
            }
            SettingRow("Apps") {
                AppsPicker("Apps to instruct: \(AppsPicker.title)", running: appNotes.choices, picked: noteApps) { app in
                    noteApps = SharedApps.toggle(app, in: noteApps)
                }
            }
            ForEach(noteApps, id: \.self) { app in noteField(app) }
            if let why = appNotes.error { Note(why, color: .red) }
        }
        .confirmationDialog(
            "Remove all instructions for \(removeNotesApp ?? "this app")?",
            isPresented: Binding(get: { removeNotesApp != nil }, set: { if !$0 { removeNotesApp = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove all instructions", role: .destructive) {
                if let app = removeNotesApp { appNotes.remove(app: app) }
                removeNotesApp = nil
            }
            Button("Cancel", role: .cancel) { removeNotesApp = nil }
        } message: {
            Text("Every instruction for this app is deleted. This cannot be undone.")
        }
        .onAppear {
            appNotes.refreshChoices()
            appNotes.refresh()
            if state.captureMode == .app { noteApps = SharedApps.clean(state.privateApps + noteApps) }
        }
        .onChange(of: state.privateApps) { old, new in
            // An app ticked for Private mode gets its line here; an unticked one loses it.
            let kept = noteApps.filter { !old.contains($0) || new.contains($0) }
            noteApps = SharedApps.clean(kept + new)
        }
    }

    /// One app's line to write an instruction in.
    private func noteField(_ app: String) -> some View {
        let text = Binding(get: { noteTexts[app] ?? "" }, set: { noteTexts[app] = $0 })
        return VStack(alignment: .leading, spacing: 4) {
            Text(app).font(T.callout.weight(.semibold)).foregroundStyle(P.ink)
            HStack(spacing: 8) {
                TextField("Instructions for \(app)", text: text, prompt: Text("One line, up to 200 characters"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Instructions for \(app)")
                Button("Add") {
                    appNotes.add(app: app, note: text.wrappedValue) { ok in if ok { noteTexts[app] = nil } }
                }
                .buttonStyle(SecondaryButton())
                .accessibilityLabel("Add the instruction for \(app)")
                .disabled(appNotes.working || text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    // MARK: - About

    /// When this copy was built, to tell it from the one before.
    static let built: String = {
        guard let u = Bundle.main.executableURL,
              let d = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return "" }
        return ", built \(d.formatted(date: .abbreviated, time: .shortened))"
    }()

    var about: some View {
        SettingsPage("About") {
            Card {
                HStack(spacing: 14) {
                    DropMark(size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Handsfree Harness").font(T.title).foregroundStyle(P.ink)
                        Note("Version \(Handsfree.version)\(Self.built). Built on the open-source Freefall (MIT).")
                    }
                }
                Note("To update, pull or change the source folder and run make app again.")
            }
            Card("Something not working?") {
                SettingRow("Report", note: DiagnosticReport.contents) {
                    HStack(spacing: 10) {
                        if let reportNote { Text(reportNote).font(T.caption).foregroundStyle(P.ink2) }
                        Button("Copy a report") { reportNote = state.pasteboard.write(state.diagnosticReport()) ? "Copied" : "Could not copy" }
                            .buttonStyle(SecondaryButton())
                    }
                }
            }
        }
    }
}
