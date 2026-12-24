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

    func forget(_ id: String) { servers[id] = nil }

    /// `id`: a server slot or an added provider; `account`: where its key is saved.
    func check(_ id: String, url: String, account: String?) {
        guard !busy.contains(id) else { return }
        let key = account.flatMap { KeychainStore.read(account: $0) }
        guard let request = ServerCheck.request(url: url, key: key) else {
            servers[id] = .unreachable
            return
        }
        busy.insert(id)
        let config = URLSessionConfiguration.ephemeral
        // A server on this Mac is never reached through a proxy.
        if let host = request.url?.host, Disclosure.isLoopback(host: host) { config.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: config)
        session.dataTask(with: request) { data, response, _ in
            let result = ServerCheck.result(status: (response as? HTTPURLResponse)?.statusCode, body: data)
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async { [weak self] in
                self?.servers[id] = result
                self?.busy.remove(id)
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

    var choices: ModelChoices { state.modelChoices }

    var body: some View {
        SettingsPage("Models") {
            Note("Each job can use a different model. Open one to change it.")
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
            // List the models of the servers in use, so the menus are filled.
            for server in Set(ModelJob.allCases.compactMap { server(for: $0) }) { check(server) }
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
            if let server = server(for: job), let r = checks.servers[checkID(server)] { return r.ok ? P.landed : P.cutaway }
            return P.landed
        }
    }

    /// The server a job uses, nil when it is not on one of yours.
    func server(for job: ModelJob) -> ModelServer? {
        switch job {
        case .listening: return choices.whisperServer ? .whisper : nil
        case .live: return ModelServer(rawValue: ModelSetup.split(state.liveProvider).vendor)
        case .longJobs:
            guard ModelSetup.split(state.liveProvider).vendor == ModelServer.live.rawValue else { return nil }
            return state.setup.longJobs == .server ? .longJobs : state.setup.longJobs == .planner ? server(for: .planner) : nil
        case .planner: return ModelSetup.plannerServer(vendor: BrainLaunch.provider(named: state.provider).vendor)
        case .clickFinder: return ModelServer(rawValue: ModelSetup.split(state.setup.clickFinder).vendor)
        case .safety, .speaking: return nil
        }
    }

    /// Results are kept per provider the user added, else per server slot.
    func checkID(_ server: ModelServer) -> String { state.setup.links[server.rawValue] ?? server.rawValue }

    func check(_ server: ModelServer) {
        let url = state.brainBaseURL(vendor: server.rawValue) ?? server.defaultURL
        guard server.problem(with: url) == nil else { return }
        checks.check(checkID(server), url: url, account: state.setup.keyAccount(for: server))
    }

    static let linkPrefix = "custom:"

    /// What a "Runs on" menu shows for a slot: the added provider it uses, else `plain`.
    func runsOn(_ server: ModelServer, plain: String) -> String {
        state.setup.provider(for: server.rawValue).map { Self.linkPrefix + $0.id } ?? plain
    }

    /// The added providers, as entries of a "Runs on" menu.
    var addedProviders: [(value: String, title: String)] {
        state.setup.providers.filter { !$0.url.isEmpty }.map { (value: Self.linkPrefix + $0.id, title: $0.name) }
    }

    /// The provider id behind a menu value; nil for a built-in choice.
    static func linked(_ value: String) -> String? {
        value.hasPrefix(linkPrefix) ? String(value.dropFirst(linkPrefix.count)) : nil
    }

    @ViewBuilder func detail(_ job: ModelJob) -> some View {
        switch job {
        case .listening: listening
        case .live: live
        case .longJobs: longJobs
        case .planner: planner
        case .clickFinder: clickFinder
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
        optionRow("Whisper server", note: "A Whisper you run, reached at 127.0.0.1. Your voice goes nowhere else.", on: choices.whisperServer) {
            state.changeModels { $0.speechModel = ""; $0.voiceLocal = true }
        }
        if choices.whisperServer {
            serverFields(.whisper, model: state.setup.whisperModel, autoTitle: "Server's default") { m in
                state.changeModels { $0.setup.whisperModel = m }
            }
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

    static let liveModels: [String: [String]] = [
        "openai-realtime": ["gpt-realtime-2.1", "gpt-realtime-2.1-mini"],
        "gemini-live": ["gemini-live-1", "gemini-4-live"],
        "gemini-duplex": ["gemini-live-duplex-1"],
    ]

    /// Older spellings of a vendor, as this page's menu names it.
    var liveVendor: String {
        switch ModelSetup.split(LiveProviders.forApp(state.liveProvider)).vendor {
        case "openai", "realtime", "openai-realtime": return "openai-realtime"
        case "gemini", "gemini-live": return "gemini-live"
        case let v: return v
        }
    }

    @ViewBuilder var live: some View {
        let vendor = liveVendor
        let model = ModelSetup.split(state.liveProvider).model
        SettingRow("Runs on") {
            PillPicker("Live runs on", selection: Binding(get: { vendor == ModelServer.live.rawValue ? runsOn(.live, plain: vendor) : vendor }, set: { v in
                state.changeModels { s in
                    if let id = Self.linked(v) {
                        s.setup.links[ModelServer.live.rawValue] = id
                        s.liveProvider = "local-omni:\(ModelSetup.auto)"
                        return
                    }
                    s.setup.links[ModelServer.live.rawValue] = nil
                    let first = Self.liveModels[v]?.first ?? (v == ModelServer.live.rawValue ? ModelSetup.auto : "")
                    if v != vendor { s.liveProvider = "\(v):\(first)" }
                }
            }), options: addedProviders + [
                (value: "local-omni", title: "My server"),
                (value: "local-realtime", title: "My realtime server"),
                (value: "gemini-live", title: "Google"),
                (value: "gemini-duplex", title: "Google (duplex)"),
                (value: "openai-realtime", title: "OpenAI"),
            ])
        }
        if let server = ModelServer(rawValue: vendor) {
            serverFields(server, model: model, autoTitle: server == .live ? "Whatever it serves" : nil) { m in
                state.changeModels { $0.liveProvider = "\(vendor):\(m.isEmpty && server == .live ? ModelSetup.auto : m)" }
            }
            if server == .live {
                SettingRow("What it gets when you speak",
                           note: "Text works with any model and allows instant commands. Your voice needs a model that takes audio.") {
                    PillPicker("What it gets when you speak", selection: Binding(get: { state.setup.hears }, set: { h in
                        state.changeModels { $0.setup.hears = h }
                    }), options: ModelSetup.Hears.allCases.map { (value: $0, title: $0.title) })
                }
            } else {
                Note("For a server that speaks OpenAI's Realtime protocol.")
            }
        } else {
            SettingRow("Model") {
                CommitField("Live model", prompt: "Model name", value: model, suggestions: Self.liveModels[vendor] ?? []) { m in
                    guard !m.isEmpty else { return }
                    state.changeModels { $0.liveProvider = "\(vendor):\(m)" }
                }
            }
            keyRow(vendor == "openai-realtime" ? "OpenAI" : "Gemini")
        }
        if choices.listensHere && !choices.liveIsLocal {
            SwitchRow("Let Live send my voice to \(liveRecipient)",
                      note: "Listening keeps your voice on this Mac for hold-to-talk. Live streams the microphone to its model, so it stays off until you allow this.",
                      isOn: Binding(get: { state.setup.liveCloudVoice }, set: { on in state.changeModels { $0.setup.liveCloudVoice = on } }))
        }
    }

    var liveRecipient: String {
        Disclosure.recipient(spec: state.liveProvider, baseURL: { state.brainBaseURL(vendor: $0) }) ?? "its server"
    }

    // MARK: Long jobs

    @ViewBuilder var longJobs: some View {
        if liveVendor != ModelServer.live.rawValue {
            Note("Google's and OpenAI's Live models hand long jobs to your Planner by themselves. This is for Live on your own server.")
        } else {
            SettingRow("Handled by") {
                PillPicker("Long jobs are handled by", selection: Binding(get: {
                    let mode = state.setup.longJobs
                    return mode == .server ? runsOn(.longJobs, plain: mode.rawValue) : mode.rawValue
                }, set: { v in
                    state.changeModels { s in
                        if let id = Self.linked(v) {
                            s.setup.longJobs = .server
                            if s.setup.links[ModelServer.longJobs.rawValue] != id { s.setup.longJobsModel = "" }
                            s.setup.links[ModelServer.longJobs.rawValue] = id
                        } else {
                            s.setup.longJobs = ModelSetup.LongJobs(rawValue: v) ?? .off
                            s.setup.links[ModelServer.longJobs.rawValue] = nil
                        }
                    }
                }), options: [
                    (value: ModelSetup.LongJobs.off.rawValue, title: "Live itself"),
                    (value: ModelSetup.LongJobs.planner.rawValue, title: "Same as Planner"),
                    (value: ModelSetup.LongJobs.server.rawValue, title: "Another server"),
                ] + addedProviders)
            }
            if state.setup.longJobs == .server {
                serverFields(.longJobs, model: state.setup.longJobsModel, autoTitle: "Whatever it serves") { m in
                    state.changeModels { $0.setup.longJobsModel = m == ModelSetup.auto ? "" : m }
                }
            }
            if state.setup.longJobs != .off {
                SettingRow("Most steps in one job") {
                    PillPicker("Most steps in one job", selection: Binding(get: { state.setup.longJobsSteps }, set: { n in
                        state.changeModels { $0.setup.longJobsSteps = n }
                    }), options: Set([10, 20, 30, 50, 80, state.setup.longJobsSteps]).sorted().map { (value: $0, title: "\($0)") })
                }
            }
        }
    }

    // MARK: Planner

    @ViewBuilder var planner: some View {
        let p = BrainLaunch.provider(named: state.provider)
        SettingRow("Runs on") {
            PillPicker("Planner runs on", selection: Binding(get: { p.name == BrainLaunch.ownServerName ? runsOn(.own, plain: p.name) : p.name }, set: { v in
                pickPlanner(v)
            }), options: plannerOptions)
        }
        if let server = ModelSetup.plannerServer(vendor: p.vendor) {
            serverFields(server, model: state.model, autoTitle: "Whatever it serves") { m in
                state.changeModels { $0.model = m.isEmpty ? ModelSetup.auto : m }
            }
        } else if p.name == ChatGPTPlan.providerName {
            ChatGPTPlanRow(state: state)
        } else if p.scripted {
            Note(ModelChoice.demoNotice)
        } else {
            SettingRow("Model") {
                CommitField("Planner model", prompt: p.defaultModel, value: state.model,
                            suggestions: Array(Set([p.defaultModel, ModelChoice.preselectedModel(provider: p.name)])).sorted()) { m in
                    state.changeModels { $0.model = m.isEmpty ? ModelChoice.preselectedModel(provider: p.name) : m }
                }
            }
            keyRow(p.name)
            ModelPicksNote(provider: p.name, model: state.model)
        }
    }

    var plannerOptions: [(value: String, title: String)] {
        BrainLaunch.providers.map { (value: $0.name, title: $0.name == "Local" ? "Ollama" : $0.name) } + addedProviders
    }

    func pickPlanner(_ v: String) {
        let slot = ModelServer.own.rawValue
        if let id = Self.linked(v) {
            guard state.setup.links[slot] != id || state.provider != BrainLaunch.ownServerName else { return }
            state.changeModels { s in
                s.setup.links[slot] = id
                s.provider = BrainLaunch.ownServerName
                s.model = ModelSetup.auto
            }
            check(.own)
        } else if v == BrainLaunch.ownServerName {
            state.changeModels { s in
                s.setup.links[slot] = nil
                s.provider = v
                s.model = ModelSetup.auto
            }
        } else {
            state.chooseModel(v)
        }
    }

    // MARK: Click finder

    @ViewBuilder var clickFinder: some View {
        let (vendor, model) = ModelSetup.split(state.setup.clickFinder)
        SettingRow("Runs on") {
            PillPicker("Click finder runs on", selection: Binding(get: { vendor == ModelServer.clicks.rawValue ? runsOn(.clicks, plain: vendor) : vendor }, set: { v in
                state.changeModels { s in
                    if let id = Self.linked(v) {
                        s.setup.links[ModelServer.clicks.rawValue] = id
                        s.setup.clickFinder = "minicpm:\(ModelSetup.auto)"
                        return
                    }
                    s.setup.links[ModelServer.clicks.rawValue] = nil
                    s.setup.clickFinder = v.isEmpty ? "" : v == ModelServer.clicks.rawValue ? "\(v):\(ModelSetup.auto)" : ModelSetup.googleClicks
                }
            }), options: [
                (value: "", title: "Off"),
                (value: ModelServer.clicks.rawValue, title: "My server"),
                (value: "gemini-computer-use", title: "Google"),
            ] + addedProviders)
        }
        switch vendor {
        case "": Note("Off, Handsfree clicks only what an app names in its accessibility information. Most apps do.")
        case ModelServer.clicks.rawValue:
            serverFields(.clicks, model: model, autoTitle: "Whatever it serves") { m in
                state.changeModels { $0.setup.clickFinder = "minicpm:\(m.isEmpty ? ModelSetup.auto : m)" }
            }
            Note("For a click model such as Echo Vision 1 or MiniCPM-o. A general chat model will miss often.")
        default:
            SettingRow("Model") {
                CommitField("Click model", prompt: "Model name", value: model, suggestions: [ModelSetup.split(ModelSetup.googleClicks).model]) { m in
                    state.changeModels { $0.setup.clickFinder = m.isEmpty ? ModelSetup.googleClicks : "\(vendor):\(m)" }
                }
            }
            keyRow("Gemini")
        }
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
        SettingRow("Voice") {
            PillPicker("Replies are spoken by", selection: Binding(get: { !state.voiceOn ? 0 : state.voiceEngine == .system ? 1 : 2 }, set: { v in
                state.voiceOn = v != 0
                guard v != 0 else { return }
                let engine: SpeechSettings.Engine = v == 1 ? .system : .openai
                if engine != state.voiceEngine {
                    state.voiceEngine = engine
                    state.voiceName = ""
                }
            }), options: [(value: 0, title: "Off"), (value: 1, title: "This Mac"), (value: 2, title: "OpenAI")])
        }
        if state.voiceOn {
            if state.voiceEngine == .openai { keyRow("OpenAI") }
            SettingRow("Try it") { Button("Play a test reply") { state.playTestReply() }.buttonStyle(SecondaryButton()) }
        }
        Note("Answers are always written on screen too. Pick the voice and its speed under Voice.")
    }

    // MARK: - Shared rows

    /// Address, model, key and a check, for a server you run.
    /// `autoTitle`: shown for "let the server decide"; nil when a name is needed.
    @ViewBuilder func serverFields(_ server: ModelServer, model: String, autoTitle: String?, setModel: @escaping (String) -> Void) -> some View {
        let url = state.brainBaseURL(vendor: server.rawValue) ?? server.defaultURL
        let id = checkID(server)
        let added = state.setup.provider(for: server.rawValue)
        let ids = checks.servers[id]?.ids ?? []
        // A service with many models has no "the one it serves".
        let auto = added.map { $0.isLocal } ?? true ? autoTitle : nil
        if let added {
            SettingRow("Address", note: added.url) {
                Button("Edit provider") { state.settingsPane = .providers }.buttonStyle(SecondaryButton())
            }
        } else {
            SettingRow("Address") {
                CommitField("Server address", prompt: server.defaultURL.isEmpty ? "http://127.0.0.1:18083/v1" : server.defaultURL,
                            value: url == server.defaultURL ? "" : url, width: 290) { raw in
                    checks.forget(id)
                    state.changeModels { $0.setup.setURL(raw, for: server) }
                    check(server)
                }
            }
        }
        if let problem = server.problem(with: url) { Note(problem, color: P.holdText) }
        modelRow(ids: ids, model: model, autoTitle: auto, setModel: setModel)
        if added == nil, let account = server.keyAccount {
            KeyField(state: state, account: account, title: "Key", note: "Only if your server asks for one.")
        }
        CheckRow(checks: checks, id: id, disabled: server.problem(with: url) != nil) { check(server) }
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
        for job in ModelJob.allCases {
            if let server = server(for: job), seen.insert(checkID(server)).inserted { check(server) }
        }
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
                            if draft.save(using: { KeychainStore.save($0, account: account) }) { state.keySaved(account: account) }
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
