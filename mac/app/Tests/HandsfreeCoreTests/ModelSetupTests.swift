import Foundation
import Testing
@testable import HandsfreeCore

@Suite struct ModelSetupTests {
    /// Two models on two tunnels, everything local.
    static let config = """
        # my servers
        decider = "local"
        grounder = "minicpm:echo-vision-1"
        stt = "parakeet:v3"
        stt_language = "en"
        live_provider = "local-omni:auto"
        live_planner = "auto"
        live_planner_steps = 20
        local_omni_hears = "stt"

        [base_urls]
        local-omni = "http://127.0.0.1:8102/v1"
        local-planner = "http://127.0.0.1:8103/v1"
        """

    func choices(_ setup: ModelSetup = ModelSetup(), provider: String = "My server", model: String = "auto",
                 live: String = "local-omni:auto", speech: String = "parakeet:v3", whisper: Bool = false) -> ModelChoices {
        ModelChoices(provider: provider, model: model, live: live, speechModel: speech, whisperServer: whisper,
                     speaks: false, setup: setup)
    }

    @Test func addressesAreWrittenTheWayTheEngineTakesThem() {
        #expect(ModelServer.normalized(" 127.0.0.1:8102 ") == "http://127.0.0.1:8102/v1")
        #expect(ModelServer.normalized("http://localhost:8000/v1/") == "http://127.0.0.1:8000/v1")
        #expect(ModelServer.normalized("https://gpu.example.com/api") == "https://gpu.example.com/api")
        #expect(ModelServer.normalized("  ") == "")
    }

    @Test func anAddressTheEngineWouldRefuseSaysWhy() {
        #expect(ModelServer.live.problem(with: "127.0.0.1:8080") == nil)
        #expect(ModelServer.live.problem(with: "https://gpu.example.com/v1") == nil)
        #expect(ModelServer.live.problem(with: "http://192.168.1.20:8080")?.contains("SSH tunnel") == true)
        #expect(ModelServer.live.problem(with: "https://me:secret@gpu.example.com") != nil)
        #expect(ModelServer.live.problem(with: "") == nil)  // its default
        #expect(ModelServer.longJobs.problem(with: "") != nil)  // it has none
        #expect(ModelServer.whisper.problem(with: "https://gpu.example.com/v1") != nil)  // not until the user allows it
        #expect(ModelServer.whisper.problem(with: "localhost:8178") == nil)
    }

    @Test func aHandWrittenConfigShowsUpInSettings() throws {
        let got = try #require(ModelSetup.importing(configText: Self.config))
        #expect(got.live == "local-omni:auto" && got.speechModel == "parakeet:v3" && got.language == "en")
        #expect(got.setup.url(.live) == "http://127.0.0.1:8102/v1")
        #expect(got.setup.clickFinder == "minicpm:echo-vision-1" && got.setup.safety == "local")
        #expect(got.setup.longJobsSteps == 20 && got.setup.hears == .text)
        // The larger model becomes the planner too, instead of a cloud default.
        #expect(got.provider == "My server" && got.model == "auto" && got.setup.longJobs == .planner)
        #expect(got.setup.url(.own) == "http://127.0.0.1:8103/v1")
        #expect(ModelSetup.importing(configText: "names = [\"A\"]") == nil)
        #expect(ModelSetup.importing(configText: nil) == nil)
    }

    @Test func aPlannerNamedInTheConfigIsKept() throws {
        let got = try #require(ModelSetup.importing(configText: "provider = \"openai:gpt-6-luna\"\n" + Self.config))
        #expect(got.provider == "OpenAI" && got.model == "gpt-6-luna" && got.setup.longJobs == .server)
    }

    @Test func whatFreefallHadPickedWins() throws {
        let old = ModelSetup.Previous(provider: "Local", model: "model-b", live: "local-omni:qwen", speechModel: "whisper:small")
        let got = try #require(ModelSetup.importing(configText: Self.config, previous: old))
        #expect(got.provider == "Local" && got.model == "model-b" && got.live == "local-omni:qwen" && got.speechModel == "whisper:small")
        #expect(got.setup.longJobs == .server)  // stays on its own server, not on the planner's
        #expect(ModelSetup.importing(configText: nil, previous: old)?.provider == "Local")
        #expect(ModelSetup.importing(configText: nil, previous: .init(provider: "Demo")) == nil)
    }

    @Test func theEngineGetsEveryChoice() throws {
        let setup = try #require(ModelSetup.importing(configText: Self.config)).setup
        let env = setup.environment(plannerSpec: "openai-compatible:auto")
        #expect(env["HANDSFREE_PROVIDER"] == "openai-compatible:auto")
        #expect(env["HANDSFREE_LOCAL_OMNI_BASE_URL"] == "http://127.0.0.1:8102/v1")
        #expect(env["HANDSFREE_LIVE_PLANNER"] == "auto")
        #expect(env["HANDSFREE_LOCAL_PLANNER_BASE_URL"] == "http://127.0.0.1:8103/v1")
        #expect(env["HANDSFREE_GROUNDER"] == "minicpm:echo-vision-1" && env["HANDSFREE_DECIDER"] == "local")
        #expect(env["HANDSFREE_LIVE_PLANNER_STEPS"] == "20" && env["HANDSFREE_LOCAL_OMNI_HEARS"] == "stt")
        #expect(env["HANDSFREE_LIVE_CLOUD_VOICE"] == "0" && env["HANDSFREE_STT"] == nil)
    }

    @Test func offIsSaidOutLoudSoTheConfigFileCannotTurnItBackOn() {
        var s = ModelSetup()
        s.clickFinder = ""
        let env = s.environment(plannerSpec: "openai:gpt-6-luna")
        #expect(env["HANDSFREE_GROUNDER"] == "" && env["HANDSFREE_LIVE_PLANNER"] == "")
        #expect(env["HANDSFREE_DECIDER"] == nil)  // automatic: the engine decides
        s.longJobs = .planner  // the scripted Demo and the ChatGPT plan cannot take them
        #expect(s.environment(plannerSpec: "fake:demo")["HANDSFREE_LIVE_PLANNER"] == "")
        #expect(s.environment(plannerSpec: "chatgpt:default")["HANDSFREE_LIVE_PLANNER"] == "")
    }

    @Test func savedSettingsSurviveOlderAndNewerVersions() throws {
        let s = try JSONDecoder().decode(ModelSetup.self, from: Data(#"{"safety":"local","longJobs":"someday","later":1}"#.utf8))
        #expect(s.safety == "local" && s.longJobs == .off && s.longJobsSteps == 0)
        #expect(try JSONDecoder().decode(ModelSetup.self, from: JSONEncoder().encode(s)) == s)
    }

    @Test func onlyTheKeysInUseAreRead() {
        var s = ModelSetup()
        s.clickFinder = ""
        #expect(s.keyAccounts(plannerVendor: "openai", live: "gemini-live:gemini-live-1").isEmpty)
        s.clickFinder = ModelSetup.googleClicks
        s.longJobs = .planner
        #expect(s.keyAccounts(plannerVendor: "openai-compatible", live: "local-omni:auto")
            == ["OPENAI_COMPATIBLE_API_KEY", "LOCAL_OMNI_API_KEY", "GEMINI_API_KEY"])
        let keys = s.engineKeys(["OPENAI_COMPATIBLE_API_KEY": "k"], plannerVendor: "openai-compatible")
        #expect(keys["LOCAL_PLANNER_API_KEY"] == "k")
        // A company as the Planner takes long jobs with its own key.
        #expect(s.engineKeys(["OPENAI_API_KEY": "k"], plannerVendor: "openai") == ["OPENAI_API_KEY": "k", "LOCAL_PLANNER_API_KEY": "k"])
    }

    @Test func everyJobSaysWhatIsMissing() {
        let none: (String) -> Bool = { _ in false }
        var s = ModelSetup()
        s.clickFinder = ""
        var c = choices(s)
        for job in ModelJob.allCases { #expect(c.status(job, keySaved: none).level != .needs, "\(job)") }
        c.provider = "OpenAI"
        c.model = "gpt-6-luna"
        #expect(c.status(.planner, keySaved: none).problem == "Add your OpenAI key.")
        #expect(c.status(.planner, keySaved: { $0 == "OPENAI_API_KEY" }).level == .ready)
        c.setup.longJobs = .planner
        #expect(c.status(.longJobs, keySaved: none).problem == "Add your OpenAI key.")
        #expect(c.status(.longJobs, keySaved: { _ in true }).level == .ready)
        c.setup.longJobs = .server
        #expect(c.status(.longJobs, keySaved: none).problem == "Enter the server's address.")
        // With Google's or OpenAI's Live, long jobs are the Planner's unless another is picked.
        c.live = "gemini-live:gemini-live-1"
        c.setup.longJobs = .off
        #expect(c.status(.longJobs, keySaved: { _ in true }).choice == "Same as Planner")
        c.provider = "Demo"
        #expect(c.status(.planner, keySaved: none).level == .needs)
    }

    @Test func liveAndListeningAreCheckedTogether() {
        let all: (String) -> Bool = { _ in true }
        var c = choices(live: "gemini-live:gemini-live-1")
        #expect(c.liveNeedsVoiceConsent && c.status(.live, keySaved: all).level == .needs)
        c.setup.liveCloudVoice = true
        #expect(!c.liveNeedsVoiceConsent && c.status(.live, keySaved: all).level == .ready)
        c = choices(speech: "")  // Live reads a transcript, but nothing on this Mac makes one
        #expect(c.status(.live, keySaved: all).problem?.contains("Listening") == true)
        c.setup.hears = .audio
        #expect(c.status(.live, keySaved: all).level == .ready)
    }

    @Test func aPresetLeavesNothingMissingButItsKey() {
        for preset in ModelPreset.allCases {
            let v = preset.values(keeping: ModelSetup())
            let c = ModelChoices(provider: v.provider, model: BrainLaunch.provider(named: v.provider).defaultModel, live: v.live,
                                 speechModel: v.speechModel, whisperServer: false, speaks: false, setup: v.setup)
            for job in ModelJob.allCases {
                #expect(c.status(job, keySaved: { _ in true }).level != .needs, "\(preset) \(job)")
            }
            #expect(BrainLaunch.providers.contains { $0.name == v.provider })
            #expect(LiveProviders.forApp(v.live) == v.live)
        }
        // "My own servers" names no company.
        let own = ModelPreset.ownServers.values(keeping: ModelSetup())
        #expect(own.setup.liveHelpers(plannerSpec: "openai-compatible:auto").allSatisfy { Disclosure.recipient(spec: $0) == nil })
        #expect(own.setup.safety == "local")
    }

    @Test func aServerOffThisMacIsNamed() {
        #expect(Disclosure.recipient(spec: "local-omni:x", baseURL: { _ in "https://gpu.example.com/v1" }) == "the Live server at gpu.example.com")
        #expect(Disclosure.recipient(spec: "local-planner:x", baseURL: { _ in "http://127.0.0.1:8103/v1" }) == nil)
        #expect(Disclosure.recipient(spec: "minicpm:x") == nil)
    }

    @Test func checkingAServerReadsItsModels() {
        let body = Data(#"{"data":[{"id":"model-a"},{"id":"model-b"}]}"#.utf8)
        #expect(ServerCheck.result(status: 200, body: body) == .models(["model-a", "model-b"]))
        #expect(ServerCheck.result(status: 200, body: Data("<html>".utf8)) == .notFound(200))
        #expect(ServerCheck.result(status: 401, body: nil) == .refused)
        #expect(ServerCheck.result(status: nil, body: nil) == .unreachable)
        let r = ServerCheck.request(url: "127.0.0.1:8102", key: "k")
        #expect(r?.url?.absoluteString == "http://127.0.0.1:8102/v1/models" && r?.httpMethod == "GET")
        #expect(r?.value(forHTTPHeaderField: "Authorization") == "Bearer k")
        #expect(ServerCheck.request(url: "http://192.168.1.20:8080", key: "k") == nil)  // never a key in the clear
    }

    // MARK: Providers the user added

    static let groq = CustomProvider(id: "g1", name: "Groq", url: "https://api.groq.com/openai/v1")

    @Test func anAddedProviderServesAnyJob() {
        var s = ModelSetup()
        s.clickFinder = ""
        s.setURL("127.0.0.1:8102", for: .live)
        s.providers = [Self.groq]
        s.links = ["openai-compatible": "g1", "local-planner": "g1"]
        s.longJobs = .server
        s.longJobsModel = "big"
        let env = s.environment(plannerSpec: "openai-compatible:fast")
        #expect(env["HANDSFREE_OPENAI_COMPATIBLE_BASE_URL"] == Self.groq.url && env["HANDSFREE_LOCAL_PLANNER_BASE_URL"] == Self.groq.url)
        #expect(env["HANDSFREE_LOCAL_OMNI_BASE_URL"] == "http://127.0.0.1:8102/v1")  // Live keeps its own
        // Its key goes to the slots that use it, never to Live's server.
        #expect(s.keyAccounts(plannerVendor: "openai-compatible", live: "local-omni:auto") == [Self.groq.keyAccount, "LOCAL_OMNI_API_KEY"])
        let keys = s.engineKeys([Self.groq.keyAccount: "k", "LOCAL_OMNI_API_KEY": "l"], plannerVendor: "openai-compatible")
        #expect(keys == ["OPENAI_COMPATIBLE_API_KEY": "k", "LOCAL_PLANNER_API_KEY": "k", "LOCAL_OMNI_API_KEY": "l"])
    }

    @Test func aKeyForOneAddressNeverGoesToAnother() {
        var s = ModelSetup()
        s.providers = [Self.groq]
        s.links = ["openai-compatible": "g1"]
        // No key saved for Groq: the old server's key stays home.
        #expect(s.engineKeys(["OPENAI_COMPATIBLE_API_KEY": "old"], plannerVendor: "openai-compatible").isEmpty)
    }

    @Test func removingAProviderFreesItsJobs() {
        var s = ModelSetup()
        s.providers = [Self.groq]
        s.links = ["local-omni": "g1"]
        s.removeProvider("g1")
        #expect(s.providers.isEmpty && s.links.isEmpty && s.url(.live) == ModelServer.live.defaultURL)
    }

    @Test func aServiceNeedsAModelPickedAndAServerDoesNot() {
        var s = ModelSetup()
        s.clickFinder = ""
        s.providers = [Self.groq, CustomProvider(id: "b", name: "Box", url: "http://127.0.0.1:8103/v1")]
        s.links = ["openai-compatible": "g1"]
        var c = choices(s)
        #expect(c.status(.planner, keySaved: { _ in true }).problem == "Pick one of Groq's models.")
        c.model = "llama"
        #expect(c.status(.planner, keySaved: { _ in true }).level == .ready && c.status(.planner, keySaved: { _ in true }).place == "Groq")
        c.model = "auto"
        c.setup.links = ["openai-compatible": "b"]
        #expect(c.status(.planner, keySaved: { _ in true }).level == .ready)
        // Live through a service sends the voice off this Mac when it takes audio: asked first.
        c.setup.links = ["local-omni": "g1"]
        #expect(!c.liveIsLocal && c.liveNeedsVoiceConsent)
    }

    @Test func aProviderSaysWhichJobsItDoes() {
        var s = ModelSetup()
        s.clickFinder = ""
        s.providers = [Self.groq]
        s.links = ["openai-compatible": "g1"]
        s.longJobs = .planner
        var c = choices(s)
        #expect(c.jobs(using: Self.groq.keyAccount) == [.longJobs, .planner, .meetings])
        #expect(c.jobs(using: "OPENAI_API_KEY").isEmpty)
        c.provider = "OpenAI"
        c.live = "gemini-live:gemini-live-1"
        #expect(c.jobs(using: "OPENAI_API_KEY") == [.longJobs, .planner, .meetings] && c.jobs(using: "GEMINI_API_KEY") == [.live])
    }

    @Test func aCustomAddressReplacesACompanysAddress() throws {
        var s = ModelSetup()
        s.setAddress(" https://gate.example.com/openai/ ", vendor: "openai")
        #expect(s.environment(plannerSpec: "openai:x")["HANDSFREE_OPENAI_BASE_URL"] == "https://gate.example.com/openai")
        #expect(Disclosure.customServer(provider: "OpenAI", address: s.customURL("openai")) == "the OpenAI server at gate.example.com")
        s.setAddress("", vendor: "openai")
        #expect(s.customURL("openai") == nil && Disclosure.customServer(provider: "OpenAI", address: nil) == nil)
        s.providers = [Self.groq]
        #expect(try JSONDecoder().decode(ModelSetup.self, from: JSONEncoder().encode(s)) == s)
        for t in CustomProvider.templates { #expect(ModelServer.own.problem(with: t.url) == nil) }
    }

    /// A job is not cut off: 30 was saved for everyone, so it is not read as a choice.
    @Test func longJobsHaveNoLimitUntilOneIsPicked() throws {
        let old = try JSONDecoder().decode(ModelSetup.self, from: Data(#"{"longJobsSteps":30}"#.utf8))
        #expect(old.longJobsSteps == 0 && old.environment(plannerSpec: "x:y")["HANDSFREE_LIVE_PLANNER_STEPS"] == "0")
        var picked = ModelSetup()
        picked.longJobsSteps = 50
        #expect(try JSONDecoder().decode(ModelSetup.self, from: JSONEncoder().encode(picked)).longJobsSteps == 50)
    }
}
