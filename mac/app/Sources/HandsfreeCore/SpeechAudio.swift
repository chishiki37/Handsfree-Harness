import Foundation

/// Makes what a speech service streams into what `VoicePlayer` plays: PCM16,
/// one channel, 24 kHz. Raw samples pass through; a WAV file loses its header
/// and is brought to that rate. Anything else is refused: played as samples,
/// an MP3 or an error page is a loud noise.
public struct SpeechAudio {
    public enum Problem: Error, Equatable { case notAudio }
    public static let rate = 24_000

    private var head = Data()
    private var started = false
    private var source = SpeechAudio.rate
    private var channels = 1
    private var rest = Data()
    /// Between two pieces: the last sample, and where the next one is taken.
    private var last: Double = 0
    private var at: Double = 0

    public init() {}

    public mutating func push(_ bytes: Data) throws -> Data {
        if started { return convert(bytes) }
        head.append(bytes)
        guard head.count >= 4 else { return Data() }
        let first = [UInt8](head.prefix(4))
        if first == Array("RIFF".utf8) {
            guard let body = try wavBody() else { return Data() }
            started = true
            let sound = Data(head.dropFirst(body))
            head = Data()
            return convert(sound)
        }
        let text = String(decoding: first, as: UTF8.self)
        if text.hasPrefix("ID3") || text == "OggS" || text == "fLaC" || text.hasPrefix("{\"") || ["<!DO", "<!do", "<htm", "<?xm"].contains(text)
            || (first[0] == 0xFF && [0xFB, 0xF3, 0xF2].contains(first[1])) { throw Problem.notAudio }
        started = true
        let sound = head
        head = Data()
        return convert(sound)
    }

    /// Where the samples of a WAV begin; nil until its header is all there.
    private mutating func wavBody() throws -> Int? {
        let b = [UInt8](head)
        func number(_ i: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 | Int(b[i + $1]) << (8 * $1) } }
        var i = 12
        while i + 8 <= b.count {
            let name = String(decoding: b[i..<i + 4], as: UTF8.self), size = number(i + 4, 4)
            if name == "data" { return i + 8 }
            guard i + 8 + size <= b.count else { break }
            if name == "fmt " {
                guard size >= 16, number(i + 22, 2) == 16 else { throw Problem.notAudio }
                channels = max(1, number(i + 10, 2))
                source = number(i + 12, 4)
                guard (8_000...192_000).contains(source), channels <= 8 else { throw Problem.notAudio }
            }
            i += 8 + size + size % 2
        }
        if b.count > 65_536 { throw Problem.notAudio }
        return nil
    }

    private mutating func convert(_ bytes: Data) -> Data {
        rest.append(bytes)
        let frame = 2 * channels
        let n = rest.count / frame
        guard n > 0 else { return Data() }
        let raw = [UInt8](rest.prefix(n * frame))
        rest = Data(rest.dropFirst(n * frame))
        if source == Self.rate, channels == 1 { return Data(raw) }
        let samples = (0..<n).map { i in Double(Int16(bitPattern: UInt16(raw[i * frame]) | UInt16(raw[i * frame + 1]) << 8)) }
        let step = Double(source) / Double(Self.rate)
        var out = Data()
        while at < Double(n - 1) {
            let i = Int(at.rounded(.down))
            let a = i < 0 ? last : samples[i], b = samples[i + 1]
            let v = Int16(max(-32_768, min(32_767, (a + (b - a) * (at - Double(i))).rounded())))
            out.append(UInt8(truncatingIfNeeded: v))
            out.append(UInt8(truncatingIfNeeded: v >> 8))
            at += step
        }
        last = samples[n - 1]
        at -= Double(n)
        return out
    }
}

/// Google streams its sound as base64 inside events, one per line.
public struct GoogleSpeechEvents {
    private var line = Data()

    public init() {}

    /// The sound in the events that are complete so far.
    public mutating func push(_ bytes: Data) -> Data {
        line.append(bytes)
        var out = Data()
        while let end = line.firstIndex(of: 0x0A) {
            out.append(Self.sound(in: Data(line[line.startIndex..<end])))
            line = Data(line[line.index(after: end)...])
        }
        return out
    }

    /// The last event may come without a line end.
    public mutating func finish() -> Data {
        defer { line = Data() }
        return Self.sound(in: line)
    }

    static func sound(in line: Data) -> Data {
        let mark = Data("data:".utf8)
        guard line.starts(with: mark),
              let o = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(mark.count))) as? [String: Any],
              let content = (o["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return Data() }
        return parts.reduce(into: Data()) { all, part in
            let inline = (part["inlineData"] ?? part["inline_data"]) as? [String: Any]
            if let b64 = inline?["data"] as? String, let d = Data(base64Encoded: b64) { all.append(d) }
        }
    }
}
