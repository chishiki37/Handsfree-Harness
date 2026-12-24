import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// Settings: a quiet sidebar and one page of cards at a time.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", models = "Models", providers = "Providers", voice = "Voice", safety = "Safety", privacy = "Privacy"
        case shortcuts = "Shortcuts", advanced = "Advanced", about = "About"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .models: return "square.stack.3d.up"
            case .providers: return "building.2"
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
    @StateObject var mic = MicrophonePermission()
    @StateObject var appNotes = AppNotesModel()
    @ViewState var reportNote: String?
    @ViewState var noteApp = ""
    @ViewState var noteText = ""
    /// The app whose notes Remove is about to delete (asks first).
    @ViewState var removeNotesApp: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Pane.allCases) { p in sidebarRow(p) }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.top, 18)
            .frame(width: 200)
            Rectangle().fill(P.hairline).frame(width: 1)
            page.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .toggleStyle(CanopySwitch())
        .tint(P.canopy)
        .frame(width: 860, height: 620)
        .background(P.surfaceSunken.ignoresSafeArea())
    }

    func sidebarRow(_ p: Pane) -> some View {
        let on = state.settingsPane == p
        return Button { state.settingsPane = p } label: {
            HStack(spacing: 10) {
                Image(systemName: p.icon).font(.system(size: 14)).frame(width: 20)
                Text(p.rawValue).font(.system(size: 14))
                Spacer(minLength: 0)
            }
            .foregroundStyle(P.ink)
            .padding(.horizontal, 10).frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 9).fill(on ? P.selected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(p.rawValue)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder var page: some View {
        switch state.settingsPane {
        case .general: general
        case .models: ModelsPane(state: state)
        case .providers: ProvidersPane(state: state)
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
                SwitchRow("Show the buddy", isOn: $state.showBuddy)
                SwitchRow("Follow my cursor when idle", isOn: $state.followCursor)
                SettingRow("Pointer speed") {
                    PillPicker("Pointer speed", selection: $state.cursorSpeed,
                               options: [(value: .slow, title: "Slow"), (value: .normal, title: "Normal"), (value: .fast, title: "Fast")])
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
                Note("Names it should spell your way, a wake word and more are in ~/.config/handsfree/config.toml. MAC-LOCAL.md lists them. Model choices there are read once, on the first launch. After that, set them under Models.")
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
                SettingRow("Turning speech into text", note: "Which model listens, and your language, are under Models > Listening.") {
                    Button("Open Models") { state.settingsPane = .models }.buttonStyle(SecondaryButton())
                }
            }
            Card("Spoken replies") {
                SwitchRow("Speak replies", note: "Answers are always written on screen; this reads them out loud too.", isOn: $state.voiceOn)
                if state.voiceOn {
                    SettingRow("Spoken by") {
                        PillPicker("Replies are spoken by", selection: Binding(get: { state.voiceEngine }, set: { e in
                            state.voiceEngine = e
                            state.voiceName = ""
                        }), options: [(value: SpeechSettings.Engine.system, title: "This Mac"), (value: .openai, title: "OpenAI (cloud)")])
                    }
                    SettingRow("Voice") {
                        PillPicker("Voice", selection: $state.voiceName, options: voiceOptions)
                    }
                    SettingRow("Rate") {
                        HStack(spacing: 6) {
                            Text("Slow").font(T.caption).foregroundStyle(P.ink3)
                            Slider(value: $state.voiceRate, in: 0...1).frame(width: 120).accessibilityLabel("Speech rate")
                            Text("Fast").font(T.caption).foregroundStyle(P.ink3)
                        }
                    }
                    SettingRow("Test") {
                        Button("Play a test reply") { state.playTestReply() }.buttonStyle(SecondaryButton())
                            .accessibilityHint("Speaks one sample line in the chosen voice. No microphone needed.")
                    }
                    Note(state.voiceEngine == .system
                         ? "Spoken on this Mac: no key, nothing leaves your computer. The talk keys or Esc stop it at once."
                         : (state.keyIsSaved("OPENAI_API_KEY")
                            ? "Each reply's text goes to OpenAI and plays as it streams. The talk keys or Esc stop it at once."
                            : "Needs an OpenAI key (Settings > Models). Until then replies are spoken on this Mac."))
                }
            }
        }
        .onAppear { microphoneList = state.microphones.inputDevices() }
    }

    var voiceOptions: [(value: String, title: String)] {
        var out: [(value: String, title: String)] = [(value: "", title: "Default")]
        if state.voiceEngine == .system {
            for v in SystemSpeech.voices { out.append((value: v.id, title: v.name)) }
        } else {
            for v in SpeechSettings.cloudVoices { out.append((value: v, title: v.capitalized)) }
        }
        return out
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
                               options: [(value: CaptureMode.screen, title: "Whole screen"), (value: .app, title: "Private mode: one app")])
                }
                if state.captureMode == .app {
                    SettingRow("App to share") {
                        PillPicker("App to share", selection: $state.privateApp, options: Self.named("Pick an app", Self.appChoices(state.privateApp)))
                    }
                }
                Note(state.sendingText + ".")
                Note(state.captureMode == .screen
                     ? "Every window on the display you are using streams to the model while Handsfree runs, plus your voice and the text of the app you are using."
                     : "Only that app's windows are sent; everything else is blacked out, and Handsfree reads and acts in that app only.")
                if state.companion.memoryEnabled {
                    Note(state.shownRecipients.isEmpty ? Disclosure.memoryLocal : Disclosure.memorySent)
                }
                if appNotes.answer.enabled, !appNotes.answer.apps.isEmpty {
                    Note(Disclosure.appNotesLine(recipient: state.notesRecipient))
                }
            }
            Card("What the model sees") {
                SwitchRow("Let the model see Handsfree", note: "Off: the buddy, pills and panel are hidden from screen capture.",
                          isOn: $state.letModelSeeHandsfree)
                SwitchRow("Show Handsfree in screen recordings",
                          note: "Screen recordings and screen shares show Handsfree's captions. The model still does not see them.",
                          isOn: $state.showInRecordings)
            }
            memorySection
            appNotesSection
            Card("Permissions") {
                let granted = state.currentPermissions()
                permissionRow("Screen Recording", granted.screenRecordingWorks) {
                    PermissionsModel.open("Privacy_ScreenCapture")
                }
                permissionRow(ControlPermission.name(), granted.accessibility) {
                    PermissionsModel.open("Privacy_Accessibility")
                }
                if let note = ControlPermission.note() {
                    Note(note)
                }
                if let stale = InputReadiness.staleGrantNote(granted) {
                    Note(stale)
                }
                permissionRow("Microphone", mic.status == .authorized,
                              button: mic.status == .notDetermined ? "Allow" : "Open") {
                    Task { await mic.resolve { PermissionsModel.open("Privacy_Microphone") } }
                }
                .disabled(mic.requesting)
                .onAppear { mic.refresh() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    mic.refresh()
                }
            }
        }
    }

    /// Menu entries for app names, with `first` for "none picked".
    static func named(_ first: String, _ apps: [String]) -> [(value: String, title: String)] {
        [(value: "", title: first)] + apps.map { (value: $0, title: $0) }
    }

    /// Running apps for the Private mode picker, keeping the saved one listed.
    static func appChoices(_ saved: String) -> [String] {
        var apps = AppState.shareableApps()
        if !saved.isEmpty, !apps.contains(saved) { apps.insert(saved, at: 0) }
        return apps
    }

    func permissionRow(_ name: String, _ ok: Bool, button: String = "Open", action: @escaping () -> Void) -> some View {
        SettingRow(name) {
            HStack {
                Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? P.landed : P.ink3)
                Button(button, action: action).buttonStyle(SecondaryButton())
            }
        }
    }

    var shortcuts: some View {
        SettingsPage("Shortcuts") {
            Card("Keys") {
                SettingRow("Push to talk (hold)") {
                    ShortcutRecorder(current: state.companion.talk, others: [state.companion.stop, state.companion.open],
                                     clearable: false) { s in
                        if let s { state.companion.talk = s }
                    }
                }
                SettingRow("Open the command box") {
                    ShortcutRecorder(current: state.companion.open, others: [state.companion.talk, state.companion.stop],
                                     clearable: true) { s in
                        state.companion.open = s
                    }
                }
                if let note = state.openShortcutNote { Note(note, color: P.cutaway) }
                SettingRow("Stop everything") { Keycap(text: "Esc Esc") }
                SettingRow("Also stop with") {
                    ShortcutRecorder(current: state.companion.stop, others: [state.companion.talk, state.companion.open],
                                     clearable: true) { s in
                        state.companion.stop = s
                    }
                }
                SettingRow("Confirm / cancel") { HStack { Keycap(text: "Return"); Keycap(text: "Esc") } }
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
                      note: "Kept only on this Mac in ~/.handsfree/memory.json (readable by you alone). A short summary goes to the model you picked with each request, so it plans with your context. Nothing else leaves the Mac.",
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
        Card("Notes for one app") {
            Note("Instructions the model follows in one app only, such as how to sign emails in your mail app. An app's notes are sent only with requests while that app is the one Handsfree works in or the one in front, never for other apps. They never turn confirmations off.")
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
            SettingRow("App") {
                PillPicker("App", selection: $noteApp, options: Self.named("Choose a running app", appNotes.choices))
            }
            TextField("Note", text: $noteText, prompt: Text("One line, up to 200 characters")).textFieldStyle(.roundedBorder)
            Button("Add note") {
                appNotes.add(app: noteApp, note: noteText) { ok in if ok { noteText = "" } }
            }
            .buttonStyle(SecondaryButton())
            .disabled(appNotes.working || noteApp.isEmpty || noteText.trimmingCharacters(in: .whitespaces).isEmpty)
            if let why = appNotes.error { Note(why, color: .red) }
        }
        .confirmationDialog(
            "Remove all notes for \(removeNotesApp ?? "this app")?",
            isPresented: Binding(get: { removeNotesApp != nil }, set: { if !$0 { removeNotesApp = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove all notes", role: .destructive) {
                if let app = removeNotesApp { appNotes.remove(app: app) }
                removeNotesApp = nil
            }
            Button("Cancel", role: .cancel) { removeNotesApp = nil }
        } message: {
            Text("Every note for this app is deleted. This cannot be undone.")
        }
        .onAppear {
            appNotes.refreshChoices()
            appNotes.refresh()
        }
    }

    // MARK: - About

    var about: some View {
        SettingsPage("About") {
            Card {
                HStack(spacing: 14) {
                    DropMark(size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Handsfree").font(T.title).foregroundStyle(P.ink)
                        Note("Version \(Handsfree.version). Built on the open-source Freefall (MIT).")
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
