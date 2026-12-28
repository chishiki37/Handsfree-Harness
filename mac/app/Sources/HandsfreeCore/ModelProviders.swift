import Foundation

// One construct for every model job: pick a provider, then one of its models.
// How a pick is stored (a server slot, a Live spec, a link) stays in here, so
// the settings saved by earlier versions keep working.

/// An entry of a "Provider" menu.
public struct ProviderOption: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public init(_ id: String, _ name: String) {
        self.id = id
        self.name = name
    }
}

extension CustomProvider {
    /// The companies and apps Handsfree knows, by their engine name, when a
    /// job reaches them over Chat Completions like any added provider:
    /// (id, name, address, Keychain account).
    static let builtIn: [(id: String, name: String, url: String, account: String)] = [
        ("openrouter", "OpenRouter", "https://openrouter.ai/api/v1", "OPENROUTER_API_KEY"),
        ("openai", "OpenAI", "https://api.openai.com/v1", "OPENAI_API_KEY"),
        ("anthropic", "Anthropic", "https://api.anthropic.com/v1", "ANTHROPIC_API_KEY"),
        ("gemini", "Gemini", "https://generativelanguage.googleapis.com/v1beta/openai", "GEMINI_API_KEY"),
        ("deepseek", "DeepSeek", "https://api.deepseek.com", "DEEPSEEK_API_KEY"),
        ("ollama", "Ollama", "http://127.0.0.1:11434/v1", "OLLAMA_API_KEY"),
        ("lmstudio", "LM Studio", "http://127.0.0.1:1234/v1", "LMSTUDIO_API_KEY"),
    ]

    /// One of Handsfree's own entries, not one the user added.
    public var isBuiltIn: Bool { Self.builtIn.contains { $0.id == id } }

    /// Refuses to work without a key: the companies. An added one may need none.
    var needsKey: Bool { isBuiltIn && !isLocal && id != "ollama" && id != "lmstudio" }
}

extension ModelSetup {
    /// A provider by id: one the user added, else a built-in one at the
    /// address set for it under Providers.
    public func entry(_ id: String) -> CustomProvider? {
        if let p = providers.first(where: { $0.id == id }) { return p }
        guard let b = CustomProvider.builtIn.first(where: { $0.id == id }) else { return nil }
        var url = b.url
        if let own = urls[id], !own.isEmpty { url = id == "gemini" ? own + "/openai" : own }
        return CustomProvider(id: b.id, name: b.name, url: url, account: b.account)
    }
}

/// The jobs that take a provider and one of its models.
extension ModelJob {
    public var picksProvider: Bool { self == .live || self == .longJobs || self == .planner || self == .clickFinder || self == .meetings }
}

extension ModelChoices {
    /// Menu value of "nothing separate": the Click finder off, long jobs done by Live itself.
    public static let off = ""
    /// Menu value of long jobs on whatever the Planner uses.
    public static let samePlanner = "same-as-planner"

    /// Live talks to a chat model turn by turn (not Google's or OpenAI's realtime service).
    public var liveIsChat: Bool { ModelSetup.split(live).vendor == ModelServer.live.rawValue }

    // MARK: - The menu

    /// Every provider that can do this job, the user's own first.
    public func options(_ job: ModelJob) -> [ProviderOption] {
        func builtIn(_ ids: [String]) -> [ProviderOption] {
            ids.compactMap { id in setup.entry(id).map { ProviderOption(id, $0.name) } }
        }
        let added = setup.providers.filter { !$0.url.isEmpty && (job == .live || !$0.realtime) }.map { ProviderOption($0.id, $0.name) }
        var out: [ProviderOption]
        switch job {
        case .live:
            out = added + builtIn(["gemini", "openai", "openrouter", "anthropic", "ollama", "lmstudio"])
        case .longJobs:
            out = (liveIsChat ? [ProviderOption(Self.off, "Live itself")] : []) + [ProviderOption(Self.samePlanner, "Same as Planner")]
                + added + builtIn(["openrouter", "openai", "anthropic", "gemini", "ollama", "lmstudio"])
        case .planner:
            out = added + BrainLaunch.providers.filter { $0.name != BrainLaunch.ownServerName }
                .map { ProviderOption($0.vendor, $0.name == "Local" ? "Ollama" : $0.name) }
        case .clickFinder:
            out = [ProviderOption(Self.off, "Off")] + added
                + builtIn(["gemini", "openrouter", "openai", "anthropic", "ollama", "lmstudio"])
        case .meetings:
            out = [ProviderOption(Self.samePlanner, "Same as Planner")] + added
                + builtIn(["openrouter", "openai", "anthropic", "gemini", "ollama", "lmstudio"])
        default: return []
        }
        // What is in use is always listed, also after its provider was removed.
        let now = providerID(job)
        if !out.contains(where: { $0.id == now }) {
            out.append(ProviderOption(now, ModelServer(rawValue: now) == nil ? now : "My server"))
        }
        return out
    }

    // MARK: - What is picked

    /// The provider a job uses, as an id of `options`.
    public func providerID(_ job: ModelJob) -> String {
        func slot(_ s: ModelServer) -> String { setup.links[s.rawValue] ?? s.rawValue }
        switch job {
        case .live:
            let vendor = ModelSetup.split(live).vendor
            switch vendor {
            case ModelServer.live.rawValue: return slot(.live)
            case ModelServer.liveRealtime.rawValue: return slot(.liveRealtime)
            case "gemini", "gemini-live", "gemini-duplex": return "gemini"
            case "openai", "realtime", "openai-realtime": return "openai"
            default: return vendor
            }
        case .longJobs:
            switch setup.longJobs {
            case .server: return slot(.longJobs)
            case .planner: return Self.samePlanner
            case .off: return liveIsChat ? Self.off : Self.samePlanner
            }
        case .planner:
            let vendor = BrainLaunch.provider(named: provider).vendor
            return vendor == ModelServer.own.rawValue ? slot(.own) : vendor
        case .clickFinder:
            let vendor = ModelSetup.split(setup.clickFinder).vendor
            switch vendor {
            case ModelServer.clicks.rawValue: return slot(.clicks)
            case "gemini-computer-use", "google": return "gemini"
            case "claude": return "anthropic"
            default: return vendor
            }
        case .meetings:
            let vendor = ModelSetup.split(setup.meetings).vendor
            return vendor.isEmpty ? Self.samePlanner : vendor == ModelServer.meetings.rawValue ? slot(.meetings) : vendor
        default: return ""
        }
    }

    /// The provider behind a job; nil when it has none of its own (off, same
    /// as Planner, the ChatGPT plan, the Demo, an address no provider names).
    public func entry(_ job: ModelJob) -> CustomProvider? { setup.entry(providerID(job)) }

    /// A company that cannot be used, or asked for its models, until its key is saved.
    public func lacksKey(_ p: CustomProvider, keySaved: (String) -> Bool) -> Bool { p.needsKey && !keySaved(p.keyAccount) }

    /// The model a job uses at its provider; "" = whichever the server serves.
    public func modelName(_ job: ModelJob) -> String {
        let m: String
        switch job {
        case .live: m = ModelSetup.split(live).model
        case .longJobs: m = setup.longJobs == .server ? setup.longJobsModel : ""
        case .planner: m = model
        case .clickFinder: m = ModelSetup.split(setup.clickFinder).model
        case .meetings: m = ModelSetup.split(setup.meetings).model
        default: m = ""
        }
        return m == ModelSetup.auto ? "" : m
    }

    /// "Whichever it serves" makes sense: a server of the user's, which may
    /// serve one model. Not for a realtime server, which must be told.
    public func mayLeaveModelOpen(_ job: ModelJob) -> Bool {
        if ModelSetup.split(live).vendor == ModelServer.liveRealtime.rawValue, job == .live { return false }
        return entry(job)?.isLocal ?? true
    }

    // MARK: - Picking

    /// The model a job starts on at a provider.
    func firstModel(_ p: CustomProvider) -> String {
        guard p.needsKey, let known = BrainLaunch.providers.first(where: { $0.vendor == p.id }) else { return ModelSetup.auto }
        return ModelChoice.preselectedModel(provider: known.name)
    }

    /// Picks the provider for a job and a model to start with. Picking the
    /// one in use changes nothing.
    public mutating func choose(_ job: ModelJob, provider id: String) {
        guard id != providerID(job) else { return }
        let p = setup.entry(id)
        switch job {
        case .live:
            setup.links[ModelServer.live.rawValue] = nil
            setup.links[ModelServer.liveRealtime.rawValue] = nil
            if id == "gemini" {
                live = LiveProviders.appDefault
            } else if id == "openai" {
                live = LiveProviders.openAIDefault
            } else if let p {
                let slot: ModelServer = p.realtime ? .liveRealtime : .live
                setup.links[slot.rawValue] = id
                live = "\(slot.rawValue):\(p.realtime ? "" : firstModel(p))"
            }
        case .longJobs:
            setup.links[ModelServer.longJobs.rawValue] = nil
            setup.longJobsModel = ""
            if id == Self.off || id == Self.samePlanner {
                setup.longJobs = id == Self.off ? .off : .planner
            } else if let p {
                setup.links[ModelServer.longJobs.rawValue] = id
                setup.longJobs = .server
                let first = firstModel(p)
                setup.longJobsModel = first == ModelSetup.auto ? "" : first
            }
        case .planner:
            if let known = BrainLaunch.providers.first(where: { $0.vendor == id && $0.name != BrainLaunch.ownServerName }) {
                setup.links[ModelServer.own.rawValue] = nil
                provider = known.name
                model = ModelChoice.preselectedModel(provider: known.name)
            } else if p != nil {
                setup.links[ModelServer.own.rawValue] = id
                provider = BrainLaunch.ownServerName
                model = ModelSetup.auto
            }
        case .clickFinder:
            setup.links[ModelServer.clicks.rawValue] = nil
            if id == Self.off {
                setup.clickFinder = ""
            } else if id == "gemini" {
                setup.clickFinder = ModelSetup.googleClicks
            } else if let p, p.isBuiltIn {
                setup.clickFinder = "\(id):\(firstModel(p))"
            } else if p != nil {
                setup.links[ModelServer.clicks.rawValue] = id
                setup.clickFinder = "\(ModelServer.clicks.rawValue):\(ModelSetup.auto)"
            }
        case .meetings:
            setup.links[ModelServer.meetings.rawValue] = nil
            if id == Self.samePlanner {
                setup.meetings = ""
            } else if let p {
                if !p.isBuiltIn { setup.links[ModelServer.meetings.rawValue] = id }
                setup.meetings = "\(p.isBuiltIn ? id : ModelServer.meetings.rawValue):\(firstModel(p))"
            }
        default: break
        }
    }

    /// Picks one of the provider's models; "" = whichever the server serves.
    public mutating func setModel(_ job: ModelJob, _ raw: String) {
        let m = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let named = m.isEmpty ? ModelSetup.auto : m
        switch job {
        case .live:
            let vendor = ModelSetup.split(live).vendor
            switch providerID(.live) {
            case "gemini":
                if !m.isEmpty { live = "\(m.contains("duplex") ? "gemini-duplex" : "gemini-live"):\(m)" }
            case "openai":
                if !m.isEmpty { live = "openai-realtime:\(m)" }
            default: live = "\(vendor):\(vendor == ModelServer.liveRealtime.rawValue ? m : named)"
            }
        case .longJobs: setup.longJobsModel = m
        case .planner:
            model = m.isEmpty && ModelSetup.plannerServer(vendor: BrainLaunch.provider(named: provider).vendor) == nil
                ? ModelChoice.preselectedModel(provider: provider) : named
        case .clickFinder:
            let vendor = ModelSetup.split(setup.clickFinder).vendor
            if providerID(.clickFinder) == "gemini" {
                guard !m.isEmpty else { return }
                setup.clickFinder = "\(Self.pointsNatively(m) ? "gemini-computer-use" : "gemini"):\(m)"
            } else if !vendor.isEmpty {
                setup.clickFinder = "\(vendor):\(named)"
            }
        case .meetings:
            let vendor = ModelSetup.split(setup.meetings).vendor
            if !vendor.isEmpty { setup.meetings = "\(vendor):\(named)" }
        default: break
        }
    }

    /// Google's models that the engine asks through its computer-use tool.
    static func pointsNatively(_ model: String) -> Bool {
        model.contains("computer-use") || suggestedGoogleClicks.contains(model)
    }
    static let suggestedGoogleClicks = [ModelSetup.split(ModelSetup.googleClicks).model, "gemini-4-neon"]

    /// A provider that is spoken to another way keeps Live and leaves its
    /// other jobs: a realtime server does only Live.
    public mutating func setRealtime(_ id: String, _ on: Bool) {
        guard let i = setup.providers.firstIndex(where: { $0.id == id }), setup.providers[i].realtime != on else { return }
        let live = providerID(.live) == id
        setup.links = setup.links.filter { $0.value != id }
        setup.providers[i].realtime = on
        if live { choose(.live, provider: id) }
    }

    /// Names to offer before, or besides, the provider's own list.
    public func suggestedModels(_ job: ModelJob) -> [String] {
        let id = providerID(job)
        switch (job, id) {
        case (.live, "gemini"): return ["gemini-live-1", "gemini-4-live", "gemini-live-duplex-1"]
        case (.live, "openai"): return ["gpt-realtime-2.1", "gpt-realtime-2.1-mini"]
        case (.clickFinder, "gemini"): return Self.suggestedGoogleClicks
        default:
            guard let p = entry(job), p.needsKey, let known = BrainLaunch.providers.first(where: { $0.vendor == p.id }) else { return [] }
            var out = [ModelChoice.preselectedModel(provider: known.name)]
            if !out.contains(known.defaultModel) { out.append(known.defaultModel) }
            return out
        }
    }

    // MARK: - Settings from before every address was a provider

    /// Turns the addresses the jobs had of their own ("My server") into
    /// providers, once: the same address becomes one provider that all its
    /// jobs share. Keys stay where they are in the Keychain. `address`: what
    /// the engine's config file or environment names for a server.
    public mutating func adoptServers(keySaved: (String) -> Bool, address: (String) -> String? = { _ in nil }) {
        guard !setup.adopted else { return }
        setup.adopted = true
        for app in [ModelServer.ollama, .lmstudio] where setup.urls[app.rawValue] == nil {
            if let u = address(app.rawValue) { setup.setURL(u, for: app) }
        }
        adoptSlots(keySaved: keySaved, address: address)
    }

    /// The same for the slots a preset has just filled.
    public mutating func adoptSlots(keySaved: (String) -> Bool, address: (String) -> String? = { _ in nil }) {
        let plannerVendor = BrainLaunch.provider(named: provider).vendor
        for slot in [ModelServer.live, .own, .longJobs, .clicks, .liveRealtime] where setup.links[slot.rawValue] == nil {
            let inUse: Bool
            switch slot {
            case .own: inUse = plannerVendor == slot.rawValue
            case .longJobs: inUse = setup.longJobs == .server
            case .clicks: inUse = ModelSetup.split(setup.clickFinder).vendor == slot.rawValue
            default: inUse = ModelSetup.split(live).vendor == slot.rawValue
            }
            let own = setup.urls[slot.rawValue] ?? ""
            let url = ModelServer.normalized(!own.isEmpty ? own : inUse ? address(slot.rawValue) ?? slot.defaultURL : "")
            guard !url.isEmpty, let account = slot.keyAccount else { continue }
            setup.urls[slot.rawValue] = nil
            let id: String
            // One provider per address, unless both came with a key: they may differ.
            if let i = setup.providers.firstIndex(where: {
                $0.url == url && $0.realtime == (slot == .liveRealtime) && !(keySaved($0.keyAccount) && keySaved(account))
            }) {
                if keySaved(account) { setup.providers[i].account = account }
                id = setup.providers[i].id
            } else {
                let p = CustomProvider(name: freeName(CustomProvider.name(for: url)), url: url, account: account, realtime: slot == .liveRealtime)
                setup.providers.append(p)
                id = p.id
            }
            // Linked also when not in use now: turning the job on finds it again.
            if inUse { setup.links[slot.rawValue] = id }
        }
    }

    private func freeName(_ name: String) -> String {
        let taken = Set(setup.providers.map(\.name))
        guard taken.contains(name) else { return name }
        return (2...).lazy.map { "\(name) (\($0))" }.first { !taken.contains($0) } ?? name
    }

    /// The jobs a provider does now, by its id.
    public func jobs(provider id: String) -> [ModelJob] {
        let byKey = setup.entry(id).map { jobs(using: $0.keyAccount) } ?? []
        return ModelJob.allCases.filter { job in
            if job.picksProvider {
                if providerID(job) == Self.samePlanner { return providerID(.planner) == id }
                return providerID(job) == id
            }
            return byKey.contains(job)
        }
    }
}

extension CustomProvider {
    /// A name for an address nobody has named: "Server on port 8102", "gpu.example.com".
    public static func name(for url: String) -> String {
        guard let c = URLComponents(string: url), let host = c.host else { return "My server" }
        guard Disclosure.isLoopback(host: host) else { return host }
        return c.port.map { "Server on port \($0)" } ?? "My server"
    }
}
