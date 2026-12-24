import Foundation

/// The jobs a model does in Handsfree, in the order a request passes through
/// them. Settings > Models shows one card for each. (The "engine", also called
/// the brain in the code, is not a model: it is the background program that
/// calls these.)
public enum ModelJob: String, CaseIterable, Identifiable, Sendable {
    case listening, live, longJobs, planner, clickFinder, safety, speaking
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .listening: return "Listening"
        case .live: return "Live"
        case .longJobs: return "Long jobs"
        case .planner: return "Planner"
        case .clickFinder: return "Click finder"
        case .safety: return "Safety check"
        case .speaking: return "Speaking"
        }
    }

    /// What the job is, in one plain sentence.
    public var summary: String {
        switch self {
        case .listening: return "Turns your speech into text (STT)."
        case .live: return "The fast model you talk to while Live is on. It sees the screen and acts."
        case .longJobs: return "Takes over from Live when a request needs many steps."
        case .planner: return "Handles what you type, and hold-to-talk, when Live is off."
        case .clickFinder: return "Finds a button by sight when an app does not name it. Used in Live."
        case .safety: return "Judges each action before it runs."
        case .speaking: return "Reads replies out loud."
        }
    }

    public var optional: Bool { self == .longJobs || self == .clickFinder || self == .speaking }
}

/// A server you run, by the name the engine gives its address
/// (`[base_urls]` in src/handsfree/config.py).
public enum ModelServer: String, CaseIterable, Sendable {
    case ollama, lmstudio
    case own = "openai-compatible"
    case live = "local-omni"
    case liveRealtime = "local-realtime"
    case longJobs = "local-planner"
    case clicks = "minicpm"
    case whisper = "whisper-local"

    /// The engine's own default (DEFAULT_BASE_URLS); "" when it has none.
    public var defaultURL: String {
        switch self {
        case .ollama: return "http://127.0.0.1:11434/v1"
        case .lmstudio: return "http://127.0.0.1:1234/v1"
        case .own, .liveRealtime: return "http://127.0.0.1:8000/v1"
        case .live: return "http://127.0.0.1:8080/v1"
        case .longJobs: return ""
        case .clicks: return "http://127.0.0.1:8081/v1"
        case .whisper: return "http://127.0.0.1:8178/v1"
        }
    }

    /// Keychain account of its optional key; nil when it takes none.
    public var keyAccount: String? {
        switch self {
        case .ollama: return "OLLAMA_API_KEY"
        case .own: return "OPENAI_COMPATIBLE_API_KEY"
        case .live: return "LOCAL_OMNI_API_KEY"
        case .liveRealtime: return "LOCAL_REALTIME_API_KEY"
        case .longJobs: return "LOCAL_PLANNER_API_KEY"
        case .clicks: return "MINICPM_API_KEY"
        case .lmstudio, .whisper: return nil
        }
    }


    /// The address as the engine takes it: "127.0.0.1:18082" becomes
    /// "http://127.0.0.1:18082/v1". "localhost" becomes 127.0.0.1, because
    /// the engine counts only the literal address as staying on this Mac.
    public static func normalized(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard var c = URLComponents(string: s) else { return s }
        if c.host?.lowercased() == "localhost" { c.host = "127.0.0.1" }
        if c.path.isEmpty { c.path = "/v1" }
        return c.string ?? s
    }

    /// Why the engine would refuse this address, nil when it is fine.
    public func problem(with raw: String) -> String? {
        let url = Self.normalized(raw)
        if url.isEmpty { return defaultURL.isEmpty ? "Enter the server's address." : nil }
        guard let c = URLComponents(string: url), let host = c.host, !host.isEmpty else { return "That is not a web address." }
        if c.user != nil || c.password != nil { return "Leave the user name and password out of the address." }
        if self == .whisper, host == "::1" || Disclosure.isLoopback(host: host) { return nil }
        if self == .whisper { return "Your voice stays on this Mac, so this must be 127.0.0.1. An SSH tunnel to another machine works." }
        if !KeyCheck.brainAllows(baseURL: url) {
            return "Use https:// for another machine, or an SSH tunnel to a port on 127.0.0.1."
        }
        return nil
    }
}

/// A provider the user added: any OpenAI-compatible service or server, under a
/// name of their own. Every job that takes "my server" can use it.
public struct CustomProvider: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var url: String

    public init(id: String = CustomProvider.newID(), name: String, url: String) {
        self.id = id
        self.name = name
        self.url = url
    }

    public static func newID() -> String { String(UUID().uuidString.prefix(8)) }

    /// Keychain account of its key; one per provider, whatever it is called later.
    public var keyAccount: String { "HANDSFREE_PROVIDER_\(id)_API_KEY" }

    /// Runs on this Mac's own address (a tunnel counts).
    public var isLocal: Bool { URLComponents(string: url)?.host.map { Disclosure.isLoopback(host: $0) } ?? false }

    /// Services that speak OpenAI's protocol, to start from. The address can be changed.
    public static let templates: [(name: String, url: String)] = [
        ("Groq", "https://api.groq.com/openai/v1"), ("xAI", "https://api.x.ai/v1"),
        ("Mistral", "https://api.mistral.ai/v1"), ("Together", "https://api.together.xyz/v1"),
        ("Fireworks", "https://api.fireworks.ai/inference/v1"),
    ]
}

/// Everything about models that is not already its own setting (the planner's
/// provider and model, the Live model and the on-device speech model are).
/// The engine the app starts gets it as environment variables, which win over
/// config.toml: what Settings shows is what runs.
public struct ModelSetup: Codable, Equatable, Sendable {
    public enum LongJobs: String, Codable, CaseIterable, Sendable {
        case off, planner, server
    }

    /// How your words reach a Live model on your own server.
    public enum Hears: String, Codable, CaseIterable, Sendable {
        case text = "stt", audio = "model", both
        public var title: String {
            switch self {
            case .text: return "Text from Listening"
            case .audio: return "Your voice"
            case .both: return "Both"
            }
        }
    }

    /// Your servers' addresses, by `ModelServer.rawValue`. Missing: the default.
    public var urls: [String: String] = [:]
    /// The providers the user added (Settings > Providers).
    public var providers: [CustomProvider] = []
    /// Which of them a server slot (`ModelServer.rawValue`) uses, by id.
    /// Missing: the slot's own address.
    public var links: [String: String] = [:]
    public var longJobs: LongJobs = .off
    /// "" = whichever model the server serves.
    public var longJobsModel = ""
    public var longJobsSteps = 30
    public var hears: Hears = .text
    /// Cloud speech-to-text spec, used when no on-device model or Whisper
    /// server is picked. "" = the engine decides.
    public var cloudListening = ""
    public var whisperModel = ""
    /// Spec of the click finder; "" = off.
    public var clickFinder = ModelSetup.googleClicks
    /// Spec of the safety check; "" = automatic.
    public var safety = ""
    /// The user agreed that Live may stream the microphone to a model off
    /// this Mac although Listening runs on it.
    public var liveCloudVoice = false

    public static let googleClicks = "gemini-computer-use:gemini-3.5-flash-lite"
    public static let openAIListening = "openai:gpt-4o-mini-transcribe"
    public static let googleListening = "gemini:gemini-3.5-flash-lite"
    /// A model name the engine resolves by asking the server.
    public static let auto = "auto"

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case urls, providers, links, longJobs, longJobsModel, longJobsSteps, hears, cloudListening, whisperModel, clickFinder, safety, liveCloudVoice
    }

    /// Missing or unknown values keep their default, so a setting added
    /// later never throws the saved ones away.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<V: Decodable>(_ key: CodingKeys, _ fallback: V) -> V { (try? c.decodeIfPresent(V.self, forKey: key)) ?? fallback }
        urls = get(.urls, urls)
        providers = get(.providers, providers)
        links = get(.links, links)
        longJobs = get(.longJobs, longJobs)
        longJobsModel = get(.longJobsModel, longJobsModel)
        longJobsSteps = get(.longJobsSteps, longJobsSteps)
        hears = get(.hears, hears)
        cloudListening = get(.cloudListening, cloudListening)
        whisperModel = get(.whisperModel, whisperModel)
        clickFinder = get(.clickFinder, clickFinder)
        safety = get(.safety, safety)
        liveCloudVoice = get(.liveCloudVoice, liveCloudVoice)
    }

    // MARK: - Addresses

    /// The address the user set, nil when they set none.
    public func customURL(_ vendor: String) -> String? {
        if let p = provider(for: vendor) { return p.url.isEmpty ? nil : p.url }
        guard let u = urls[vendor], !u.isEmpty else { return nil }
        return u
    }

    /// The address in use.
    public func url(_ server: ModelServer) -> String { customURL(server.rawValue) ?? server.defaultURL }

    /// The added provider a slot uses, nil for its own address.
    public func provider(for vendor: String) -> CustomProvider? {
        guard let id = links[vendor] else { return nil }
        return providers.first { $0.id == id }
    }

    /// Removes an added provider; jobs that used it go back to their own address.
    public mutating func removeProvider(_ id: String) {
        providers.removeAll { $0.id == id }
        links = links.filter { $0.value != id }
    }

    /// Another address for a built-in cloud provider (a gateway); "" = the company's own.
    public mutating func setGateway(_ raw: String, vendor: String) {
        var u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix("/") { u.removeLast() }
        urls[vendor] = u.isEmpty ? nil : u
    }

    /// Keychain account a server slot's key comes from.
    public func keyAccount(for server: ModelServer) -> String? {
        guard let account = server.keyAccount else { return nil }
        return provider(for: server.rawValue)?.keyAccount ?? account
    }

    public mutating func setURL(_ raw: String, for server: ModelServer) {
        let u = ModelServer.normalized(raw)
        urls[server.rawValue] = u.isEmpty ? nil : u
    }

    // MARK: - What the engine gets

    /// The planner's server when it is one you run; nil for a cloud provider.
    public static func plannerServer(vendor: String) -> ModelServer? {
        [.ollama, .lmstudio, .own].first { $0.rawValue == vendor }
    }

    /// Environment for the engine the app starts. `plannerSpec` is sent here
    /// too, so a planner named in config.toml no longer beats the app's.
    public func environment(plannerSpec: String) -> [String: String] {
        var env: [String: String] = ["HANDSFREE_PROVIDER": plannerSpec]
        for vendor in Set(urls.keys).union(links.keys) {
            if let u = customURL(vendor) { env[Self.baseURLEnv(vendor)] = u }
        }
        let (vendor, model) = Self.split(plannerSpec)
        switch longJobs {
        case .off:
            env["HANDSFREE_LIVE_PLANNER"] = ""
        case .server:
            env["HANDSFREE_LIVE_PLANNER"] = longJobsModel.isEmpty ? Self.auto : longJobsModel
        case .planner:
            if let server = Self.plannerServer(vendor: vendor) {
                env["HANDSFREE_LIVE_PLANNER"] = model.isEmpty ? Self.auto : model
                env[Self.baseURLEnv(ModelServer.longJobs.rawValue)] = url(server)
            } else {
                env["HANDSFREE_LIVE_PLANNER"] = ""
            }
        }
        env["HANDSFREE_LIVE_PLANNER_STEPS"] = String(max(1, longJobsSteps))
        env["HANDSFREE_LOCAL_OMNI_HEARS"] = hears.rawValue
        env["HANDSFREE_GROUNDER"] = clickFinder
        env["HANDSFREE_LIVE_CLOUD_VOICE"] = liveCloudVoice ? "1" : "0"
        if !safety.isEmpty { env["HANDSFREE_DECIDER"] = safety }
        // A `--stt` flag (an on-device model or the Whisper server) wins over this.
        if !cloudListening.isEmpty { env["HANDSFREE_STT"] = cloudListening }
        if !whisperModel.isEmpty { env["HANDSFREE_STT_LOCAL_MODEL"] = whisperModel }
        return env
    }

    /// Keychain accounts these choices need besides the planner's and Live's.
    public func keyAccounts(plannerVendor: String, live: String) -> [String] {
        var out: [String] = []
        func add(_ a: String?) { if let a, !out.contains(a) { out.append(a) } }
        func slot(_ s: ModelServer?) { if let s { add(keyAccount(for: s)) } }
        slot(Self.plannerServer(vendor: plannerVendor))
        slot(ModelServer(rawValue: Self.split(live).vendor))
        if longJobs == .server { slot(.longJobs) }
        if let clicks = ModelServer(rawValue: Self.split(clickFinder).vendor) { slot(clicks) } else { add(Self.keyAccount(spec: clickFinder)) }
        add(Self.keyAccount(spec: safety))
        add(Self.keyAccount(spec: cloudListening))
        return out
    }

    /// The keys under the names the engine reads: an added provider's key
    /// goes to each slot that uses it, and the planner's to long jobs when
    /// they share a server.
    public func engineKeys(_ saved: [String: String], plannerVendor: String) -> [String: String] {
        var keys = saved
        for server in ModelServer.allCases {
            guard let name = server.keyAccount, let p = provider(for: server.rawValue) else { continue }
            keys[name] = saved[p.keyAccount]  // its own key, or none: never one meant for another address
        }
        for p in providers { keys[p.keyAccount] = nil }
        guard longJobs == .planner, let from = Self.plannerServer(vendor: plannerVendor)?.keyAccount,
              let to = ModelServer.longJobs.keyAccount, let value = keys[from] else { return keys }
        var out = keys
        out[to] = value
        return out
    }

    /// The Keychain account a spec's service reads its key from.
    public static func keyAccount(spec: String) -> String? {
        switch split(spec).vendor {
        case "openai", "openai-realtime", "openai-responses", "realtime": return "OPENAI_API_KEY"
        case "gemini", "gemini-live", "gemini-duplex", "gemini-computer-use", "gemini-decision": return "GEMINI_API_KEY"
        case "anthropic": return "ANTHROPIC_API_KEY"
        case "openrouter": return "OPENROUTER_API_KEY"
        case "deepseek": return "DEEPSEEK_API_KEY"
        case "structured": return keyAccount(spec: split(spec).model)
        case let v: return ModelServer(rawValue: v)?.keyAccount
        }
    }

    static func baseURLEnv(_ vendor: String) -> String {
        "HANDSFREE_\(vendor.uppercased().replacingOccurrences(of: "-", with: "_"))_BASE_URL"
    }

    /// Specs that receive the screen while Live is on, besides the Live model.
    public func liveHelpers(plannerSpec: String) -> [String] {
        var out: [String] = []
        switch longJobs {
        case .off: break
        case .server: out.append("\(ModelServer.longJobs.rawValue):\(longJobsModel)")
        case .planner: if Self.plannerServer(vendor: Self.split(plannerSpec).vendor) != nil { out.append(plannerSpec) }
        }
        if !clickFinder.isEmpty { out.append(clickFinder) }
        return out
    }

    public static func split(_ spec: String) -> (vendor: String, model: String) {
        guard let i = spec.firstIndex(of: ":") else { return (spec.trimmingCharacters(in: .whitespaces).lowercased(), "") }
        return (spec[..<i].trimmingCharacters(in: .whitespaces).lowercased(),
                spec[spec.index(after: i)...].trimmingCharacters(in: .whitespaces))
    }

    // MARK: - First launch: take over config.toml

    /// What a first launch reads from the engine's config file, so a setup
    /// made by hand shows up in Settings.
    public struct Imported: Equatable, Sendable {
        public var setup = ModelSetup()
        public var provider: String?
        public var model: String?
        public var live: String?
        public var speechModel: String?
        public var whisperServer = false
        public var language: String?
    }

    /// What Freefall.app, which Handsfree comes from, had picked in its own settings.
    public struct Previous: Equatable, Sendable {
        public var provider: String?
        public var model: String?
        public var live: String?
        public var speechModel: String?
        public init(provider: String? = nil, model: String? = nil, live: String? = nil, speechModel: String? = nil) {
            self.provider = provider
            self.model = model
            self.live = live
            self.speechModel = speechModel
        }
    }

    /// nil when neither the file nor the earlier app names a model or a
    /// server. The earlier app's own choices win over the file, as they did there.
    public static func importing(configText: String?, previous: Previous = Previous()) -> Imported? {
        let text = configText ?? ""
        func value(_ key: String) -> String? { Disclosure.configValue(section: "", key: key, configText: text) }
        var out = Imported()
        var found = false
        if let p = BrainLaunch.providers.first(where: { $0.name == previous.provider }), !p.scripted {
            out.provider = p.name
            out.model = previous.model.flatMap { $0.isEmpty ? nil : $0 } ?? p.defaultModel
            found = true
        }
        for server in ModelServer.allCases {
            guard let u = Disclosure.configValue(section: "base_urls", key: server.rawValue, configText: text) else { continue }
            out.setup.setURL(u, for: server)
            found = true
        }
        if out.provider == nil, let spec = value("provider") {
            let (vendor, model) = split(spec)
            if let p = BrainLaunch.providers.first(where: { $0.vendor == vendor && !$0.scripted }) {
                (out.provider, out.model) = (p.name, model)
                found = true
            }
        }
        if let live = previous.live ?? value("live_provider") {
            out.live = live
            found = true
        }
        if let model = value("live_planner"), out.setup.customURL(ModelServer.longJobs.rawValue) != nil {
            out.setup.longJobs = .server
            out.setup.longJobsModel = model == auto ? "" : model
            found = true
        }
        // The larger model you host is the natural planner when the file
        // names none: the alternative is a cloud default nobody asked for.
        if out.provider == nil, out.setup.longJobs == .server {
            out.provider = BrainLaunch.ownServerName
            out.model = out.setup.longJobsModel.isEmpty ? auto : out.setup.longJobsModel
            out.setup.setURL(out.setup.url(.longJobs), for: .own)
            out.setup.longJobs = .planner
        }
        if let n = value("live_planner_steps").flatMap({ Int($0) }), n > 0 { out.setup.longJobsSteps = n }
        if let h = value("local_omni_hears").flatMap({ Hears(rawValue: $0) }) { out.setup.hears = h }
        if let g = value("grounder") {
            out.setup.clickFinder = g
            found = true
        }
        if let d = value("decider") {
            out.setup.safety = d
            found = true
        }
        if let stt = value("stt") {
            let (vendor, model) = split(stt)
            if LocalSpeechModel.named(stt) != nil {
                out.speechModel = stt
            } else if vendor == ModelServer.whisper.rawValue {
                out.whisperServer = true
                out.setup.whisperModel = model
            } else {
                out.setup.cloudListening = stt
            }
            found = true
        }
        if let m = LocalSpeechModel.named(previous.speechModel) {
            out.speechModel = m.id
            found = true
        }
        if let m = value("stt_local_model"), out.setup.whisperModel.isEmpty { out.setup.whisperModel = m }
        out.language = value("stt_language")
        return found ? out : nil
    }
}

/// One tap that fills every job from the same place.
public enum ModelPreset: String, CaseIterable, Identifiable, Sendable {
    case ownServers, openAI, google
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .ownServers: return "My own servers"
        case .openAI: return "OpenAI"
        case .google: return "Google"
        }
    }
    public var note: String {
        switch self {
        case .ownServers: return "Nothing goes to a cloud company. You run the models."
        case .openAI: return "One OpenAI key does everything."
        case .google: return "One Gemini key does everything."
        }
    }
    /// What each choice becomes. The user's server addresses are kept.
    public func values(keeping old: ModelSetup) -> (provider: String, live: String, speechModel: String, setup: ModelSetup) {
        var s = old
        s.liveCloudVoice = false
        switch self {
        case .ownServers:
            s.longJobs = .planner
            s.hears = .text
            s.clickFinder = old.customURL(ModelServer.clicks.rawValue) == nil ? "" : "minicpm:\(ModelSetup.auto)"
            if old.clickFinder.hasPrefix("minicpm:") { s.clickFinder = old.clickFinder }
            s.safety = "local"
            s.cloudListening = ""
            return (BrainLaunch.ownServerName, "local-omni:\(ModelSetup.auto)", LocalSpeechModel.defaultID, s)
        case .openAI:
            s.longJobs = .off
            s.clickFinder = ""
            s.safety = "openai:gpt-6-luna"
            s.cloudListening = ModelSetup.openAIListening
            return ("OpenAI", LiveProviders.openAIDefault, "", s)
        case .google:
            s.longJobs = .off
            s.clickFinder = ModelSetup.googleClicks
            s.safety = "gemini-decision:gemini-decision-2"
            s.cloudListening = ModelSetup.googleListening
            return ("Gemini", LiveProviders.appDefault, "", s)
        }
    }
}

/// How one job stands, for its card.
public struct ModelJobStatus: Equatable, Sendable {
    public enum Level: Equatable, Sendable { case ready, off, needs }
    public var level: Level
    /// The choice, in a few words: "Parakeet v3", "Your server".
    public var choice: String
    /// Where it runs: "On this Mac", "OpenAI". "" when off.
    public var place: String
    /// What to do next when something is missing.
    public var problem: String?
}

/// Every model choice at once: what the cards show, decided in one place.
public struct ModelChoices: Equatable, Sendable {
    public var provider: String
    public var model: String
    public var live: String
    public var speechModel: String
    public var whisperServer: Bool
    public var speaks: Bool
    public var speaksInCloud: Bool
    public var setup: ModelSetup

    public init(provider: String, model: String, live: String, speechModel: String, whisperServer: Bool,
                speaks: Bool, speaksInCloud: Bool, setup: ModelSetup) {
        self.provider = provider
        self.model = model
        self.live = live
        self.speechModel = speechModel
        self.whisperServer = whisperServer
        self.speaks = speaks
        self.speaksInCloud = speaksInCloud
        self.setup = setup
    }

    /// Listening happens on this Mac.
    public var listensHere: Bool { whisperServer || !speechModel.isEmpty }

    /// The Live model runs on this Mac's own address (a tunnel counts).
    public var liveIsLocal: Bool {
        guard let vendor = LiveProviders.selfHostedVendor(live) else { return false }
        return LiveProviders.staysOnMac(live, baseURL: setup.customURL(vendor))
    }

    /// Live would send the voice away although Listening keeps it here, and
    /// the user has not agreed to that.
    public var liveNeedsVoiceConsent: Bool { listensHere && !liveIsLocal && !setup.liveCloudVoice }

    private func place(_ spec: String) -> String {
        let (vendor, _) = ModelSetup.split(spec)
        guard let server = ModelServer(rawValue: vendor) else { return Disclosure.recipient(spec: spec) ?? "On this Mac" }
        if let p = setup.provider(for: vendor) { return p.name }
        let host = URLComponents(string: setup.url(server))?.host ?? ""
        return host.isEmpty || Disclosure.isLoopback(host: host) ? "Your server, via this Mac" : "Your server at \(host)"
    }

    private func missing(_ spec: String, _ keySaved: (String) -> Bool) -> String? {
        let (vendor, model) = ModelSetup.split(spec)
        if let server = ModelServer(rawValue: vendor) {
            if let p = setup.provider(for: vendor), p.url.isEmpty { return "Enter \(p.name)'s address under Providers." }
            if let problem = server.problem(with: setup.url(server)) { return problem }
            // A service with many models has no "the one it serves".
            if let p = setup.provider(for: vendor), !p.isLocal, server != .whisper, model.isEmpty || model == ModelSetup.auto {
                return "Pick one of \(p.name)'s models."
            }
            return nil
        }
        guard let account = ModelSetup.keyAccount(spec: spec), !keySaved(account) else { return nil }
        return "Add your \(Disclosure.recipient(spec: spec) ?? vendor) key."
    }

    private func status(_ spec: String, choice: String, _ keySaved: (String) -> Bool) -> ModelJobStatus {
        let problem = missing(spec, keySaved)
        return ModelJobStatus(level: problem == nil ? .ready : .needs, choice: choice, place: place(spec), problem: problem)
    }

    /// The jobs whose key is this Keychain account: which jobs a provider does now.
    public func jobs(using account: String) -> [ModelJob] {
        func of(_ spec: String) -> String? {
            if let server = ModelServer(rawValue: ModelSetup.split(spec).vendor) { return setup.keyAccount(for: server) }
            return ModelSetup.keyAccount(spec: spec)
        }
        return ModelJob.allCases.filter { job in
            switch job {
            case .listening:
                return !listensHere && of(setup.cloudListening.isEmpty ? ModelSetup.openAIListening : setup.cloudListening) == account
            case .live: return of(live) == account
            case .longJobs:
                guard ModelSetup.split(live).vendor == ModelServer.live.rawValue else { return false }
                return setup.longJobs == .server ? setup.keyAccount(for: .longJobs) == account
                    : setup.longJobs == .planner && of(BrainLaunch.spec(provider: provider, model: model)) == account
            case .planner: return of(BrainLaunch.spec(provider: provider, model: model)) == account
            case .clickFinder: return of(setup.clickFinder) == account
            case .safety: return !setup.safety.isEmpty && of(setup.safety) == account
            case .speaking: return speaks && speaksInCloud && account == "OPENAI_API_KEY"
            }
        }
    }

    static func name(_ model: String) -> String { model.isEmpty || model == ModelSetup.auto ? "Whatever it serves" : model }

    /// `keySaved`: is a key saved under this Keychain account?
    public func status(_ job: ModelJob, keySaved: (String) -> Bool) -> ModelJobStatus {
        let off = ModelJobStatus(level: .off, choice: "Off", place: "", problem: nil)
        switch job {
        case .listening:
            if let m = LocalSpeechModel.named(speechModel) {
                return ModelJobStatus(level: .ready, choice: m.name, place: "On this Mac", problem: nil)
            }
            if whisperServer { return status("whisper-local:\(setup.whisperModel)", choice: "Whisper server", keySaved) }
            let spec = setup.cloudListening.isEmpty ? ModelSetup.openAIListening : setup.cloudListening
            return status(spec, choice: ModelSetup.split(spec).model, keySaved)
        case .live:
            var s = status(live, choice: Self.name(ModelSetup.split(live).model), keySaved)
            if s.problem == nil, ModelSetup.split(live).vendor == ModelServer.live.rawValue, setup.hears != .audio, !listensHere {
                s.level = .needs
                s.problem = "Pick a model on this Mac in Listening, or let this one hear your voice itself."
            } else if s.problem == nil, liveNeedsVoiceConsent {
                s.level = .needs
                s.problem = "Listening keeps your voice on this Mac. Allow Live to send it, or use a model you host."
            }
            return s
        case .longJobs:
            guard ModelSetup.split(live).vendor == ModelServer.live.rawValue else {
                return ModelJobStatus(level: .off, choice: "Not used", place: "Only with Live on your own server", problem: nil)
            }
            switch setup.longJobs {
            case .off: return off
            case .server: return status("local-planner:\(setup.longJobsModel)", choice: Self.name(setup.longJobsModel), keySaved)
            case .planner:
                let vendor = BrainLaunch.provider(named: provider).vendor
                guard ModelSetup.plannerServer(vendor: vendor) != nil else {
                    return ModelJobStatus(level: .needs, choice: "Same as Planner", place: "",
                                          problem: "Your Planner is a cloud model. Long jobs need a server you run.")
                }
                return status("\(vendor):\(model)", choice: "Same as Planner", keySaved)
            }
        case .planner:
            let p = BrainLaunch.provider(named: provider)
            if p.scripted { return ModelJobStatus(level: .needs, choice: "Demo", place: "On this Mac", problem: "The Demo never clicks or types. Pick a real model.") }
            if p.name == ChatGPTPlan.providerName {
                return ModelJobStatus(level: .ready, choice: "ChatGPT plan", place: "OpenAI", problem: nil)
            }
            return status(BrainLaunch.spec(provider: provider, model: model), choice: Self.name(model.isEmpty ? p.defaultModel : model), keySaved)
        case .clickFinder:
            guard !setup.clickFinder.isEmpty else { return off }
            return status(setup.clickFinder, choice: Self.name(ModelSetup.split(setup.clickFinder).model), keySaved)
        case .safety:
            switch ModelSetup.split(setup.safety).vendor {
            case "": return ModelJobStatus(level: .ready, choice: "Automatic", place: keySaved("OPENAI_API_KEY") ? "OpenAI, or this Mac" : "On this Mac", problem: nil)
            case "local", "heuristic", "none": return ModelJobStatus(level: .ready, choice: "Built-in rules", place: "On this Mac", problem: nil)
            default: return status(setup.safety, choice: ModelSetup.split(setup.safety).model, keySaved)
            }
        case .speaking:
            guard speaks else { return off }
            if speaksInCloud { return status("openai:", choice: "OpenAI voice", keySaved) }
            return ModelJobStatus(level: .ready, choice: "Mac voice", place: "On this Mac", problem: nil)
        }
    }
}

/// "Check" on a server card: one GET of its model list. No screenshot, no
/// prompt, no audio.
public enum ServerCheck {
    public enum Result: Equatable, Sendable {
        case models([String])
        case refused
        case notFound(Int)
        case unreachable

        public var message: String {
            switch self {
            case .models(let ids) where ids.isEmpty: return "It answers, but lists no models."
            case .models(let ids): return ids.count == 1 ? "Working. It serves \(ids[0])." : "Working. It serves \(ids.count) models."
            case .refused: return "It wants a key, or refused this one."
            case .notFound(let code): return "Something answers there, but not a model server (HTTP \(code)). Check the address ends in /v1."
            case .unreachable: return "Nothing answers there. Is the server running, and the SSH tunnel open?"
            }
        }
        public var ok: Bool { if case .models(let ids) = self { return !ids.isEmpty } else { return false } }
        public var ids: [String] { if case .models(let ids) = self { return ids } else { return [] } }
    }

    public static func request(url: String, key: String?) -> URLRequest? {
        let base = ModelServer.normalized(url)
        guard KeyCheck.brainAllows(baseURL: base), let u = URL(string: base + "/models") else { return nil }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        r.httpMethod = "GET"
        if let key, !key.isEmpty { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return r
    }

    /// nil status: no answer at all.
    public static func result(status: Int?, body: Data?) -> Result {
        guard let status else { return .unreachable }
        switch status {
        case 200..<300:
            guard let body, let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let rows = o["data"] as? [[String: Any]] else { return .notFound(status) }
            return .models(rows.compactMap { $0["id"] as? String })
        case 401, 403: return .refused
        default: return .notFound(status)
        }
    }
}
