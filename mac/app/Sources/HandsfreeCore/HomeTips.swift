import Foundation

/// What the options on Home do, for their tooltips: what a click does now,
/// and the shortcut that does the same from any app ("" = none is set).
public struct HomeTips: Equatable, Sendable {
    public var talk: String
    public var live: String
    public var mute: String
    public var speak: String
    public var fresh: String

    public init(talk: String = "", live: String = "", mute: String = "", speak: String = "", fresh: String = "") {
        self.talk = talk
        self.live = live
        self.mute = mute
        self.speak = speak
        self.fresh = fresh
    }

    public init(_ c: CompanionSettings) {
        self.init(talk: c.talk.display, live: c.live?.display ?? "", mute: c.mute?.display ?? "",
                  speak: c.speak?.display ?? "", fresh: c.fresh?.display ?? "")
    }

    /// "Mute it (⌃⌘M)."
    static func with(_ text: String, _ keys: String) -> String { keys.isEmpty ? text + "." : "\(text) (\(keys))." }

    /// `notes`: a meeting is being written down, which Live does.
    public func liveMode(on: Bool, notes: Bool) -> String {
        if notes { return "Taking notes needs Live. Click to open Meetings, where you can stop the notes." }
        return on ? Self.with("Live is on: it keeps listening and watching. Click to turn it off", live)
            : Self.with("Keeps listening and watching your screen, so you can just talk. Click to turn it on", live)
    }

    /// The microphone: in Live a mute switch, else a way to say one request.
    public func microphone(live on: Bool, muted: Bool, listening: Bool) -> String {
        if on {
            return muted ? Self.with("Live does not hear you. Click to turn the microphone on", mute)
                : Self.with("Live hears you. Click to turn the microphone off", mute)
        }
        if listening { return "Listening. Click to stop and send what you said." }
        return "Click, say one request, and click again to send it. From any app: hold \(talk)."
    }

    public func captions(on: Bool) -> String {
        on ? "What it hears and says is written under the bar. Click to turn captions off."
            : "Click to write what it hears and says under the bar, and to see a reply you missed."
    }

    public func voice(on: Bool, notes: Bool) -> String {
        if notes { return Self.with("Silent while the meeting is written down. Click to turn it \(on ? "off" : "on") for afterwards", speak) }
        return on ? Self.with("Replies are read out loud. Click to turn it off", speak)
            : Self.with("Click to have replies read out loud", speak)
    }

    /// Off is the bar's close button, so it says what that ends.
    public func bar(on: Bool, notes: Bool) -> String {
        if on, notes { return "The bar stays while notes are taken. Click to open Meetings, where you can stop them." }
        return on ? "The small bar on your screen: type a command, talk, stop it, or open Home. Click to hide it, which also turns Live off and stops what is running."
            : "Click to put the small bar back on your screen: type a command, talk, stop it, or open Home."
    }

    public func newTopic() -> String { Self.with("Live forgets this conversation and starts a new one", fresh) }
}
