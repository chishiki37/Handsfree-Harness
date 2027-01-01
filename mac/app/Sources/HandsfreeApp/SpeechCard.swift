import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// Settings > Voice: replies on the screen, out loud, or both, and who speaks.
struct SpeechCard: View {
    @ObservedObject var state: AppState
    @StateObject private var lists = SpeechLists()
    @StateObject private var checks = ModelChecks()
    @ViewState private var adding = false
    /// Menu value of "add one".
    private static let add = "+"

    var service: SpeechService { state.speechService }

    var body: some View {
        Card("Replies") {
            SwitchRow("Show captions", note: "What it hears and says, under the bar.",
                      isOn: Binding(get: { state.showWords }, set: { state.setCaptions($0) }))
            SwitchRow("Speak replies", note: "Reads them out loud, with captions on or off, in Live too."
                        + (state.companion.speak.map { " From any app: \($0.display), or Read aloud on Home." } ?? " Also Read aloud on Home."),
                      isOn: $state.voiceOn)
        }
        Card("Voice") {
            SettingRow("Spoken by", note: service.disclosure) {
                PillPicker("Replies are spoken by", selection: Binding(get: { service.id }, set: { id in
                    if id == Self.add { adding = true } else {
                        adding = false
                        pick(id)
                    }
                }), options: state.speechServices.map { (value: $0.id, title: $0.name) } + [(value: Self.add, title: "Add a speech provider\u{2026}")])
            }
            if adding {
                AddProviderForm(state: state, checks: checks, forLive: false, forSpeech: true) { p in
                    adding = false
                    if let p { pick(p.id) }
                }
            }
            if let account = service.keyAccount, service.needsKey || !service.isLocal {
                KeyField(state: state, account: account, title: "\(service.name) key", note: keyNote) { list(again: true) }
            }
            if service.kind != .mac {
                SettingRow("Model") {
                    VoiceMenu(label: "Speech model", current: state.voiceModel, choices: models.map { SpeechService.Voice($0) },
                              none: "Pick a model", loading: loading, typed: "type a model name") { state.voiceModel = $0 }
                }
                if let end = SpeechService.ending(state.voiceModel) { Note(end, color: P.holdText) }
            }
            SettingRow("Voice", note: service.kind == .mac ? "macOS has better voices to download: System Settings > Accessibility > Read & Speak > System voice > Manage Voices."
                        : "Picking one plays a sample.") {
                VoiceMenu(label: "Voice", current: state.voiceName, choices: voices,
                          none: service.kind == .mac ? "Default" : starting,
                          loading: loading, typed: service.kind == .mac ? nil : "type a voice name") {
                    state.voiceName = $0
                    state.playTestReply()
                }
            }
            SettingRow("Speed") {
                HStack(spacing: 6) {
                    Text("Slow").font(T.caption).foregroundStyle(P.ink3)
                    Slider(value: $state.voiceRate, in: 0...1).frame(width: 120).accessibilityLabel("Speech speed")
                    Text("Fast").font(T.caption).foregroundStyle(P.ink3)
                }
            }
            SettingRow("Try it", note: "One line in this voice, also while replies are silent.") {
                Button("Play a test reply") { state.playTestReply() }.buttonStyle(SecondaryButton())
                    .accessibilityHint("Speaks one sample line in the chosen voice. No microphone needed.")
            }
            if let why = state.speechTrouble { Note(why, color: P.cutaway) }
            if let why = lists.trouble[service.id], state.speechTrouble == nil { Note(why, color: P.holdText) }
            Note((state.companion.hush.map { "Press \($0.display), hold" } ?? "Hold") + " the talk keys or press Esc to stop a reply. A realtime Live model (Google, OpenAI) speaks with its own voice. It is silent while a meeting is written down.")
        }
        .onAppear { list() }
        .onChange(of: lists.voices[service.id]) { settle() }
        .onChange(of: lists.models[service.id]) { settle() }
    }

    /// The voice it speaks in until one is picked.
    private var starting: String {
        guard let first = service.voices.first else { return "Pick a voice" }
        return voices.first { $0.id == first.id }?.name ?? first.name
    }

    private func pick(_ id: String) {
        state.pickSpeech(id)
        list()
        settle()
    }

    private var loading: Bool { lists.busy.contains(service.id) }

    private var keyNote: String {
        switch service.id {
        case "elevenlabs": return "Get one: elevenlabs.io/app/settings/api-keys. It is used only to speak."
        case "gemini", "openai": return "Get one: \(BrainLaunch.providers.first { $0.vendor == service.id }?.keyHint ?? ""). One key is shared by every job."
        default: return "Leave it empty if it needs none."
        }
    }

    private var models: [String] {
        let more = lists.models[service.id] ?? []
        return service.models + more.filter { !service.models.contains($0) }
    }

    private var voices: [SpeechService.Voice] {
        if service.kind == .mac { return SystemSpeech.voices }
        if let own = lists.voices[service.id], !own.isEmpty { return own }
        return service.voices
    }

    /// Asks the service what it has, once.
    private func list(again: Bool = false) {
        lists.load(service, saved: state.keyIsSaved, again: again)
    }

    /// Something is always picked: a server added by the user, or an account's
    /// own voices, are only known once it has answered.
    private func settle() {
        guard service.kind != .mac else { return }
        if state.voiceModel.isEmpty, let first = models.first { state.voiceModel = first }
        if let own = lists.voices[service.id], let first = own.first {
            let now = state.voiceName.isEmpty ? service.voices.first?.id ?? "" : state.voiceName
            if !own.contains(where: { $0.id == now }), state.voiceName.isEmpty { state.voiceName = first.id }
        }
    }
}

/// A pill that opens a list you can search. `typed`: a name that is not in the
/// list can be used too.
struct VoiceMenu: View {
    let label: String
    let current: String
    let choices: [SpeechService.Voice]
    /// Shown while nothing is picked; for this Mac's voices, a row of its own.
    let none: String
    let loading: Bool
    let typed: String?
    let commit: (String) -> Void
    @ViewState private var shown = false
    @ViewState private var text = ""
    @FocusState private var searching: Bool

    init(label: String, current: String, choices: [SpeechService.Voice], none: String, loading: Bool, typed: String?,
         commit: @escaping (String) -> Void) {
        self.label = label
        self.current = current
        self.choices = choices
        self.none = none
        self.loading = loading
        self.typed = typed
        self.commit = commit
    }

    private var title: String { current.isEmpty ? none : choices.first { $0.id == current }?.name ?? current }
    private var search: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var found: [SpeechService.Voice] {
        let words = search.lowercased().split(separator: " ")
        return choices.filter { c in words.allSatisfy { c.name.lowercased().contains($0) || c.id.lowercased() == $0 } }
    }

    var body: some View {
        Button {
            text = ""
            shown = true
        } label: {
            HStack(spacing: 6) {
                Text(title).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10).frame(height: 28).frame(maxWidth: 290)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(PillOutline(lit: shown))
        .accessibilityLabel(label)
        .accessibilityValue(title)
        .popover(isPresented: $shown, arrowEdge: .bottom) { list }
    }

    private func pick(_ id: String) {
        shown = false
        commit(id)
    }

    private func row(_ title: String, picked: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(P.canopy).opacity(picked ? 1 : 0)
                Text(title).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(typed.map { "Search, or \($0)" } ?? "Search", text: $text)
                .textFieldStyle(.plain).font(T.body).foregroundStyle(P.ink)
                .focused($searching)
                .padding(.horizontal, 10).frame(height: 28)
                .modifier(PillOutline(lit: searching))
                .onSubmit { submit() }
                .accessibilityLabel("\(label): search")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if typed == nil, search.isEmpty { row(none, picked: current.isEmpty) { pick("") } }
                    ForEach(found) { c in row(c.name, picked: c.id == current) { pick(c.id) } }
                    if typed != nil, !search.isEmpty, !choices.contains(where: { $0.id == search }) {
                        row("Use \u{201C}\(search)\u{201D}", picked: false) { pick(search) }
                    }
                }
            }
            .frame(height: 260)
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Note("Asking what it has")
                }
            } else if choices.isEmpty, let typed {
                Note("Nothing is listed yet. You can \(typed).")
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(P.surface)
        .onAppear { searching = true }
    }

    private func submit() {
        guard !search.isEmpty else { return }
        if let first = found.first { pick(first.id) } else if typed != nil { pick(search) }
    }
}

/// The models and voices each speech service said it has, while the page is open.
final class SpeechLists: ObservableObject {
    @Published private(set) var models: [String: [String]] = [:]
    @Published private(set) var voices: [String: [SpeechService.Voice]] = [:]
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var trouble: [String: String] = [:]

    /// Two small GETs at most; no text of the user's.
    func load(_ service: SpeechService, saved: (String) -> Bool, again: Bool) {
        let id = service.id
        guard service.kind != .mac, !busy.contains(id), again || models[id] == nil else { return }
        let hasKey = service.keyAccount.map(saved) ?? false
        guard hasKey || !service.needsKey else { return }
        let key = hasKey ? service.keyAccount.flatMap { KeychainStore.read(account: $0) } : nil
        busy.insert(id)
        trouble[id] = nil
        Task { @MainActor [weak self] in
            let m = await Self.ask(service.modelsRequest(key: key), local: service.isLocal)
            let v = await Self.ask(service.voicesRequest(key: key), local: service.isLocal)
            guard let self else { return }
            self.busy.remove(id)
            if let list = SpeechService.models(in: m.body) { self.models[id] = list }
            if let list = SpeechService.voices(in: v.body) { self.voices[id] = list }
            if m.status == nil {
                self.trouble[id] = "Could not reach \(service.name)."
            } else if let s = m.status, s == 401 || s == 403 {
                self.trouble[id] = service.trouble(status: s) + "."
            }
        }
    }

    private static func ask(_ request: URLRequest?, local: Bool) async -> (status: Int?, body: Data?) {
        guard let request else { return (nil, nil) }
        let config = URLSessionConfiguration.ephemeral
        if local { config.connectionProxyDictionary = [:] }  // never through a proxy
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return (nil, nil) }
        return (http.statusCode, (200..<300).contains(http.statusCode) ? data : nil)
    }
}
