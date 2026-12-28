import Foundation

/// How far away a voice may be for Live to hear it (Settings > Voice). The
/// engine decides what that means (audio/hearing.py): sound that is
/// transcribed elsewhere is never taken from further away than before.
public enum MicReach: String, Codable, CaseIterable, Sendable {
    case near, normal, far

    public var title: String {
        switch self {
        case .near: return "Near"
        case .normal: return "Normal"
        case .far: return "Far"
        }
    }

    /// `hearsHere`: speech becomes text on this Mac.
    public func note(hearsHere: Bool) -> String {
        guard hearsHere else {
            return "Your speech becomes text on a server, so only a voice near this Mac is taken, whatever you pick. "
                + "Normal and Far need a speech model on this Mac."
        }
        switch self {
        case .near: return "For talking close to this Mac."
        case .normal: return "Also hears a quiet voice. When requests go to a model on a server, a quiet one must start with \"Handsfree\", so others in the room are not sent."
        case .far: return "For talking from across the room. A quiet request must start with \"Handsfree\"."
        }
    }

    public static let environmentKey = "HANDSFREE_LIVE_REACH"
}

extension MicLevel {
    /// What the microphone check says about this moment.
    public var says: String {
        if !on { return note.isEmpty ? "" : note }
        switch heard {
        case "yes": return "Live hears you."
        case "name": return "Live hears you, if you start with \"Handsfree\"."
        default: return voice ? "That is a voice, but too quiet here." : "Speak from where you usually sit."
        }
    }

    /// 0 to 1 for the meter: -60 dB is empty, 0 dB is full.
    public var meter: Double {
        guard level > 0 else { return 0 }
        return min(1, max(0, (20 * log10(level) + 60) / 60))
    }

    /// What else is worth knowing while the check runs.
    public var aside: String? {
        if on, note == "service" { return "The Live service you picked listens for itself, so this shows how loud you are, not what it hears." }
        if on, !detector { return "The speech detector is not available, so loudness alone decides, as before." }
        return nil
    }
}
