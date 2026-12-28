import Foundation

/// Who turns the words of a reply into sound (Settings > Voice): this Mac, or
/// a service that is sent the text. Pure, so what is sent is tested.
public struct SpeechService: Equatable, Sendable, Identifiable {
    /// How it is asked.
    public enum Kind: Sendable {
        case mac
        /// POST /audio/speech, which many servers copy.
        case openAI
        case google
        case elevenLabs
    }

    public struct Voice: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public init(_ id: String, _ name: String? = nil) {
            self.id = id
            self.name = name ?? id
        }
    }

    public var id: String
    public var name: String
    public var kind: Kind
    /// Without a slash at the end; "" for this Mac.
    public var url: String
    /// Where its key is in the Keychain; nil when it takes none.
    public var keyAccount: String?
    /// It never answers without a key.
    public var needsKey: Bool
    /// The models known without asking it. The first is the one to start with.
    public var models: [String]
    /// The voices known without asking it. The first is the one to start with.
    public var voices: [Voice]

    public init(id: String, name: String, kind: Kind, url: String = "", keyAccount: String? = nil, needsKey: Bool = false,
                models: [String] = [], voices: [Voice] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.url = url
        self.keyAccount = keyAccount
        self.needsKey = needsKey
        self.models = models
        self.voices = voices
    }

    /// The voice built into macOS: no key, no network.
    public static let mac = SpeechService(id: "mac", name: "This Mac", kind: .mac)

    /// The names OpenAI gives its voices. Servers that copy its protocol often take them too.
    static let openAIVoices = ["alloy", "ash", "ballad", "cedar", "coral", "echo", "fable", "marin", "nova", "onyx", "sage", "shimmer", "verse"]
        .map { Voice($0, $0.capitalized) }

    /// OpenAI at its own address, or at the one set for it under Providers.
    public static func openAI(url: String = "https://api.openai.com/v1") -> SpeechService {
        SpeechService(id: "openai", name: "OpenAI", kind: .openAI, url: url, keyAccount: "OPENAI_API_KEY", needsKey: true,
                      models: ["gpt-4o-mini-tts", "tts-1", "tts-1-hd"], voices: openAIVoices)
    }

    public static func google(url: String = "https://generativelanguage.googleapis.com/v1beta") -> SpeechService {
        SpeechService(id: "gemini", name: "Google", kind: .google, url: url, keyAccount: "GEMINI_API_KEY", needsKey: true,
                      models: ["gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts"], voices: googleVoices.map { Voice($0) })
    }

    static let googleVoices = [
        "Kore", "Achernar", "Achird", "Algenib", "Algieba", "Alnilam", "Aoede", "Autonoe", "Callirrhoe", "Charon", "Despina",
        "Enceladus", "Erinome", "Fenrir", "Gacrux", "Iapetus", "Laomedeia", "Leda", "Orus", "Puck", "Pulcherrima", "Rasalgethi",
        "Sadachbia", "Sadaltager", "Schedar", "Sulafat", "Umbriel", "Vindemiatrix", "Zephyr", "Zubenelgenubi",
    ]

    /// Its voices belong to the account: the list is asked for (`voicesRequest`).
    public static let elevenLabs = SpeechService(
        id: "elevenlabs", name: "ElevenLabs", kind: .elevenLabs, url: "https://api.elevenlabs.io", keyAccount: "ELEVENLABS_API_KEY",
        needsKey: true, models: ["eleven_flash_v2_5", "eleven_multilingual_v2"], voices: [Voice("JBFqnCBsd6RMkjVDRZzb", "George")])

    /// A provider the user added: any server with OpenAI's /audio/speech.
    public init(_ p: CustomProvider) {
        self.init(id: p.id, name: p.name, kind: .openAI, url: p.url, keyAccount: p.keyAccount, voices: Self.openAIVoices)
    }

    /// Every service to pick from: this Mac, the user's own, then the companies.
    public static func all(_ setup: ModelSetup) -> [SpeechService] {
        let own = setup.providers.filter { !$0.realtime && !$0.url.isEmpty }.map { SpeechService($0) }
        var google = Self.google(), openAI = Self.openAI()
        if var u = setup.entry("gemini")?.url {
            if u.hasSuffix("/openai") { u.removeLast("/openai".count) }
            google.url = u
        }
        if let u = setup.entry("openai")?.url { openAI.url = u }
        return [.mac] + own + [google, elevenLabs, openAI]
    }

    /// To start from when adding one.
    public static let templates: [(name: String, url: String)] = [("Kokoro on this Mac", "http://127.0.0.1:8880/v1")]

    /// The text never leaves this Mac.
    public var isLocal: Bool {
        guard kind != .mac else { return true }
        guard let host = URLComponents(string: url)?.host else { return false }
        return Disclosure.isLoopback(host: host)
    }

    /// What picking it means for the text of a reply.
    public var disclosure: String {
        if kind == .mac { return "Spoken by this Mac. Nothing leaves it." }
        if isLocal { return "Spoken by a server on this Mac. Nothing leaves it." }
        return "The text of every spoken reply goes to \(name)."
    }

    /// Models that can speak, by how services name them.
    public static func speaking(_ ids: [String]) -> [String] {
        ids.filter { id in
            let n = id.lowercased()
            return ["tts", "speech", "kokoro", "orpheus", "voice", "eleven_"].contains { n.contains($0) }
                && !["transcribe", "whisper", "speech-to-text", "stt"].contains { n.contains($0) }
        }
    }

    /// OpenAI announced the end of these models. Said before it happens, not after.
    public static func ending(_ model: String) -> String? {
        let n = model.lowercased()
        guard ["gpt-4o-mini-tts", "tts-1"].contains(where: { n.contains($0) }) else { return nil }
        return "OpenAI turns this model off on January 6, 2027. Pick another service or model before then."
    }

    // MARK: - Asking it to speak

    public enum Format: String, Sendable { case pcm, wav }

    private func sent(_ path: String, key: String?, timeout: TimeInterval) -> URLRequest? {
        guard KeyCheck.brainAllows(baseURL: url), let u = URL(string: url + path) else { return nil }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        if let key, !key.isEmpty {
            switch kind {
            case .mac: break
            case .openAI: r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            case .google: r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            case .elevenLabs: r.setValue(key, forHTTPHeaderField: "xi-api-key")
            }
        }
        return r
    }

    /// The request that says one line; nil when it must not be sent (cleartext
    /// to another machine) or there is nothing to ask. `rate`: 0...1, 0.5 is
    /// normal. `format`: what an OpenAI-style server is asked for.
    public func request(_ text: String, model: String, voice: String, rate: Double, key: String?, format: Format = .pcm) -> URLRequest? {
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x.
        let speed = (pow(2, (min(1, max(0, rate)) - 0.5) * 2) * 100).rounded() / 100
        let path: String
        var body: [String: Any]
        switch kind {
        case .mac: return nil
        case .openAI:
            path = "/audio/speech"
            body = ["model": model, "input": text, "voice": voice, "response_format": format.rawValue]
            if speed != 1 { body["speed"] = speed }  // some servers refuse what they do not know
        case .google:
            guard let m = Self.pathPart(model) else { return nil }
            path = "/models/\(m):streamGenerateContent?alt=sse"
            var part: [String: Any] = ["text": text]
            let newer = model.hasPrefix("gemini-3.8")  // its own way to say the voice and the style
            if newer, speed <= 0.8 || speed >= 1.25 { part["speech_metadata"] = ["style": speed < 1 ? "speaking slowly" : "speaking fast"] }
            let turn: [String: Any] = ["role": "user", "parts": [part]]
            let named: [String: Any] = newer ? ["voice": voice] : ["prebuiltVoiceConfig": ["voiceName": voice]]
            let how: [String: Any] = ["responseModalities": ["AUDIO"], "speechConfig": ["voiceConfig": named]]
            body = ["contents": [turn], "generationConfig": how]
        case .elevenLabs:
            guard let v = Self.pathPart(voice) else { return nil }
            path = "/v1/text-to-speech/\(v)/stream?output_format=pcm_24000"
            body = ["text": text, "model_id": model]
            if speed != 1 { body["voice_settings"] = ["speed": min(1.2, max(0.7, speed))] }
        }
        guard var r = sent(path, key: key, timeout: 20), let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        else { return nil }
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = data
        return r
    }

    /// Typed by hand, so it may hold anything; nil when nothing is left.
    static func pathPart(_ s: String) -> String? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.")
        return s.addingPercentEncoding(withAllowedCharacters: allowed).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Why it did not speak, by the status it answered with.
    public func trouble(status: Int) -> String {
        switch status {
        case 401, 403: return "\(name) refused the key"
        case 404: return "\(name) does not know this model or voice, or does not speak"
        case 400, 415, 422: return "\(name) does not accept this model or voice"
        case 402, 429: return "\(name) is over its limit or out of credit"
        default: return "\(name) answered with an error (HTTP \(status))"
        }
    }

    // MARK: - Asking what it has

    /// Its models; nil when the known ones are all there is to offer.
    public func modelsRequest(key: String?) -> URLRequest? {
        switch kind {
        case .mac: return nil
        case .openAI: return sent("/models", key: key, timeout: 10)
        case .google: return sent("/models?pageSize=1000", key: key, timeout: 10)
        case .elevenLabs: return sent("/v1/models", key: key, timeout: 10)
        }
    }

    /// Its voices, where it can list them. OpenAI cannot; servers that copy it often can.
    public func voicesRequest(key: String?) -> URLRequest? {
        switch kind {
        case .elevenLabs: return sent("/v2/voices?page_size=100", key: key, timeout: 10)
        case .openAI where id != "openai": return sent("/audio/voices", key: key, timeout: 10)
        default: return nil
        }
    }

    /// The models in a reply that can speak; all of them when no name says so.
    public static func models(in body: Data?) -> [String]? {
        guard let body, let o = try? JSONSerialization.jsonObject(with: body) else { return nil }
        if let rows = o as? [[String: Any]] {  // ElevenLabs
            return rows.compactMap { ($0["can_do_text_to_speech"] as? Bool) == false ? nil : $0["model_id"] as? String }
        }
        guard let ids = ModelCatalog.parse(body)?.map(\.id) else { return nil }
        let found = speaking(ids)
        return found.isEmpty ? ids : found
    }

    /// The voices in a reply: names, or an id and a name.
    public static func voices(in body: Data?) -> [Voice]? {
        guard let body, let o = try? JSONSerialization.jsonObject(with: body) else { return nil }
        guard let rows = (o as? [Any]) ?? (o as? [String: Any])?["voices"] as? [Any] else { return nil }
        return rows.compactMap { row in
            if let name = row as? String { return name.isEmpty ? nil : Voice(name) }
            guard let d = row as? [String: Any], let id = (d["voice_id"] ?? d["id"] ?? d["name"]) as? String, !id.isEmpty else { return nil }
            return Voice(id, d["name"] as? String)
        }
    }
}

/// What is read out loud of a reply: the words, without the marks that only
/// help on a screen.
public enum SpokenText {
    public static func plain(_ text: String) -> String {
        var t = text
        for (pattern, with) in [
            ("```[\\s\\S]*?```", " "),                      // code is not for the ear
            ("!?\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),         // [words](link)
            ("https?://(?:www\\.)?([^/\\s)]+)[^\\s)]*", "$1"),  // a link, by its site
            ("(?m)^\\s{0,3}#{1,6}\\s+", ""),
            ("(?m)^\\s*[-*•]\\s+", ""),
            ("\\*\\*|__|`", ""),
        ] {
            t = t.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
