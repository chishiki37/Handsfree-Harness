import Foundation
import HandsfreeClient
import HandsfreeCore
import SwiftUI

extension ModelJob {
    var symbol: String {
        switch self {
        case .listening: return "waveform"
        case .live: return "bolt.fill"
        case .longJobs: return "list.bullet"
        case .planner: return "map.fill"
        case .clickFinder: return "scope"
        case .meetings: return "person.2.wave.2.fill"
        case .safety: return "checkmark.shield.fill"
        case .speaking: return "speaker.wave.2.fill"
        }
    }
    var badge: Int { ModelJob.allCases.firstIndex(of: self) ?? 0 }
}

/// Asks servers which models they serve, and companies whether a key works.
/// One small GET each; never a screenshot, a prompt or audio.
final class ModelChecks: ObservableObject {
    @Published private(set) var servers: [String: ServerCheck.Result] = [:]
    @Published private(set) var keys: [String: String] = [:]
    @Published private(set) var busy: Set<String> = []
    /// The models each provider listed, by provider id.
    @Published private(set) var lists: [String: [ModelCatalog.Model]] = [:]

    func forget(_ id: String) {
        servers[id] = nil
        lists[id] = nil
    }

    /// Asks a provider for its models. `key`: one not saved yet (the add form).
    func check(_ p: CustomProvider, key: String? = nil, then done: ((ServerCheck.Result) -> Void)? = nil) {
        let saved = key ?? KeychainStore.read(account: p.keyAccount)
        ask(p.id, ModelCatalog.request(p, key: saved), then: done)
    }

    /// `id`: a server slot; `account`: where its key is saved.
    func check(_ id: String, url: String, account: String?) {
        ask(id, ServerCheck.request(url: url, key: account.flatMap { KeychainStore.read(account: $0) }))
    }

    private func ask(_ id: String, _ request: URLRequest?, then done: ((ServerCheck.Result) -> Void)? = nil) {
        guard !busy.contains(id) else { return }
        guard let request else {
            servers[id] = .unreachable
            done?(.unreachable)
            return
        }
        busy.insert(id)
        let config = URLSessionConfiguration.ephemeral
        // A server on this Mac is never reached through a proxy.
        if let host = request.url?.host, Disclosure.isLoopback(host: host) { config.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: config)
        session.dataTask(with: request) { data, response, _ in
            let result = ServerCheck.result(status: (response as? HTTPURLResponse)?.statusCode, body: data)
            let models = result.ok ? ModelCatalog.parse(data) : nil
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async { [weak self] in
                self?.servers[id] = result
                if let models { self?.lists[id] = models }
                self?.busy.remove(id)
                done?(result)
            }
        }.resume()
    }

    /// `baseURL`: the address the engine sends this key to, nil for the company's own.
    func checkKey(_ provider: BrainLaunch.Provider, baseURL: String?) {
        guard let account = provider.keyAccount, !busy.contains(account),
              let key = KeychainStore.read(account: account) else { return }
        busy.insert(account)
        Task { [weak self] in
            let verdict = await KeyCheck.check(provider: provider.name, key: key, baseURL: baseURL) { request in
                (try? await URLSession.shared.data(for: request)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
            }
            let said: String
            switch verdict {
            case .valid: said = "Working."
            case .limited: said = "The key works, but is over its limit or out of credit."
            case .refused: said = "\(provider.name) refused this key."
            case .unreachable, .notVerified: said = "Could not reach \(provider.name) to check."
            }
            DispatchQueue.main.async { [weak self] in
                self?.keys[account] = said
                self?.busy.remove(account)
            }
        }
    }
}

/// Settings > Models: one row per job. Open a row to choose what does it.
struct ModelsPane: View {
    @ObservedObject var state: AppState
    @StateObject private var checks = ModelChecks()
    @StateObject private var speech = SpeechModels()
    @ViewState private var open: ModelJob?
    @ViewState private var preset: ModelPreset?
    /// The job whose menu asked for a new provider.
    @ViewState private var adding: ModelJob?

    var choices: ModelChoices { state.modelChoices }

    var body: some View {
        SettingsPage("Models") {
            Note("Each job can use a different model. Open one, pick a provider, then one of its models.")
            if state.importedConfig {
                Card { Note("Handsfree started with your Freefall settings and config file. From now on, what you set here is what runs.") }
            }
            presets
            Card("Jobs") {
                ForEach(ModelJob.allCases) { job in jobRow(job) }
            }
            HStack(spacing: 10) {
                Button("Check everything") { checkAll() }.buttonStyle(SecondaryButton())
                Note("Asks each server and company you use if it is there. Sends no screen, voice or text.")
            }
            SettingRow("Keys, addresses and more providers", note: "Add a provider once and use it for any job.") {
                Button("Open Providers") { state.settingsPane = .providers }.buttonStyle(SecondaryButton())
            }
        }
        .onAppear {
            speech.refresh()
            // List the models of the providers in use, so the menus are filled.
            for p in providersInUse { list(p) }
            if choices.whisperServer { check(.whisper) }
        }
        .confirmationDialog("Use \(preset?.title ?? "") for every job?",
                            isPresented: Binding(get: { preset != nil }, set: { if !$0 { preset = nil } }), titleVisibility: .visible) {
            Button("Use \(preset?.title ?? "")") {
                if let p = preset { state.apply(p) }
                preset = nil
            }
            Button("Cancel", role: .cancel) { preset = nil }
        } message: {
            Text("This replaces the choices below. Your keys and server addresses stay.")
        }
    }

    // MARK: - Quick setup

    var presets: some View {
        VStack(alignment: .leading, spacing: 8) {
            FormHeader("Quick setup").padding(.leading, 14)
            HStack(spacing: 10) {
                ForEach(ModelPreset.allCases) { p in
                    Button { preset = p } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(p.title).font(T.headline).foregroundStyle(P.ink)
                            Text(p.note).font(T.callout).foregroundStyle(P.ink2).multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surface))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairline, lineWidth: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - A job

    func jobRow(_ job: ModelJob) -> some View {
        let s = choices.status(job, keySaved: state.keyIsSaved)
        return VStack(alignment: .leading, spacing: 12) {
            Button { open = open == job ? nil : job } label: {
                HStack(spacing: 12) {
                    Badge(symbol: job.symbol, index: job.badge)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.title).font(T.headline).foregroundStyle(P.ink)
                        Note(s.problem ?? job.summary, color: s.problem == nil ? P.ink2 : P.holdText)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(s.choice).font(T.body).foregroundStyle(s.level == .off ? P.ink3 : P.ink).lineLimit(1).truncationMode(.middle)
                        if !s.place.isEmpty { Text(s.place).font(T.caption).foregroundStyle(P.ink3).lineLimit(1) }
                    }
                    .frame(maxWidth: 190, alignment: .trailing)
                    Circle().fill(color(job, s)).frame(width: 7, height: 7)
                    Image(systemName: open == job ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(P.ink3)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(job.title): \(s.choice). \(s.problem ?? job.summary)")
            .accessibilityHint(open == job ? "Closes its settings" : "Opens its settings")
            if open == job {
                VStack(alignment: .leading, spacing: 12) { detail(job) }
                    .padding(.leading, 46)
                    .padding(.bottom, 4)
            }
        }
    }

    /// Green once checked and answering, amber when something is missing.
    func color(_ job: ModelJob, _ s: ModelJobStatus) -> Color {
        switch s.level {
        case .off: return P.ink3.opacity(0.4)
        case .needs: return P.hold
        case .ready:
            if let id = checkID(job), let r = checks.servers[id] { return r.ok ? P.landed : P.cutaway }
            return P.landed
        }
    }

    /// Where a job's last check is kept; nil for a job with nothing to ask.
    func checkID(_ job: ModelJob) -> String? {
        if job == .listening { return choices.whisperServer ? ModelServer.whisper.rawValue : nil }
        if choices.providerID(job) == ModelChoices.samePlanner { return choices.entry(.planner)?.id }
        return choices.entry(job)?.id
    }

    /// Each provider the four provider jobs use, once.
    var providersInUse: [CustomProvider] {
        var out: [CustomProvider] = []
        for job in ModelJob.allCases where job.picksProvider {
            if let p = choices.entry(job), !out.contains(where: { $0.id == p.id }) { out.append(p) }
        }
        return out
    }

    /// Fetches a provider's models unless they are here. A company with no key is not asked.
    func list(_ p: CustomProvider, again: Bool = false) {
        guard !p.url.isEmpty, ModelServer.own.problem(with: p.url) == nil, again || checks.lists[p.id] == nil,
              !choices.lacksKey(p, keySaved: state.keyIsSaved) else { return }
        checks.check(p)
    }

    func check(_ server: ModelServer) {
        let url = state.brainBaseURL(vendor: server.rawValue) ?? server.defaultURL
        guard Self.mayCheck(server, url) else { return }
        checks.check(server.rawValue, url: url, account: state.setup.keyAccount(for: server))
    }

    /// A check sends no voice, so a server may be checked before it is allowed to get it.
    static func mayCheck(_ server: ModelServer, _ url: String) -> Bool {
        server.problem(with: url, allowed: ModelServer.elsewhere(url) ?? "") == nil
    }

    @ViewBuilder func detail(_ job: ModelJob) -> some View {
        switch job {
        case .listening: listening
        case .live: live
        case .longJobs: longJobs
        case .planner: planner
        case .clickFinder: clickFinder
        case .meetings: meetings
        case .safety: safety
        case .speaking: speaking
        }
    }

    // MARK: Listening

    @ViewBuilder var listening: some View {
        if !speech.available || speech.needsRuntime {
            Note("Speech models on this Mac need Python 3.12 or 3.13. Install Python 3.13, delete the .venv folder in the Handsfree folder, then run: make app")
        }
        ForEach(LocalSpeechModel.all) { m in speechRow(m) }
        optionRow("Whisper server", note: "Your own Whisper, on this Mac or on a server you allow, or one of your providers. Your voice goes nowhere else.", on: choices.whisperServer) {
            state.changeModels { $0.speechModel = ""; $0.voiceLocal = true }
        }
        if choices.whisperServer {
            whisperServer
        }
        cloudListening("OpenAI", ModelSetup.openAIListening)
        cloudListening("Gemini", ModelSetup.googleListening)
        SettingRow("Language you speak") {
            PillPicker("Language you speak", selection: Binding(get: { state.voiceLanguage }, set: { code in
                state.changeModels { $0.voiceLanguage = code }
            }), options: BrainLaunch.Voice.languages.map { (value: $0.code, title: $0.name) })
        }
    }

    func cloudListening(_ provider: String, _ spec: String) -> some View {
        let picked = state.setup.cloudListening.isEmpty ? ModelSetup.openAIListening : state.setup.cloudListening
        let vendor = ModelSetup.split(spec).vendor
        let on = !choices.listensHere && ModelSetup.split(picked).vendor == vendor
        return VStack(alignment: .leading, spacing: 10) {
            optionRow("\(provider) (cloud)", note: "Your voice goes to \(Disclosure.recipient(spec: spec) ?? provider).", on: on) {
                state.changeModels { s in
                    s.speechModel = ""
                    s.voiceLocal = false
                    s.setup.cloudListening = spec
                }
            }
            if on {
                SettingRow("Model") {
                    CommitField("Speech model", prompt: "Model name", value: ModelSetup.split(picked).model,
                                suggestions: [ModelSetup.split(spec).model]) { m in
                        state.changeModels { $0.setup.cloudListening = m.isEmpty ? spec : "\(vendor):\(m)" }
                    }
                }
                keyRow(provider)
            }
        }
    }

    func optionRow(_ title: String, note: String, on: Bool, use: @escaping () -> Void) -> some View {
        SettingRow(title, note: note) {
            if on { inUse } else { Button("Use", action: use).buttonStyle(SecondaryButton()) }
        }
    }

    var inUse: some View { Text("In use").font(T.label).foregroundStyle(P.landed) }

    func speechRow(_ m: LocalSpeechModel) -> some View {
        let s = speech.state(m.id)
        return VStack(alignment: .leading, spacing: 4) {
            SettingRow("\(m.name) · \(m.size)", note: m.note) {
                switch s {
                case .checking, .unavailable:
                    if speech.available && !speech.needsRuntime { ProgressView().controlSize(.small) }
                case .missing, .failed:
                    Button("Download") { speech.install(m.id) { state.changeModels { $0.speechModel = m.id } } }
                        .buttonStyle(SecondaryButton())
                        .disabled(speech.working != nil || speech.needsRuntime || !speech.available)
                case .downloading(let p):
                    HStack(spacing: 8) {
                        ProgressView(value: p).frame(width: 90)
                        Text("\(Int(p * 100))%").font(T.mono.monospacedDigit()).foregroundStyle(P.ink2)
                        Button("Cancel") { speech.cancel() }.buttonStyle(LinkButton())
                    }
                case .ready:
                    HStack(spacing: 10) {
                        if state.speechModel == m.id {
                            inUse
                        } else {
                            Button("Remove") { speech.remove(m.id) }.buttonStyle(LinkButton()).disabled(speech.working != nil)
                            Button("Use") { state.changeModels { $0.speechModel = m.id } }.buttonStyle(SecondaryButton())
                        }
                    }
                }
            }
            if case .failed(let why) = s { Note(why, color: P.cutaway) }
            if let why = speech.removalErrors[m.id] { Note(why, color: P.cutaway) }
        }
    }

    // MARK: Live

    @ViewBuilder var live: some View {
        providerAndModel(.live)
        if choices.liveIsChat {
            SettingRow("What it gets when you speak",
                       note: "Text works with any model and allows instant commands. Your voice needs a model that takes audio.") {
                PillPicker("What it gets when you speak", selection: Binding(get: { state.setup.hears }, set: { h in
                    state.changeModels { $0.setup.hears = h }
                }), options: ModelSetup.Hears.allCases.map { (value: $0, title: $0.title) })
            }
        }
        if choices.listensHere && !choices.liveIsLocal {
            SwitchRow("Let Live send my voice to \(liveRecipient)",
                      note: (choices.whisperElsewhere == nil ? "Listening keeps your voice on this Mac for hold-to-talk."
                                 : "Listening sends your voice only to your Whisper server.")
                          + " Live may send what you say to its model, so it stays off until you allow this.",
                      isOn: Binding(get: { state.setup.liveCloudVoice }, set: { on in state.changeModels { $0.setup.liveCloudVoice = on } }))
        }
    }

    var liveRecipient: String {
        Disclosure.recipient(spec: state.liveProvider, baseURL: { state.brainBaseURL(vendor: $0) }) ?? "its server"
    }

    // MARK: Long jobs

    @ViewBuilder var longJobs: some View {
        providerAndModel(.longJobs)
        if choices.liveIsChat, choices.providerID(.longJobs) != ModelChoices.off {
            SettingRow("Most steps in one job", note: "It always stops by itself when it is going in circles, and when you press Esc twice.") {
                PillPicker("Most steps in one job", selection: Binding(get: { state.setup.longJobsSteps }, set: { n in
                    state.changeModels { $0.setup.longJobsSteps = n }
                }), options: Set([0, 10, 20, 30, 50, 80, state.setup.longJobsSteps]).sorted().map { (value: $0, title: $0 == 0 ? "No limit" : "\($0)") })
            }
        }
    }

    // MARK: Planner

    @ViewBuilder var planner: some View {
        let p = BrainLaunch.provider(named: state.provider)
        providerAndModel(.planner)
        if p.name == ChatGPTPlan.providerName {
            ChatGPTPlanRow(state: state)
        } else if p.scripted {
            Note(ModelChoice.demoNotice)
        } else if p.keyAccount != nil {
            ModelPicksNote(provider: p.name, model: state.model)
        }
    }

    // MARK: Click finder

    @ViewBuilder var clickFinder: some View {
        providerAndModel(.clickFinder)
        if choices.providerID(.clickFinder) == ModelChoices.off {
            Note("Off, Handsfree clicks only what an app names in its accessibility information. Most apps do.")
        } else if ModelSetup.split(state.setup.clickFinder).vendor == ModelServer.clicks.rawValue {
            Note("A provider you added is asked the way click models such as Echo Vision 1 or MiniCPM-o expect. A general chat model there will miss often.")
        }
    }

    // MARK: Meetings

    @ViewBuilder var meetings: some View {
        providerAndModel(.meetings)
        Note("It must take pictures: it reads who is speaking off the meeting's window. What is said goes to it as text, and is turned into text by Listening.")
    }

    // MARK: Provider, then model

    static let addNew = "add-a-provider"

    /// The two rows Live, Long jobs, Planner and Click finder share, and what
    /// is missing: an address, a key.
    @ViewBuilder func providerAndModel(_ job: ModelJob) -> some View {
        let id = choices.providerID(job)
        SettingRow("Provider") {
            PillPicker("\(job.title): provider", selection: Binding(get: { id }, set: { v in
                if v == Self.addNew {
                    adding = job
                } else {
                    adding = nil
                    pick(job, v)
                }
            }), options: choices.options(job).map { (value: $0.id, title: $0.name) } + [(value: Self.addNew, title: "Add a provider\u{2026}")])
        }
        if adding == job {
            AddProviderForm(state: state, checks: checks, forLive: job == .live) { added in
                adding = nil
                if let added { pick(job, added.id) }
            }
        } else if let p = choices.entry(job) {
            if let problem = p.url.isEmpty ? "Enter its address under Providers." : ModelServer.own.problem(with: p.url) {
                Note(problem, color: P.holdText)
            }
            if choices.lacksKey(p, keySaved: state.keyIsSaved) {
                KeyField(state: state, account: p.keyAccount, title: "\(p.name) key", note: Self.keyNote(p), saved: { list(p, again: true) })
            }
            SettingRow("Model") {
                ModelMenu(label: "\(job.title): model", current: choices.modelName(job),
                          open: choices.mayLeaveModelOpen(job) ? "Whatever it serves" : nil,
                          names: ModelCatalog.names(checks.lists[p.id] ?? [], for: job, provider: p.id, suggested: choices.suggestedModels(job)),
                          loading: checks.busy.contains(p.id), appear: { list(p) }) { m in
                    state.changeModels { $0.setModel(job, m) }
                }
            }
            HStack(spacing: 10) {
                Button("Check") { list(p, again: true) }.buttonStyle(SecondaryButton())
                    .disabled(checks.busy.contains(p.id) || choices.lacksKey(p, keySaved: state.keyIsSaved))
                Button("Edit provider") { state.settingsPane = .providers }.buttonStyle(LinkButton())
                if checks.busy.contains(p.id) {
                    ProgressView().controlSize(.small)
                } else if let r = checks.servers[p.id] {
                    Note(r.message, color: r.ok ? P.landedText : P.cutaway)
                }
            }
        } else if ModelServer(rawValue: id) != nil {
            Note("This job has no provider now. Pick one, or add one.", color: P.holdText)
        }
    }

    func pick(_ job: ModelJob, _ id: String) {
        state.choose(job, provider: id)
        if let p = choices.entry(job) { list(p) }
    }

    static func keyNote(_ p: CustomProvider) -> String {
        let hint = BrainLaunch.providers.first { $0.vendor == p.id }?.keyHint
        return (hint.map { "Get one: \($0). " } ?? "") + "One key is shared by every job."
    }

    // MARK: Safety

    @ViewBuilder var safety: some View {
        SettingRow("Done by") {
            PillPicker("Safety check is done by", selection: Binding(get: { state.setup.safety }, set: { v in
                state.changeModels { $0.setup.safety = v }
            }), options: safetyOptions)
        }
        switch ModelSetup.split(state.setup.safety).vendor {
        case "": Note("Uses OpenAI when its key is saved and your Planner is in the cloud; the built-in rules otherwise.")
        case "local": Note("Keyword rules that run on this Mac. Nothing is sent. They ask more often than a model does.")
        case "openai": keyRow("OpenAI")
        case "gemini-decision": keyRow("Gemini")
        default: EmptyView()
        }
        Note("Whichever you pick, blocked actions stay blocked. What needs your OK is under Safety.")
    }

    /// The usual four, and the spec from config.toml when it is another one.
    var safetyOptions: [(value: String, title: String)] {
        var out: [(value: String, title: String)] = [
            (value: "", title: "Automatic"), (value: "local", title: "Built-in rules (this Mac)"),
            (value: "openai:gpt-6-luna", title: "OpenAI"), (value: "gemini-decision:gemini-decision-2", title: "Google"),
        ]
        let now = state.setup.safety
        if !out.contains(where: { $0.value == now }) { out.append((value: now, title: now)) }
        return out
    }

    // MARK: Speaking

    @ViewBuilder var speaking: some View {
        SwitchRow("Speak replies", note: "Reads them out loud, with captions on or off.", isOn: $state.voiceOn)
        SettingRow("Who speaks, and in which voice", note: state.speechService.disclosure) {
            Button("Open Voice") { state.settingsPane = .voice }.buttonStyle(SecondaryButton())
        }
    }

    // MARK: - Shared rows

    /// Where the Whisper server is (an address, or a provider the user added),
    /// whether it may get the voice when that is not this Mac, its model and a check.
    @ViewBuilder var whisperServer: some View {
        let server = ModelServer.whisper
        let id = server.rawValue
        let url = state.brainBaseURL(vendor: id) ?? server.defaultURL
        let picked = state.setup.provider(for: id)
        let setModel = { (m: String) in state.changeModels { $0.setup.whisperModel = m } }
        SettingRow("Where it is") {
            PillPicker("Whisper server: where it is", selection: Binding(get: { picked?.id ?? "" }, set: { v in
                if v == Self.addNew {
                    adding = .listening
                } else {
                    adding = nil
                    pickWhisper(v)
                }
            }), options: state.setup.whisperOptions.map { (value: $0.id, title: $0.name) } + [(value: Self.addNew, title: "Add a provider\u{2026}")])
        }
        if adding == .listening {
            AddProviderForm(state: state, checks: checks, forLive: false) { added in
                adding = nil
                if let added { pickWhisper(added.id) }
            }
        } else {
            if picked == nil {
                SettingRow("Address") {
                    CommitField("Server address", prompt: server.defaultURL, value: url == server.defaultURL ? "" : url, width: 290) { raw in
                        checks.forget(id)
                        state.changeModels { $0.setup.setURL(raw, for: server) }
                        check(server)
                    }
                }
            }
            if let problem = server.problem(with: url, allowed: state.setup.whisperAllowed) { Note(problem, color: P.holdText) }
            if let other = ModelServer.elsewhere(url) {
                SwitchRow("Send my voice to \(other)",
                          note: "What you say goes there to become text. If the address changes, this turns off until you allow the new one.",
                          isOn: Binding(get: { state.setup.whisperAllowed == other }, set: { on in
                              state.changeModels { $0.setup.allowWhisper(on, at: url) }
                          }))
            }
            // A service with many models must be told which one.
            modelRow(ids: checks.servers[id]?.ids ?? [], model: state.setup.whisperModel,
                     autoTitle: picked?.isLocal ?? true ? "Server's default" : nil, setModel: setModel)
            CheckRow(checks: checks, id: id, disabled: !Self.mayCheck(server, url)) { check(server) }
        }
    }

    func pickWhisper(_ id: String) {
        checks.forget(ModelServer.whisper.rawValue)
        state.changeModels { $0.setup.pickWhisper(provider: id) }
        check(.whisper)
    }

    @ViewBuilder func modelRow(ids: [String], model: String, autoTitle: String?, setModel: @escaping (String) -> Void) -> some View {
        let shown = model == ModelSetup.auto ? "" : model
        SettingRow("Model") {
            if let autoTitle, !ids.isEmpty {
                PillPicker("Model", selection: Binding(get: { shown }, set: setModel),
                           options: Self.modelOptions(autoTitle: autoTitle, ids: ids, current: model))
            } else {
                CommitField("Model", prompt: autoTitle ?? "Model name", value: shown, suggestions: ids, commit: setModel)
            }
        }
    }

    /// "Whatever it serves", the server's models, and the one picked when it is not among them.
    static func modelOptions(autoTitle: String, ids: [String], current: String) -> [(value: String, title: String)] {
        var out: [(value: String, title: String)] = [(value: "", title: autoTitle)]
        for id in ids { out.append((value: id, title: id)) }
        if !current.isEmpty, current != ModelSetup.auto, !ids.contains(current) { out.append((value: current, title: current)) }
        return out
    }

    /// A company's key, with a check once it is saved.
    @ViewBuilder func keyRow(_ provider: String) -> some View {
        let p = BrainLaunch.provider(named: provider)
        if let account = p.keyAccount {
            KeyField(state: state, account: account, title: "\(p.name) key", note: "Get one: \(p.keyHint). One key is shared by every job.")
            if state.keyIsSaved(account) {
                HStack(spacing: 10) {
                    Button("Check key") { checks.checkKey(p, baseURL: state.brainBaseURL(vendor: p.vendor)) }.buttonStyle(SecondaryButton())
                        .disabled(checks.busy.contains(account))
                    if checks.busy.contains(account) { ProgressView().controlSize(.small) } else if let said = checks.keys[account] { Note(said) }
                }
            }
        }
    }

    /// Every server and key the current choices use, each once.
    func checkAll() {
        var seen: Set<String> = []
        for p in providersInUse {
            list(p, again: true)
            seen.insert(p.keyAccount)
        }
        if choices.whisperServer { check(.whisper) }
        let accounts = state.keyAccountsForBrain.filter { state.keyIsSaved($0) }
        for p in BrainLaunch.providers {
            if let a = p.keyAccount, accounts.contains(a), seen.insert(a).inserted {
                checks.checkKey(p, baseURL: state.brainBaseURL(vendor: p.vendor))
            }
        }
    }
}

/// "Check", and what came back.
struct CheckRow: View {
    @ObservedObject var checks: ModelChecks
    let id: String
    var disabled = false
    let action: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Button("Check", action: action).buttonStyle(SecondaryButton()).disabled(disabled || checks.busy.contains(id))
            if checks.busy.contains(id) {
                ProgressView().controlSize(.small)
            } else if let r = checks.servers[id] {
                Note(r.message, color: r.ok ? P.landedText : P.cutaway)
            }
        }
    }
}

/// One Keychain entry: paste and save, or replace and remove. Never shows the key.
struct KeyField: View {
    @ObservedObject var state: AppState
    let account: String
    let title: String
    var note: String?
    /// After a key was saved, for example to list the models it opens.
    var saved: () -> Void = {}
    @ViewState private var draft = KeychainDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingRow(title, note: state.keyIsSaved(account) ? nil : note) {
                if state.keyIsSaved(account) && !draft.replacing {
                    HStack(spacing: 10) {
                        Text("Saved").font(T.label).foregroundStyle(P.landedText)
                        Button("Replace") { draft.beginReplacement() }.buttonStyle(LinkButton())
                        Button("Remove") { state.removeKey(account: account) }.buttonStyle(LinkButton())
                    }
                } else {
                    HStack(spacing: 8) {
                        SecureField("Paste the key", text: $draft.value)
                            .textFieldStyle(.plain).font(T.mono)
                            .padding(.horizontal, 10).frame(width: 190, height: 28)
                            .background(RoundedRectangle(cornerRadius: 9).stroke(P.hairlineStrong, lineWidth: 1))
                            .accessibilityLabel("\(title), paste the key")
                        Button("Save") {
                            if draft.save(using: { KeychainStore.save($0, account: account) }) {
                                state.keySaved(account: account)
                                saved()
                            }
                        }
                        .buttonStyle(SecondaryButton())
                        .disabled(!draft.canSave)
                    }
                }
            }
            if draft.saveFailed { Note("Could not save to the Keychain. Try again.", color: P.cutaway) }
        }
    }
}
