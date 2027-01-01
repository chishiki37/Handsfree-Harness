import AppKit
import Carbon
import Combine
import HandsfreeClient
import HandsfreeCore
import SwiftUI

// Handsfree: menu-bar app. The Drop lives on screen; this shell is the quiet
// utility around it: one window (Home, History, Meetings, Settings) and setup.
//
//   Handsfree.app                      normal launch
//   HandsfreeApp --shot home|onboarding|settings|history [--theme light|dark] [--frame-file PATH]
//                                     render one window with sample data for screenshots
//                                     (no brain connection, no microphone, no prompts)
//   Handsfree --self-test DIR          onboarding to the Demo model and a dry run with the
//                                     app's own brain, settings isolated (see SelfTest.swift)
//   HandsfreeApp --render-onboarding DIR
//                                     every onboarding screen to PNG (ImageRenderer, light
//                                     and dark); needs no visible screen

final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState.shared
    var statusItem: NSStatusItem?
    var windows: [String: NSWindow] = [:]
    var hotkey: Hotkey?
    var stopHotkey: Hotkey?
    var openHotkey: Hotkey?
    var liveHotkey: Hotkey?
    var muteHotkey: Hotkey?
    var speakHotkey: Hotkey?
    var hushHotkey: Hotkey?
    var freshHotkey: Hotkey?
    var partHotkey: Hotkey?
    var approveHotkey: Hotkey?
    var approveWatch: AnyCancellable?
    private var boxObserver: AnyCancellable?
    private var meetingObserver: AnyCancellable?
    private var muteObserver: AnyCancellable?
    private var indicatorObserver: AnyCancellable?
    /// Built-in updates (design: src/handsfree/update.py): nothing is asked until the user clicks
    /// "Check for Updates…" or turns on the daily check.
    var updates: UpdateController?
    let updateItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")

    /// An accessory app shows no menu bar, but AppKit still finds the editing shortcuts
    /// (Cmd+V, Cmd+C, Cmd+A, Cmd+Z) through the main menu's key equivalents. Without one,
    /// nothing sends them to the focused field, so a key could not be pasted.
    func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        // No "Check for Updates": Handsfree is built from source, and the only
        // signed releases are Freefall's, which would replace it.
        appMenu.addItem(withTitle: "Quit Handsfree", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // Apps a crashed or killed run asked for their accessibility tree go back first.
        try? FileManager.default.createDirectory(at: UpdateController.profile, withIntermediateDirectories: true)
        SecureFieldMask.manualStateFile = UpdateController.profile.appendingPathComponent("manual-accessibility.json")
        SecureFieldMask.restoreAfterCrash()
        let u = UpdateController(state: state)
        u.changed = { [weak self] in self?.refreshUpdateItem() }
        state.openUpdate = { [weak u] in u?.menuAction() }
        updates = u
        installMenu()
        u.start()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = StatusIcon.image(running: false)
        item.button?.target = self
        item.button?.action = #selector(menuBarClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityLabel("Handsfree Harness")
        statusItem = item

        state.overlay.model.visible = state.showBuddy
        state.overlay.model.showsDrop = false
        state.overlay.model.followPointer = false
        state.overlay.savedBox = state.savedBox
        state.overlay.model.showsWords = state.showWords
        state.overlay.model.onShowsWords = { [weak self] on in self?.state.showWords = on }
        state.overlay.model.onBoxMoved = { [weak self] p in self?.state.savedBox = p }
        state.overlay.model.onMicrophone = { [weak self] in self?.state.microphoneButton() }
        state.overlay.model.onHome = { [weak self] in self?.open(.home) }
        state.takeNotes = { [weak self] room in
            if room { self?.askAboutRoom() } else { self?.openWizard() }
        }
        state.meeting.couldNotStart = { [weak self] why in self?.say("No notes are being taken", why) }
        meetingObserver = state.meeting.$phase.removeDuplicates().sink { [weak self] phase in
            DispatchQueue.main.async { self?.meetingMoved(to: phase) }
        }
        state.overlay.model.onType = { [weak self] text in self?.state.askFromBox(text) ?? false }
        state.overlay.model.onClose = { [weak self] in self?.state.closeBox() }
        state.uncover = { [weak self] p in self?.uncover(p) }
        boxObserver = state.$live.combineLatest(state.$muted, state.$listening, state.meeting.$phase).sink { [weak self] live, muted, talking, phase in
            self?.state.overlay.model.controls = BoxControls(live: live, muted: muted, talking: talking, observing: phase == .recording)
        }
        state.overlay.show()
        state.reopenBox()
        indicatorObserver = state.$status.combineLatest(state.$live, state.$captureMode, state.$privateApps)
            .combineLatest(state.$label, state.$listening)
            .sink { [weak self] _ in
                // Published emits before the properties are set.
                DispatchQueue.main.async { self?.refreshIndicator() }
            }
        muteObserver = state.$muted.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshIndicator() }
        }
        state.showDisclosure = { [weak self] in
            guard let self, self.windows["onboarding"]?.isVisible != true else { return }
            self.show("disclosure")
        }

        state.askAboutPart = { [weak self] in self?.open(.home) }
        state.runOnboarding = { [weak self] in self?.rerunOnboarding() }
        state.shortcutsChanged = { [weak self] in self?.registerShortcuts() }
        registerShortcuts()
        state.recordStatus()  // what `handsfree-client doctor` reports for this app, not for a terminal
        // Look for a signed-in Codex CLI up front, so a user on the Demo model
        // or without a key is offered the ChatGPT plan without opening Settings.
        // A provider the user never chose is the first model that works here
        // (ModelChoice.firstWorking); the slow checks finish before connecting.
        if !state.onboarded {
            state.pickFirstModel {}
            show("onboarding")
        } else {
            // Set up already, but not on this Mac or not for this copy: its
            // settings can come from another app or another computer, and
            // macOS's permissions never do.
            let now = PermissionsModel.current
            if !now.screenRecording || !now.accessibility {
                state.settingsPane = .harness
                open(.settings)
            }
            state.pickFirstModel { [weak self] in
                guard let self else { return }
                if self.state.modelOffer != nil, self.state.chatgptSignIn == .unchecked { self.state.checkChatGPTPlan() }
                self.state.connect()
            }
        }
    }

    /// Settings > General > Run onboarding again: a fresh flow from the welcome.
    /// The consent already given stays; the disclosure page asks again only for a new company.
    func rerunOnboarding() {
        windows["main"]?.close()
        windows["onboarding"]?.close()
        windows["onboarding"] = nil
        show("onboarding")
    }

    /// Opening Handsfree again (Dock, Finder, Spotlight) opens Home,
    /// so it is reachable even when the menu-bar icon hides behind the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !state.onboarded { show("onboarding") } else { open(.home) }
        return false
    }

    /// Handsfree's window on `page`, on the screen the pointer is on, and the bar with it.
    func open(_ page: MainPage) {
        state.page = page
        state.reopenBox()
        if windows["main"]?.isVisible != true { place(window("main")) }
        show("main")
    }

    /// In the middle of the visible part of that screen, and fully inside it.
    /// Where it was left when that is on this screen already.
    func place(_ w: NSWindow) {
        guard let v = CommandBox.visibleFrame(at: NSEvent.mouseLocation,
                                              screens: NSScreen.screens.map { ($0.frame, $0.visibleFrame) }) else { return }
        let centre = CGRect(x: (v.midX - w.frame.width / 2).rounded(), y: (v.midY - w.frame.height / 2).rounded(),
                            width: w.frame.width, height: w.frame.height)
        let left = v.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) && placed
        w.setFrame(CommandBox.clamped(left ? w.frame : centre, to: v), display: false)
        placed = true
    }
    private var placed = false

    // MARK: - Meeting notes

    /// In a room everyone is told by the user, so one question is enough.
    func askAboutRoom() {
        let meeting = state.meeting
        guard meeting.phase == .off, !meeting.starting else { return open(.meetings) }
        windows["wizard"]?.close()
        meeting.prepare(room: true)
        if let why = meeting.obstacle(state) { return say("No notes are being taken", why) }
        let ask = NSAlert()
        ask.messageText = "Take notes in this room?"
        ask.informativeText = "Tell everyone first. Handsfree writes down what the microphone hears and everything this Mac plays, "
            + "until you press Stop. It keeps text, never the sound." + (state.live ? "" : " This turns Live on.")
        ask.addButton(withTitle: "Everyone Knows, Start")
        ask.addButton(withTitle: "Cancel")
        present(ask) { [weak self] yes in
            if yes, let self { meeting.begin(self.state) }
        }
    }

    func say(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        present(a) { _ in }
    }

    /// On the window when it is there. `done(true)`: the first button.
    private func present(_ alert: NSAlert, done: @escaping (Bool) -> Void) {
        if let w = windows["main"], w.isVisible, w.attachedSheet == nil {
            alert.beginSheetModal(for: w) { done($0 == .alertFirstButtonReturn) }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            done(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    private var wizardWatch: NSObjectProtocol?
    /// The wizard went out of the way of a click (`uncover`) and is not done.
    private var wizardAside = false

    /// A new wizard each time, unless one is open or only out of the way.
    func openWizard() {
        if let w = windows["wizard"], !w.isVisible, !wizardAside { windows["wizard"] = nil }
        wizardAside = false
        if windows["wizard"] == nil {
            state.meeting.prepare(room: false)
            if let old = wizardWatch { NotificationCenter.default.removeObserver(old) }
            wizardWatch = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window("wizard"), queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.state.meeting.starting else { return }
                    self.state.meeting.cancel(self.state)
                }
            }
        }
        show("wizard")
    }

    /// Closed once it records, and back when it has something to say.
    func meetingMoved(to phase: MeetingModel.Phase) {
        switch phase {
        case .recording:
            wizardAside = false
            windows["wizard"]?.close()
        case .tell:
            openWizard()  // the notice could not be posted
        case .off:
            if wizardAside { openWizard() }
        case .notice, .writing:
            break
        }
    }

    /// Handsfree is about to click or point at `p` (Quartz, top-left origin).
    /// Its windows are not in the picture the model sees, so one that covers
    /// that place goes. The bar still shows what happens.
    func uncover(_ p: CGPoint) {
        guard !state.letModelSeeHandsfree, let top = NSScreen.screens.first?.frame.maxY else { return }
        for name in ["main", "wizard"] {
            guard let w = windows[name], w.isVisible, w.frame.contains(CGPoint(x: p.x, y: top - p.y)) else { continue }
            w.orderOut(nil)
            if name == "wizard" { wizardAside = true }
        }
    }

    /// macOS acts on this shortcut itself: an input-source shortcut
    /// (symbolic hotkeys 60 and 61) with more than one keyboard input source.
    func systemHolds(_ s: Shortcut) -> Bool {
        SystemShortcuts.holds(s, symbolicHotKeys: AppState.symbolicHotKeys, keyboardSources: AppState.keyboardSources)
    }

    /// Talk (hold), open Handsfree, and the optional extra stop
    /// shortcut, from Settings. Esc twice is separate (the input tap) and always on.
    func registerShortcuts() {
        hotkey = nil
        stopHotkey = nil
        openHotkey = nil
        liveHotkey = nil
        muteHotkey = nil
        speakHotkey = nil
        hushHotkey = nil
        freshHotkey = nil
        partHotkey = nil
        approveHotkey = nil
        approveWatch = nil
        var taken: [String] = []
        let talk = state.companion.talk
        refreshIndicator()  // the tooltip names the chosen talk shortcut
        state.overlay.model.keys = BoxKeys(talk: talk.display, mute: state.companion.mute?.display ?? "",
                                           open: state.companion.open?.display ?? "")
        let h = Hotkey(id: 1, keyCode: UInt32(talk.keyCode), modifiers: talk.carbonModifiers,
                       down: { [weak self] in self?.state.startListening() },
                       up: { [weak self] in self?.state.stopListening() })
        if h.registered { hotkey = h } else { taken.append(talk.display) }
        if let stop = state.companion.stop {
            let s = Hotkey(id: 2, keyCode: UInt32(stop.keyCode), modifiers: stop.carbonModifiers,
                           down: { [weak self] in self?.state.stop() }, up: {})
            if s.registered { stopHotkey = s } else { taken.append(stop.display) }
        }
        if let live = state.companion.live {
            let l = Hotkey(id: 4, keyCode: UInt32(live.keyCode), modifiers: live.carbonModifiers,
                           down: { [weak self] in self?.state.toggleLive() }, up: {})
            if l.registered { liveHotkey = l } else { taken.append(live.display) }
        }
        if let mute = state.companion.mute {
            let m = Hotkey(id: 5, keyCode: UInt32(mute.keyCode), modifiers: mute.carbonModifiers,
                           down: { [weak self] in self?.state.toggleMute() }, up: {})
            if m.registered { muteHotkey = m } else { taken.append(mute.display) }
        }
        if let fresh = state.companion.fresh {
            let f = Hotkey(id: 7, keyCode: UInt32(fresh.keyCode), modifiers: fresh.carbonModifiers,
                           down: { [weak self] in self?.state.freshTopic() }, up: {})
            if f.registered { freshHotkey = f } else { taken.append(fresh.display) }
        }
        if let part = state.companion.part {
            let p = Hotkey(id: 8, keyCode: UInt32(part.keyCode), modifiers: part.carbonModifiers,
                           down: { [weak self] in self?.state.selectPart() }, up: {})
            if p.registered { partHotkey = p } else { taken.append(part.display) }
        }
        if let speak = state.companion.speak {
            let k = Hotkey(id: 9, keyCode: UInt32(speak.keyCode), modifiers: speak.carbonModifiers,
                           down: { [weak self] in self?.state.toggleSpeech() }, up: {})
            if k.registered { speakHotkey = k } else { taken.append(speak.display) }
        }
        if let hush = state.companion.hush {
            let q = Hotkey(id: 10, keyCode: UInt32(hush.keyCode), modifiers: hush.carbonModifiers,
                           down: { [weak self] in self?.state.stopReadout() }, up: {})
            if q.registered { hushHotkey = q } else { taken.append(hush.display) }
        }
        let keys = state.companion
        let mine: [Shortcut?] = [keys.talk, keys.stop, keys.open, keys.live, keys.mute, keys.fresh, keys.part, keys.speak, keys.hush, keys.approve]
        // Without the bare ones: a Return is also the user's own.
        UserInputTap.ownShortcuts = Set(mine.compactMap { $0 }.filter { !$0.modifiers.isEmpty })
        UserInputTap.approveShortcut = nil
        if let approve = state.companion.approve, ShortcutRules.isBare(approve) {
            UserInputTap.approveShortcut = approve
            approveWatch = state.overlay.model.$confirm.map { $0?.id }.removeDuplicates().sink { [weak self] id in
                self?.holdApproveKey(approve, confirmation: id)
            }
        } else if let approve = state.companion.approve {
            let a = Hotkey(id: 6, keyCode: UInt32(approve.keyCode), modifiers: approve.carbonModifiers,
                           down: { [weak self] in self?.state.approvePending() }, up: {})
            if a.registered {
                approveHotkey = a
                UserInputTap.approveShortcut = approve  // shown on the pill, and not read as a takeover
            } else {
                taken.append(approve.display)
            }
        }
        // The open shortcut: refused when it is the talk or stop shortcut, or
        // one macOS holds itself; said so in Settings and onboarding.
        let c = state.companion
        var openProblem = CommandBox.openShortcutProblem(open: c.open, talk: c.talk, stop: c.stop,
                                                         systemHeld: c.open.map(systemHolds) ?? false)
        if let open = c.open, openProblem == nil {
            let o = Hotkey(id: 3, keyCode: UInt32(open.keyCode), modifiers: open.carbonModifiers,
                           down: { [weak self] in self?.open(.home) }, up: {})
            if o.registered {
                openHotkey = o
            } else {
                openProblem = CommandBox.openShortcutProblem(open: open, talk: c.talk, stop: c.stop,
                                                             systemHeld: false, registered: false)
            }
        }
        state.openShortcutNote = openProblem
        let held = systemHolds(talk)
        state.shortcutNote = !taken.isEmpty
            ? "\(taken.joined(separator: " and ")) is already used by another app. Pick another shortcut."
            : (held ? SystemShortcuts.note(talk) : nil)
    }

    /// A plain approve key (Return) belongs to the app in front, except while
    /// a confirmation shows. It is taken only once the pill has been up for
    /// its first moment, so a Return already on its way still goes to the app,
    /// and given back as soon as the pill is answered or times out.
    func holdApproveKey(_ key: Shortcut, confirmation id: String?) {
        let old = approveHotkey
        approveHotkey = nil
        // Not freed here: its own key press may be what answered the pill.
        DispatchQueue.main.async { withExtendedLifetime(old) {} }
        guard let id else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + BuddyModel.approveSettle + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.state.companion.approve == key, self.state.overlay.model.confirm?.id == id else { return }
                self.approveHotkey = Hotkey(id: 6, keyCode: UInt32(key.keyCode), modifiers: key.carbonModifiers,
                                            down: { [weak self] in self?.state.approvePending() }, up: {})
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        state.session?.close()
        state.cancelChatGPTSignIn?()  // a `codex login` still waiting stops with the app
        state.brain.stop()  // only stops a brain this app started
        SecureFieldMask.restoreManualAccessibility()  // Electron apps and browsers go back as they were
    }

    /// "Screen → OpenAI" next to the icon while frames stream, with the full
    /// sentence as tooltip and accessibility label; the bare icon otherwise.
    func refreshIndicator() {
        guard let item = statusItem, let b = item.button else { return }
        let activity = state.menuBarActivity
        b.image = StatusIcon.image(running: activity.isActive)
        let label = activity.displayLabel
        let word = label == .idle ? "" : ", \(label.word)"
        if state.status == .connected {
            item.length = NSStatusItem.variableLength
            b.imagePosition = .imageLeading
            b.title = " " + state.menuBarTitle
            b.toolTip = "\(state.sendingText). Hold \(state.companion.talk.display) to talk."
            b.setAccessibilityLabel("Handsfree\(word). \(state.sendingText)")
        } else {
            item.length = NSStatusItem.squareLength
            b.title = ""
            b.imagePosition = .imageOnly
            b.toolTip = "Handsfree: hold \(state.companion.talk.display) to talk. Not sending anything."
            b.setAccessibilityLabel("Handsfree\(word)")
        }
    }

    /// A click opens Home, and closes the window when it is in front.
    @objc func menuBarClicked() {
        guard let b = statusItem?.button else { return }
        if let e = NSApp.currentEvent, e.type == .rightMouseUp || e.modifierFlags.contains(.control) {
            statusMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
        } else if let w = windows["main"], w.isVisible, w.isKeyWindow {
            w.close()
        } else {
            open(.home)
        }
    }

    /// Right-click (or Control-click) on the menu-bar icon.
    func statusMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        let home = NSMenuItem(title: "Open Handsfree", action: #selector(openHome), keyEquivalent: "")
        home.target = self
        m.addItem(home)
        if !state.barShown {
            let bar = NSMenuItem(title: "Show the bar", action: #selector(showBar), keyEquivalent: "")
            bar.target = self
            m.addItem(bar)
        }
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settings.target = self
        m.addItem(settings)
        m.addItem(withTitle: "Quit Handsfree", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }

    @objc func openHome() { open(.home) }
    @objc func openSettingsWindow() { open(.settings) }
    @objc func showBar() { state.setBar(true) }

    /// The app menu's update item follows the update phase (title, progress, enabled).
    func refreshUpdateItem() {
        guard let u = updates else { return }
        updateItem.title = u.menuTitle
        updateItem.isEnabled = u.menuEnabled
    }

    func show(_ name: String) {
        window(name).makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The window of that name, made the first time.
    func window(_ name: String) -> NSWindow {
        if let w = windows[name] { return w }
        let w = AppWindows.make(name, state: state) { [weak self] in
            self?.windows[name]?.close()
            if name == "onboarding" { self?.state.connect() }  // accepting the disclosure connects by itself
        }
        w.isReleasedWhenClosed = false
        w.center()
        windows[name] = w
        return w
    }
}

enum AppWindows {
    static func make(_ name: String, state: AppState, onboardingDone: @escaping () -> Void = {}) -> NSWindow {
        let view: AnyView
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        var title = "Handsfree Harness"
        switch name {
        case "onboarding":
            // A first run picks up where it left off (a relaunch for Screen
            // Recording); Run onboarding again starts from the agent page.
            let flow = state.onboarded ? OnboardingFlow()
                : OnboardingFlow.resume(saved: state.onboardingResumeStep,
                                        .init(consentCovered: state.disclosureAccepted,
                                              permissionsGranted: PermissionsModel.allGranted))
            view = AnyView(OnboardingView(state: state, flow: flow, finish: onboardingDone))
            style.insert(.fullSizeContentView)
        case "main":
            view = AnyView(MainView(state: state))
            style.insert([.fullSizeContentView, .resizable])
        case "wizard":
            view = AnyView(MeetingWizard(state: state, close: onboardingDone))
            title = "Take meeting notes"
            style = [.titled, .closable, .fullSizeContentView]
        case "disclosure":
            view = AnyView(DisclosureView(state: state, done: onboardingDone))
            title = "What Handsfree sends"
        default:
            preconditionFailure("no window named \(name)")
        }
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.styleMask = style
        w.title = title
        if name == "onboarding" || name == "wizard" {
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
        }
        if name == "disclosure" { host.sizingOptions = [.minSize, .preferredContentSize] }  // grows with its text
        if name == "main" {
            // Quiet chrome: no visible title, content runs under the bar.
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            host.sizingOptions = [.minSize]  // the size is the user's, down to what the pages need
            w.setContentSize(MainView.size)
            w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        }
        return w
    }
}

/// Menu-bar icon: template outline, with a blue dot during tasks or microphone capture.
enum StatusIcon {
    static func image(running: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { _ in
            // The mark: a ring around three sound bars.
            let ring = NSBezierPath(ovalIn: NSRect(x: 1.7, y: 1.7, width: 14.6, height: 14.6))
            ring.lineWidth = 1.4
            NSColor.black.setStroke()
            ring.stroke()
            NSColor.black.setFill()
            for (x, h) in [(5.4, 4.0), (8.1, 7.6), (10.8, 5.2)] as [(CGFloat, CGFloat)] {
                NSBezierPath(roundedRect: NSRect(x: x, y: 9 - h / 2, width: 1.8, height: h), xRadius: 0.9, yRadius: 0.9).fill()
            }
            if running {
                NSColor(srgbRed: 0.231, green: 0.49, blue: 0.929, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: 13, y: 13, width: 4, height: 4)).fill()
            }
            return true
        }
        img.isTemplate = !running
        return img
    }
}

/// Global hotkey with press and release (push to talk), via Carbon.
final class Hotkey {
    var ref: EventHotKeyRef?
    var handler: EventHandlerRef?
    let id: UInt32
    let down: () -> Void
    let up: () -> Void
    /// False when another app already registered the same shortcut.
    private(set) var registered = false

    init(id: UInt32, keyCode: UInt32, modifiers: UInt32, down: @escaping () -> Void, up: @escaping () -> Void) {
        self.id = id
        self.down = down
        self.up = up
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let data, let event else { return OSStatus(eventNotHandledErr) }
            let hk = Unmanaged<Hotkey>.fromOpaque(data).takeUnretainedValue()
            var hid = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hid)
            // Each shortcut has its own handler: pass the others' events on.
            guard hid.id == hk.id else { return OSStatus(eventNotHandledErr) }
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { hk.down() } else { hk.up() }
            return noErr
        }, 2, &types, me, &handler)
        let status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x484E_4446), id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        registered = status == noErr
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - Entry

let argv = CommandLine.arguments
let app = NSApplication.shared
if let i = argv.firstIndex(of: "--render-onboarding"), i + 1 < argv.count {
    exit(MainActor.assumeIsolated { OnboardingRender.run(to: argv[i + 1]) } ? 0 : 1)
} else if let i = argv.firstIndex(of: "--shot"), i + 1 < argv.count {
    Shots.run(name: argv[i + 1], argv: argv)
} else if let i = argv.firstIndex(of: "--self-test"), i + 1 < argv.count {
    SelfTest.run(outDir: argv[i + 1])
} else {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
