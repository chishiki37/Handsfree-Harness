import Foundation

/// The models a provider has, for the Model menu. One GET of its public list:
/// no screenshot, no prompt, no audio.
public enum ModelCatalog {
    public struct Model: Equatable, Sendable {
        public var id: String
        /// What the provider says it can do; nil when it does not say.
        public var seesImages: Bool?
        public var callsTools: Bool?
        /// Google's `supportedGenerationMethods`; empty elsewhere.
        public var methods: [String] = []
        public init(_ id: String, seesImages: Bool? = nil, callsTools: Bool? = nil, methods: [String] = []) {
            self.id = id
            self.seesImages = seesImages
            self.callsTools = callsTools
            self.methods = methods
        }
    }

    /// nil when the engine would refuse the address: a key never goes to one.
    public static func request(_ p: CustomProvider, key: String?) -> URLRequest? {
        var base = p.isBuiltIn ? p.url : ModelServer.normalized(p.url)
        var query = ""
        var headers: [String: String] = [:]
        let key = key ?? ""
        switch p.id {
        case "gemini":
            // Google's own list says what each model can do; the OpenAI-style one does not.
            if base.hasSuffix("/openai") { base.removeLast("/openai".count) }
            query = "?pageSize=1000"
            if !key.isEmpty { headers["x-goog-api-key"] = key }
        case "anthropic":
            query = "?limit=1000"
            headers["anthropic-version"] = "2023-06-01"
            if !key.isEmpty { headers["x-api-key"] = key }
        case "openrouter" where URLComponents(string: base)?.host == "openrouter.ai":
            break  // a public list: the key stays home
        default:
            if !key.isEmpty { headers["Authorization"] = "Bearer \(key)" }
        }
        guard KeyCheck.brainAllows(baseURL: base), let u = URL(string: base + "/models" + query) else { return nil }
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: p.isLocal ? 5 : 15)
        r.httpMethod = "GET"
        for (h, v) in headers { r.setValue(v, forHTTPHeaderField: h) }
        return r
    }

    /// The models in a reply (OpenAI's `data`, or Google's `models`); nil when it is not a model list.
    public static func parse(_ body: Data?) -> [Model]? {
        guard let body, let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        if let rows = o["data"] as? [[String: Any]] {
            return rows.compactMap { row in
                guard let id = row["id"] as? String, !id.isEmpty else { return nil }
                let inputs = (row["architecture"] as? [String: Any])?["input_modalities"] as? [String]
                let takes = row["supported_parameters"] as? [String]
                return Model(id, seesImages: inputs.map { $0.contains("image") }, callsTools: takes.map { $0.contains("tools") })
            }
        }
        if let rows = o["models"] as? [[String: Any]] {
            return rows.compactMap { row in
                guard let name = row["name"] as? String, !name.isEmpty else { return nil }
                return Model(name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name,
                             methods: row["supportedGenerationMethods"] as? [String] ?? [])
            }
        }
        return nil
    }

    /// Words in the names of models that cannot do any of these jobs.
    private static let otherKinds = ["embed", "whisper", "tts", "transcribe", "translate", "moderation", "dall-e", "image", "imagen", "veo",
                                     "sora", "rerank", "guard", "babbage", "davinci", "audio"]

    /// The names worth offering for a job, `suggested` first. Every job looks
    /// at the screen, so a model known not to take pictures is left out. An
    /// added server's list is shown whole: its names mean nothing here.
    public static func names(_ models: [Model], for job: ModelJob, provider id: String, suggested: [String] = []) -> [String] {
        let company = CustomProvider.builtIn.contains { $0.id == id } && id != "ollama" && id != "lmstudio"
        let realtime = job == .live && (id == "gemini" || id == "openai")
        let fit = models.filter { m in
            if m.seesImages == false { return false }
            if job == .live || job == .longJobs, m.callsTools == false { return false }
            guard company else { return true }
            let name = m.id.lowercased()
            let speaks = m.methods.isEmpty ? name.contains("realtime") || name.contains("-live") : m.methods.contains("bidiGenerateContent")
            if realtime { return speaks && !["transcribe", "translate", "whisper", "tts"].contains { name.contains($0) } }
            if !m.methods.isEmpty, !m.methods.contains("generateContent") { return false }
            if m.methods.isEmpty, id != "openrouter", speaks { return false }
            // OpenRouter says what goes in and out; the others only have a name.
            return m.seesImages != nil || !otherKinds.contains { name.contains($0) }
        }
        var out = suggested
        for n in fit.map(\.id).sorted() where !out.contains(n) { out.append(n) }
        return out
    }

    /// The names that match what was typed: every word, anywhere.
    public static func search(_ names: [String], _ text: String) -> [String] {
        let words = text.lowercased().split(separator: " ")
        return words.isEmpty ? names : names.filter { n in words.allSatisfy { n.lowercased().contains($0) } }
    }
}
