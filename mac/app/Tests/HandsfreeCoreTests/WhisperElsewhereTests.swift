import Foundation
import Testing
@testable import HandsfreeCore

/// Listening on a Whisper server on another machine: only the one the user
/// allowed, only over https://, and never said to stay on this Mac.
struct WhisperElsewhereTests {
    let url = "https://gpu.example.net:8444/v1"
    let host = "gpu.example.net:8444"
    let name = "the Whisper server at gpu.example.net"
    let saved: (String) -> Bool = { _ in true }

    func choices(_ setup: ModelSetup, live: String = "local-omni:auto") -> ModelChoices {
        ModelChoices(provider: "My server", model: "auto", live: live, speechModel: "", whisperServer: true, speaks: false, setup: setup)
    }

    @Test func theServerIsNamedAsTheEngineNamesIt() {
        #expect(ModelServer.elsewhere(url) == host)
        #expect(ModelServer.elsewhere("https://GPU.example.com/v1") == "gpu.example.com:443")
        for here in ["http://127.0.0.1:8101/v1", "https://127.0.0.1:8444", "localhost:8178", "", "gpu:8444", "http://gpu:8444/v1",
                     "https://me:secret" + "@gpu:8444/v1"] {
            #expect(ModelServer.elsewhere(here) == nil, "\(here)")
        }
    }

    @Test func onlyTheAllowedAddressIsFine() {
        let w = ModelServer.whisper
        #expect(w.problem(with: url)?.contains("Allow it") == true)
        #expect(w.problem(with: url, allowed: host) == nil)
        #expect(w.problem(with: "https://gpu.example.net:9000/v1", allowed: host) != nil)  // the address changed
        #expect(w.problem(with: "http://gpu.example.net:8444/v1", allowed: host)?.contains("https://") == true)
        #expect(w.problem(with: "127.0.0.1:8101") == nil)  // a tunnel needs no leave
    }

    @Test func allowingItIsKeptAndSentAndTakenBack() throws {
        var s = ModelSetup()
        s.setURL(url, for: .whisper)
        #expect(choices(s).status(.listening, keySaved: saved).level == .needs)
        #expect(s.environment(plannerSpec: "x:y")["HANDSFREE_STT_REMOTE"] == "")
        s.allowWhisper(true, at: url)
        #expect(choices(s).status(.listening, keySaved: saved).level == .ready)
        #expect(choices(s).status(.listening, keySaved: saved).place == "Your server at gpu.example.net")
        #expect(choices(s).whisperElsewhere == host)
        let back = try JSONDecoder().decode(ModelSetup.self, from: JSONEncoder().encode(s))
        let env = back.environment(plannerSpec: "x:y")
        #expect(env["HANDSFREE_STT_REMOTE"] == host && env["HANDSFREE_WHISPER_LOCAL_BASE_URL"] == url)
        s.setURL("https://other.example.com/v1", for: .whisper)
        #expect(choices(s).status(.listening, keySaved: saved).level == .needs)
        s.allowWhisper(false, at: url)
        #expect(s.whisperAllowed.isEmpty)
        // Settings saved before this existed.
        #expect(try JSONDecoder().decode(ModelSetup.self, from: Data("{}".utf8)).whisperAllowed.isEmpty)
    }

    @Test func aProviderTheUserAddedCanListen() {
        var s = ModelSetup()
        s.setURL("http://127.0.0.1:8101/v1", for: .whisper)
        let gpu = CustomProvider(id: "gpu", name: "GPU box", url: url)
        let talk = CustomProvider(id: "rt", name: "Realtime", url: url, realtime: true)
        s.providers = [gpu, talk]
        #expect(s.whisperOptions.map(\.id) == ["", "gpu"])  // a realtime server takes no recordings
        s.pickWhisper(provider: "gpu")
        s.whisperModel = "whisper-large-v3-turbo"
        #expect(choices(s).status(.listening, keySaved: saved).problem?.contains("Allow it") == true)
        s.allowWhisper(true, at: s.url(.whisper))
        let c = choices(s)
        #expect(c.status(.listening, keySaved: saved).level == .ready && c.status(.listening, keySaved: saved).place == "GPU box")
        #expect(c.jobs(provider: "gpu") == [.listening])
        // Its key goes along, under the name the engine reads for this job.
        let env = s.environment(plannerSpec: "x:y")
        #expect(env["HANDSFREE_WHISPER_LOCAL_BASE_URL"] == url)
        #expect(s.keyAccounts(plannerVendor: "ollama", live: "local-omni:auto", whisper: true).contains(gpu.keyAccount))
        #expect(!s.keyAccounts(plannerVendor: "ollama", live: "local-omni:auto").contains(gpu.keyAccount))
        #expect(s.engineKeys([gpu.keyAccount: "k"], plannerVendor: "ollama") == ["WHISPER_SERVER_API_KEY": "k"])
        // Without a model, a service with many cannot know which.
        s.whisperModel = ""
        #expect(choices(s).status(.listening, keySaved: saved).problem == "Pick one of GPU box's models.")
        // Removed: back to the address it had.
        s.removeProvider("gpu")
        #expect(s.url(.whisper) == "http://127.0.0.1:8101/v1" && choices(s).whisperElsewhere == nil)
    }

    @Test func liveOnYourOwnModelIsReadyAndACompanyStillNeedsLeave() {
        var s = ModelSetup()
        s.setURL(url, for: .whisper)
        s.allowWhisper(true, at: url)
        #expect(choices(s).status(.live, keySaved: saved).level == .ready)
        let google = choices(s, live: "gemini-live:gemini-live-1")
        #expect(google.liveNeedsVoiceConsent)
        #expect(google.status(.live, keySaved: saved).problem?.contains("only to your Whisper server") == true)
    }

    @Test func aConfigFileMadeByHandIsTakenOver() {
        let got = ModelSetup.importing(configText: """
        stt = "whisper-local:whisper-large-v3-turbo"
        stt_remote = "\(host)"
        [base_urls]
        whisper-local = "\(url)"
        """)
        #expect(got?.whisperServer == true && got?.setup.whisperAllowed == host && got?.setup.url(.whisper) == url)
    }

    @Test func theDisclosureSaysWhereTheVoiceGoes() {
        let at = { (v: String) -> String? in v == "whisper-local" ? url : nil }
        #expect(Disclosure.recipient(spec: "whisper-local:x", baseURL: at) == name)
        #expect(Disclosure.recipient(spec: "whisper-local", baseURL: { _ in "http://127.0.0.1:8101/v1" }) == nil)
        let both = Disclosure.firstRun(recipients: ["OpenAI", name], voiceTo: name, memoryOn: true)
        #expect(both.hasPrefix("Handsfree sends your screen and the text of the app you are using to OpenAI, and your voice to \(name)"))
        #expect(both.contains(Disclosure.memorySent))
        // A Live model that hears it too: still never the screen to Whisper.
        let heard = Disclosure.firstRun(recipients: ["OpenAI", name], voiceTo: name, othersHear: true)
        #expect(heard.contains("your voice and the text of the app you are using to OpenAI, while") && heard.contains("Your voice also goes to \(name), and nothing else does."))
        #expect(Disclosure.indicator(capture: .screen, targetApp: nil, recipients: ["OpenAI", name], voiceTo: name, othersHear: true)
            == "Sending your screen, voice and app text to OpenAI; your voice also goes to \(name)")
        // Everything else on this Mac: the screen is not said to leave it.
        let only = Disclosure.firstRun(recipients: [name], voiceTo: name, memoryOn: true)
        #expect(only.hasPrefix("Handsfree sends your voice to \(name)") && only.contains("stay on this Mac") && only.contains(Disclosure.memoryLocal))
    }

    @Test func theIndicatorAndTheMenuBarSayTheSame() {
        func line(_ to: [String], _ active: Bool, _ c: CaptureMode = .screen, _ app: String? = nil) -> String {
            Disclosure.indicator(capture: c, targetApp: app, recipients: to, active: active, voiceTo: name)
        }
        #expect(line([name], true) == "Your screen and app text stay on this Mac; your voice goes to \(name)")
        #expect(line(["OpenAI", name], true) == "Sending your screen and app text to OpenAI; your voice goes to \(name)")
        #expect(line(["OpenAI", name], false) == "Shared with OpenAI when you ask: your screen and app text; your voice goes to \(name) when you talk")
        #expect(line([name], true, .app, "Safari") == "Private: only Safari, and it stays on this Mac; your voice goes to \(name)")
        #expect(line([name], true, .app) == "Private mode: pick an app to share in Settings")
        func title(_ to: [String], _ active: Bool = true) -> String {
            Disclosure.menuBarTitle(capture: .screen, targetApp: nil, recipients: to, active: active, voiceTo: name)
        }
        #expect(title([name]) == "Voice → \(name)")
        #expect(title(["OpenAI", name]) == "Screen → OpenAI; voice → \(name)")
        #expect(title(["OpenAI", name], false) == "Shared with OpenAI and \(name) when you ask")
    }
}
