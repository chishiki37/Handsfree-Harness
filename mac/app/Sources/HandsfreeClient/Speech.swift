import AVFoundation
import Foundation
import HandsfreeCore

/// Spoken replies: every reply is spoken as it arrives, in Live too when its
/// model only writes.
///
/// The voice is this Mac's own (AVSpeechSynthesizer): no key, no network. Or
/// it is a service picked in Settings > Voice, which is sent the text and
/// streams the sound back; playing starts on the first piece. When that
/// fails, this Mac speaks the line and the app says why.
/// `stop()` silences either at once (talk shortcut, Esc).
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
    /// Something is being said, or about to be.
    var speaking: Bool { get }
}

extension SpeechEngine {
    public var speaking: Bool { false }
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var service: SpeechService = .mac
    /// "" = the service's first.
    public var model = ""
    /// This Mac: an AVSpeechSynthesisVoice identifier (nil = the system voice
    /// for the user's language). A service: its name or id for a voice.
    public var voice: String?
    /// 0...1, 0.5 is normal speed.
    public var rate: Double = 0.5

    public init(enabled: Bool = false, service: SpeechService = .mac, model: String = "", voice: String? = nil, rate: Double = 0.5) {
        self.enabled = enabled
        self.service = service
        self.model = model
        self.voice = voice
        self.rate = rate
    }
}

public enum Speech {
    /// The voice for these settings, or nil when replies are not spoken.
    /// `key` is read for each line, so one saved later is used at once.
    public static func make(_ s: SpeechSettings, key: @escaping () -> String?) -> SpeechEngine? {
        guard s.enabled else { return nil }
        guard s.service.kind != .mac else { return SystemSpeech(voice: s.voice, rate: s.rate) }
        return CloudSpeech(s, key: key, fallback: SystemSpeech(rate: s.rate))
    }
}

// MARK: - This Mac

public final class SystemSpeech: SpeechEngine {
    public let name = "system"
    let synth = AVSpeechSynthesizer()
    let voice: AVSpeechSynthesisVoice?
    let rate: Float

    public init(voice: String? = nil, rate: Double = 0.5) {
        self.voice = voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        // AVSpeechUtterance's own scale: 0...1, default 0.5.
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate), hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        self.rate = Float(lo + (hi - lo) * min(1, max(0, rate)))
    }

    /// The utterance `speak` plays for a line; nil for a blank one.
    public func utterance(_ text: String) -> AVSpeechUtterance? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let u = AVSpeechUtterance(string: t)
        u.voice = voice
        u.rate = rate
        return u
    }

    public func speak(_ text: String) {
        guard let u = utterance(text) else { return }
        synth.speak(u)  // queued after anything still speaking
    }

    public func stop() { synth.stopSpeaking(at: .immediate) }

    public var speaking: Bool { synth.isSpeaking }

    /// Installed voices for the Settings menu: those in the user's language
    /// first, the better ones on top, without the joke voices.
    public static var voices: [SpeechService.Voice] {
        let mine = String(AVSpeechSynthesisVoice.currentLanguageCode().prefix(2))
        func order(_ v: AVSpeechSynthesisVoice) -> (Int, String, Int, String) {
            (v.language.hasPrefix(mine) ? 0 : 1, v.language, -v.quality.rawValue, v.name)
        }
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .sorted { order($0) < order($1) }
            .map { v in
                let place = Locale.current.localizedString(forIdentifier: v.language) ?? v.language
                let better = v.quality == .premium ? ", premium" : v.quality == .enhanced ? ", enhanced" : ""
                // "Ava (Premium)" already says it.
                let name = v.name.components(separatedBy: " (").first ?? v.name
                return SpeechService.Voice(v.identifier, "\(name)\(better) \u{00B7} \(place)")
            }
    }
}

// MARK: - A service, streamed

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
}

extension VoicePlayer: PCMSink {}

public final class CloudSpeech: SpeechEngine {
    public var name: String { service.id }
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    let service: SpeechService
    let model: String
    let voice: String
    let rate: Double
    let key: () -> String?
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// Why this Mac spoke instead, in plain words and never with the key; nil
    /// after a line the service spoke.
    public var onTrouble: ((String?) -> Void)?

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0
    /// When what was handed to `sink` has been heard.
    private var heardAt = Date.distantPast
    /// What the server agreed to send.
    private var format = SpeechService.Format.pcm

    public init(_ s: SpeechSettings, key: @escaping () -> String?, sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, fetch: @escaping Fetch = CloudSpeech.urlSessionFetch) {
        service = s.service
        model = s.model.isEmpty ? s.service.models.first ?? "tts-1" : s.model
        voice = s.voice ?? s.service.voices.first?.id ?? ""
        rate = s.rate
        self.key = key
        self.sink = sink
        self.fallback = fallback
        self.fetch = fetch
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        heardAt = .distantPast
        lock.unlock()
        sink.flush()
        fallback?.stop()
    }

    public var speaking: Bool {
        lock.lock()
        let now = worker != nil || Date() < heardAt
        lock.unlock()
        return now || fallback?.speaking == true
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    private func play(_ pcm: Data) {
        lock.lock()
        // A little longer: the room still rings.
        heardAt = max(heardAt, Date()).addingTimeInterval(Double(pcm.count) / 2 / Double(SpeechAudio.rate))
        lock.unlock()
        sink.play(pcm)
    }

    enum Problem: Error, Equatable {
        case noKey
        case refusedAddress
        case silent
    }

    /// One line at a time; each line's sound is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            do {
                do {
                    try await say(text, gen)
                } catch FetchError.status(let code) where service.kind == .openAI && format == .pcm && [400, 415, 422].contains(code) {
                    format = .wav  // some servers send only files
                    do { try await say(text, gen) } catch {
                        format = .pcm
                        throw error
                    }
                }
                guard current(gen) else { return }
                onTrouble?(nil)
            } catch {
                guard current(gen) else { return }
                onTrouble?(describe(error) + ". This Mac spoke instead.")
                if (error as? Halfway) == nil { fallback?.speak(text) }
            }
        }
    }

    /// It broke off after part of the line was heard.
    struct Halfway: Error { let why: Error }

    private func say(_ text: String, _ gen: Int) async throws {
        let key = self.key()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if key.isEmpty, service.needsKey { throw Problem.noKey }
        guard let request = service.request(text, model: model, voice: voice, rate: rate, key: key, format: format) else {
            throw Problem.refusedAddress
        }
        var audio = SpeechAudio()
        var events = GoogleSpeechEvents()
        var pending = Data()
        var played = false
        do {
            for try await bytes in fetch(request) {
                guard current(gen) else { return }
                pending.append(try audio.push(service.kind == .google ? events.push(bytes) : bytes))
                while pending.count >= Self.chunkBytes {
                    play(Data(pending.prefix(Self.chunkBytes)))
                    pending = Data(pending.dropFirst(Self.chunkBytes))
                    played = true
                }
            }
            guard current(gen) else { return }
            if service.kind == .google { pending.append(try audio.push(events.finish())) }
            let even = pending.count - pending.count % 2
            if even > 0 {
                play(Data(pending.prefix(even)))
                played = true
            }
            if !played { throw Problem.silent }
        } catch {
            if played { throw Halfway(why: error) }
            throw error
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    func describe(_ error: Error) -> String {
        switch error {
        case let e as Halfway: return describe(e.why)
        case FetchError.status(let code): return service.trouble(status: code)
        case Problem.noKey: return "\(service.name) needs a key"
        case Problem.refusedAddress: return "\(service.name)\u{2019}s address or voice cannot be used"
        case Problem.silent, is SpeechAudio.Problem: return "\(service.name) sent no sound that can be played"
        case is URLError: return "Could not reach \(service.name)"
        default: return "\(service.name) could not speak"
        }
    }

    /// The text and the key never follow a redirect to another address.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// A server on this Mac is never reached through a proxy.
    private static let direct: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    private static let session = URLSession(configuration: .ephemeral)

    /// URLSession streaming: yields the body in pieces as they arrive.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let host = request.url?.host ?? ""
                    let session = ["127.0.0.1", "localhost", "::1"].contains(host) ? CloudSpeech.direct : CloudSpeech.session
                    let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw FetchError.status(http.statusCode)
                    }
                    var buf = Data()
                    buf.reserveCapacity(chunkBytes)
                    for try await b in bytes {
                        buf.append(b)
                        if buf.count >= chunkBytes {
                            continuation.yield(buf)
                            buf = Data()
                            buf.reserveCapacity(chunkBytes)
                        }
                    }
                    if !buf.isEmpty { continuation.yield(buf) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
