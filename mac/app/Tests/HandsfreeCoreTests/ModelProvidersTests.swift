import Foundation
import Testing
@testable import HandsfreeCore

/// Settings > Models: pick a provider, then one of its models.
@Suite struct ModelProvidersTests {
    static let groq = CustomProvider(id: "g1", name: "Groq", url: "https://api.groq.com/openai/v1")
    static let box = CustomProvider(id: "b1", name: "Box", url: "http://127.0.0.1:8103/v1")
    static let picked: [ModelJob] = [.live, .longJobs, .planner, .clickFinder, .meetings]
    let none: (String) -> Bool = { _ in false }
    let all: (String) -> Bool = { _ in true }

    func choices(_ change: (inout ModelChoices) -> Void = { _ in }) -> ModelChoices {
        var c = ModelChoices(provider: "OpenRouter", model: "anthropic/claude-haiku-5.5", live: "gemini-live:gemini-live-1", speechModel: "",
                             whisperServer: false, speaks: false, setup: ModelSetup())
        c.setup.providers = [Self.groq, Self.box]
        change(&c)
        return c
    }

    func env(_ c: ModelChoices) -> [String: String] {
        c.setup.environment(plannerSpec: BrainLaunch.spec(provider: c.provider, model: c.model), live: c.live)
    }

    @Test func everyListedProviderCanBePickedForEveryJob() {
        for live in ["gemini-live:gemini-live-1", "local-omni:auto"] {
            for job in Self.picked {
                let start = choices { $0.live = live }
                let options = start.options(job)
                #expect(Set(options.map(\.id)).count == options.count, "\(job) lists one twice")
                #expect(options.contains { $0.id == start.providerID(job) }, "\(job) does not list what it uses")
                for o in options {
                    var c = start
                    c.choose(job, provider: o.id)
                    #expect(c.providerID(job) == o.id, "\(job) \(o.id)")
                    for other in Self.picked where other != job && !(job == .live && other == .longJobs) {
                        #expect(c.providerID(other) == start.providerID(other), "\(job) changed \(other)")
                    }
                    #expect(LiveProviders.forApp(c.live) == c.live)
                    c.setModel(job, "some-model")
                    #expect(c.providerID(job) == o.id, "a model moved \(job) off \(o.id)")
                    let separate = ![ModelChoices.off, ModelChoices.samePlanner].contains(o.id)
                    #expect(c.modelName(job) == (separate ? "some-model" : ""), "\(job) \(o.id)")
                }
            }
        }
    }

    @Test func anAddedProviderIsOfferedEverywhereAndARealtimeOneOnlyForLive() {
        var c = choices()
        for job in Self.picked { #expect(c.options(job).contains { $0.name == "Groq" }) }
        c.setup.providers[0].realtime = true
        #expect(Self.picked.filter { j in c.options(j).contains { $0.name == "Groq" } } == [.live])
        c.choose(.live, provider: "g1")
        #expect(c.live == "local-realtime:" && env(c)["HANDSFREE_LOCAL_REALTIME_BASE_URL"] == Self.groq.url)
        #expect(!c.mayLeaveModelOpen(.live) && c.status(.live, keySaved: all).level == .needs)
        c.setModel(.live, "qwen-omni")
        #expect(c.live == "local-realtime:qwen-omni" && c.status(.live, keySaved: all).level == .ready)
    }

    @Test func aCompanyTakesLiveAndLongJobsAtItsOwnAddressWithItsOwnKey() {
        var c = choices()
        c.choose(.live, provider: "openrouter")
        c.choose(.longJobs, provider: "anthropic")
        c.setModel(.longJobs, "claude-big")
        let e = env(c)
        #expect(e["HANDSFREE_LOCAL_OMNI_BASE_URL"] == "https://openrouter.ai/api/v1")
        #expect(e["HANDSFREE_LOCAL_PLANNER_BASE_URL"] == "https://api.anthropic.com/v1" && e["HANDSFREE_LIVE_PLANNER"] == "claude-big")
        #expect(c.status(.live, keySaved: none).problem == "Add your OpenRouter key.")
        #expect(c.status(.longJobs, keySaved: { $0 == "ANTHROPIC_API_KEY" }).place == "Anthropic")
        let accounts = c.setup.keyAccounts(plannerVendor: "openrouter", live: c.live)
        #expect(accounts.contains("OPENROUTER_API_KEY") && accounts.contains("ANTHROPIC_API_KEY"))
        let keys = c.setup.engineKeys(["OPENROUTER_API_KEY": "o", "ANTHROPIC_API_KEY": "a"], plannerVendor: "openrouter")
        #expect(keys["LOCAL_OMNI_API_KEY"] == "o" && keys["LOCAL_PLANNER_API_KEY"] == "a")
        // The disclosure names the company, not "a server".
        let at: (String) -> String? = { c.setup.customURL($0) }
        #expect(Disclosure.recipient(spec: "local-omni:google/gemini-x", baseURL: at) == "OpenRouter (Google model)")
        #expect(Disclosure.recipient(spec: "local-planner:claude-big", baseURL: at) == "Anthropic")
        #expect(c.liveNeedsVoiceConsent == false && !c.liveIsLocal)
    }

    @Test func aCustomAddressIsUsedForThoseJobsToo() {
        var c = choices { $0.setup.setAddress("https://gate.example.com/v1", vendor: "openrouter") }
        c.choose(.live, provider: "openrouter")
        #expect(env(c)["HANDSFREE_LOCAL_OMNI_BASE_URL"] == "https://gate.example.com/v1")
        #expect(Disclosure.recipient(spec: c.live, baseURL: { c.setup.customURL($0) }) == "the Live server at gate.example.com")
    }

    @Test func longJobsOnTheSameModelAsACloudPlanner() {
        var c = choices { $0.live = "local-omni:auto" }
        c.choose(.longJobs, provider: ModelChoices.samePlanner)
        #expect(env(c)["HANDSFREE_LIVE_PLANNER"] == "anthropic/claude-haiku-5.5")
        #expect(env(c)["HANDSFREE_LOCAL_PLANNER_BASE_URL"] == "https://openrouter.ai/api/v1")
        #expect(c.setup.engineKeys(["OPENROUTER_API_KEY": "o"], plannerVendor: "openrouter")["LOCAL_PLANNER_API_KEY"] == "o")
        #expect(c.setup.liveHelpers(plannerSpec: "openrouter:x").contains("openrouter:x"))
        // Google's Live hands them to the Planner itself: nothing separate is named.
        c.live = "gemini-live:gemini-live-1"
        #expect(env(c)["HANDSFREE_LIVE_PLANNER"] == "")
        c.choose(.longJobs, provider: "g1")
        c.setModel(.longJobs, "big")
        #expect(env(c)["HANDSFREE_LIVE_PLANNER"] == "big" && env(c)["HANDSFREE_LOCAL_PLANNER_BASE_URL"] == Self.groq.url)
        c.provider = "ChatGPT plan"
        c.live = "local-omni:auto"
        c.choose(.longJobs, provider: ModelChoices.samePlanner)
        #expect(c.status(.longJobs, keySaved: all).level == .needs)
    }

    @Test func theModelDecidesHowGoogleIsAsked() {
        var c = choices()
        c.setModel(.live, "gemini-live-duplex-1")
        #expect(c.live == "gemini-duplex:gemini-live-duplex-1" && c.providerID(.live) == "gemini")
        c.setModel(.live, "gemini-4-live")
        #expect(c.live == "gemini-live:gemini-4-live")
        #expect(c.setup.clickFinder == ModelSetup.googleClicks && c.providerID(.clickFinder) == "gemini")
        c.setModel(.clickFinder, "gemini-9-flash")
        #expect(c.setup.clickFinder == "gemini:gemini-9-flash" && c.providerID(.clickFinder) == "gemini")
        c.setModel(.clickFinder, "gemini-9-computer-use")
        #expect(c.setup.clickFinder == "gemini-computer-use:gemini-9-computer-use")
    }

    @Test func pickingWhatIsInUseChangesNothing() {
        for job in Self.picked {
            let c = choices { $0.setup.longJobs = .server; $0.setup.links = ["local-planner": "b1"]; $0.setup.longJobsModel = "m" }
            var d = c
            d.choose(job, provider: c.providerID(job))
            #expect(c == d, "\(job)")
        }
    }

    @Test func meetingsHaveAModelOfTheirOwnOrThePlanners() {
        var c = choices()
        #expect(c.status(.meetings, keySaved: all).choice == "Same as Planner" && env(c)["HANDSFREE_MEETING_MODEL"] == "")
        c.choose(.meetings, provider: "g1")
        c.setModel(.meetings, "vision")
        #expect(env(c)["HANDSFREE_MEETING_MODEL"] == "meetings:vision" && env(c)["HANDSFREE_MEETINGS_BASE_URL"] == Self.groq.url)
        #expect(c.setup.engineKeys([Self.groq.keyAccount: "k"], plannerVendor: "openrouter")["MEETINGS_API_KEY"] == "k")
        c.choose(.meetings, provider: "anthropic")
        #expect(c.setup.meetings.hasPrefix("anthropic:") && c.setup.links["meetings"] == nil)
        #expect(c.setup.keyAccounts(plannerVendor: "openrouter", live: c.live).contains("ANTHROPIC_API_KEY"))
    }

    // MARK: The settings from before

    @Test func addressesOfTheJobsBecomeProviders() throws {
        // Live and the Planner on one server, clicks on another, no provider added.
        var s = ModelSetup()
        s.setURL("127.0.0.1:8102", for: .live)
        s.setURL("127.0.0.1:8102", for: .own)
        s.setURL("127.0.0.1:8081", for: .clicks)
        s.clickFinder = "minicpm:echo-vision-1"
        s.longJobs = .planner
        var c = ModelChoices(provider: "My server", model: "qwen", live: "local-omni:auto", speechModel: "parakeet:v3",
                             whisperServer: false, speaks: false, setup: s)
        let (before, keysBefore) = (env(c), s.engineKeys(["LOCAL_OMNI_API_KEY": "l", "MINICPM_API_KEY": "m"], plannerVendor: "openai-compatible"))
        c.adoptServers(keySaved: { $0 == "LOCAL_OMNI_API_KEY" || $0 == "MINICPM_API_KEY" })
        #expect(c.setup.providers.map(\.name) == ["Server on port 8102", "Server on port 8081"])
        #expect(c.setup.links.count == 3 && c.setup.links["local-omni"] == c.setup.links["openai-compatible"])
        // The engine gets the same as before, and each key still goes to its own address.
        #expect(env(c) == before)
        let keys = c.setup.engineKeys(["LOCAL_OMNI_API_KEY": "l", "MINICPM_API_KEY": "m"], plannerVendor: "openai-compatible")
        #expect(keys["LOCAL_OMNI_API_KEY"] == keysBefore["LOCAL_OMNI_API_KEY"] && keys["MINICPM_API_KEY"] == "m")
        #expect(keys["OPENAI_COMPATIBLE_API_KEY"] == "l")  // the same server
        for job in Self.picked where job != .longJobs && job != .meetings { #expect(c.entry(job) != nil && c.status(job, keySaved: none).level == .ready) }
        // Once only, and it survives saving.
        let once = c
        c.adoptServers(keySaved: all)
        #expect(c == once)
        #expect(try JSONDecoder().decode(ModelSetup.self, from: JSONEncoder().encode(c.setup)) == c.setup)
    }

    @Test func twoKeysForOneAddressStayTwoProviders() {
        var c = choices {
            $0.setup.providers = []
            $0.setup.setURL("https://gpu.example.com/v1", for: .live)
            $0.setup.setURL("https://gpu.example.com/v1", for: .clicks)
        }
        c.adoptServers(keySaved: all)
        #expect(c.setup.providers.map(\.name) == ["gpu.example.com", "gpu.example.com (2)"])
        #expect(c.setup.providers.map(\.keyAccount) == ["LOCAL_OMNI_API_KEY", "MINICPM_API_KEY"])
        #expect(c.setup.links.isEmpty)  // neither job was using them
    }

    @Test func aServerOnlyTheConfigFileNamesIsFound() {
        var c = choices { $0.live = "local-omni:auto"; $0.setup.providers = [] }
        c.adoptServers(keySaved: none, address: { $0 == "local-omni" ? "http://127.0.0.1:9000/v1" : nil })
        #expect(c.entry(.live)?.url == "http://127.0.0.1:9000/v1")
        // Nothing of the user's to take over: nothing is made up.
        var fresh = choices { $0.setup.providers = [] }
        fresh.adoptServers(keySaved: none)
        #expect(fresh.setup.providers.isEmpty && fresh.setup.links.isEmpty)
    }

    @Test func providersSavedByTheLastVersionLoad() throws {
        let old = #"{"providers":[{"id":"g1","name":"Groq","url":"https://api.groq.com/openai/v1"}],"links":{"local-omni":"g1"}}"#
        let s = try JSONDecoder().decode(ModelSetup.self, from: Data(old.utf8))
        #expect(s.provider(for: "local-omni") == Self.groq && !s.adopted)
    }

    @Test func myOwnServersLeavesNoCompany() {
        var c = choices { $0.live = "local-omni:auto" }
        for job in [ModelJob.live, .longJobs, .clickFinder] { c.choose(job, provider: "openrouter") }
        let v = ModelPreset.ownServers.values(keeping: c.setup)
        #expect(v.setup.links == ["local-omni": "b1", "openai-compatible": "b1"] && v.setup.clickFinder == "")
    }

    @Test func removingAProviderLeavesItsJobsListed() {
        var c = choices()
        c.choose(.planner, provider: "g1")
        #expect(c.jobs(provider: "g1") == [.longJobs, .planner, .meetings])
        c.setup.removeProvider("g1")
        #expect(c.entry(.planner) == nil && c.options(.planner).contains { $0.id == c.providerID(.planner) && $0.name == "My server" })
    }

    @Test func aRemovedProviderIsMissedAndNeverReplacedByADefaultAddress() {
        for job in Self.picked {
            var c = choices { $0.setup.adopted = true; $0.speechModel = "parakeet:v3" }
            c.choose(job, provider: "b1")
            #expect(c.status(job, keySaved: all).problem != "Pick a provider.")
            c.setup.removeProvider("b1")
            #expect(c.status(job, keySaved: all).problem == "Pick a provider.", "\(job)")
        }
    }

    @Test func aRealtimeServerKeepsLiveAndLeavesTheRest() {
        var c = choices()
        c.choose(.live, provider: "b1")
        c.choose(.planner, provider: "b1")
        c.setRealtime("b1", true)
        #expect(c.jobs(provider: "b1") == [.live] && c.live == "local-realtime:")
        c.setRealtime("b1", false)
        #expect(c.live == "local-omni:auto" && c.providerID(.live) == "b1")
    }

    // MARK: The model list

    @Test func aModelListIsAskedForWithTheRightKeyInTheRightPlace() throws {
        let s = ModelSetup()
        func ask(_ id: String) throws -> URLRequest {
            let p = try #require(s.entry(id))
            return try #require(ModelCatalog.request(p, key: "k"))
        }
        #expect(try ask("openai").value(forHTTPHeaderField: "Authorization") == "Bearer k")
        #expect(try ask("anthropic").value(forHTTPHeaderField: "x-api-key") == "k")
        let google = try ask("gemini")
        #expect(google.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")
        #expect(google.value(forHTTPHeaderField: "x-goog-api-key") == "k")
        let router = try ask("openrouter")  // public: no key is sent
        #expect(router.url?.absoluteString == "https://openrouter.ai/api/v1/models")
        #expect(router.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(ModelCatalog.request(CustomProvider(name: "x", url: "http://192.168.1.20:8000/v1"), key: "k") == nil)
    }

    @Test func onlyModelsThatCanDoTheJobAreOffered() throws {
        let router = try #require(ModelCatalog.parse(Data(#"""
            {"data":[{"id":"a/sees","architecture":{"input_modalities":["text","image"]},"supported_parameters":["tools"]},
            {"id":"a/blind","architecture":{"input_modalities":["text"]},"supported_parameters":["tools"]},
            {"id":"a/no-tools","architecture":{"input_modalities":["image"]},"supported_parameters":[]}]}
            """#.utf8)))
        #expect(ModelCatalog.names(router, for: .live, provider: "openrouter") == ["a/sees"])
        #expect(ModelCatalog.names(router, for: .planner, provider: "openrouter") == ["a/no-tools", "a/sees"])
        let google = try #require(ModelCatalog.parse(Data(#"""
            {"models":[{"name":"models/flash","supportedGenerationMethods":["generateContent"]},
            {"name":"models/live","supportedGenerationMethods":["bidiGenerateContent"]},
            {"name":"models/text-embedding","supportedGenerationMethods":["embedContent"]}]}
            """#.utf8)))
        #expect(ModelCatalog.names(google, for: .live, provider: "gemini", suggested: ["gemini-live-1"]) == ["gemini-live-1", "live"])
        #expect(ModelCatalog.names(google, for: .planner, provider: "gemini") == ["flash"])
        let openAI = ["gpt-6-luna", "gpt-realtime-2.1", "whisper-1", "text-embedding-3-small"].map { ModelCatalog.Model($0) }
        #expect(ModelCatalog.names(openAI, for: .planner, provider: "openai") == ["gpt-6-luna"])
        #expect(ModelCatalog.names(openAI, for: .live, provider: "openai") == ["gpt-realtime-2.1"])
        #expect(ModelCatalog.names(openAI, for: .live, provider: "g1").count == 4)  // an added server is shown whole
        #expect(ModelCatalog.search(["a/Big-Model", "b/small"], "big mod") == ["a/Big-Model"])
        #expect(ModelCatalog.parse(Data("<html>".utf8)) == nil)
    }
}
