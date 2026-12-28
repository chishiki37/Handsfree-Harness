import Foundation

/// When Handsfree may use Apple's echo cancellation. It takes the microphone
/// over: a call in Zoom, Teams or Slack then sends silence. So it is used
/// only while no other app has the microphone open.
public struct MicrophoneSharing: Equatable, Sendable {
    /// macOS's own listeners (Siri), which hold the microphone open all the time.
    static let always: Set<String> = [
        "com.apple.corespeech", "com.apple.corespeechd", "corespeechd", "com.apple.assistantd", "assistantd",
        "com.apple.siri", "siri", "com.apple.sirittsd", "coreaudiod",
    ]
    /// Checks in a row that must find the microphone free before echo
    /// cancellation comes back: a call that only changes device is not over.
    public static let freeChecks = 5

    public private(set) var cancelsEcho = false
    private var free = 0

    public init() {}

    /// `users`: bundle ids (or names) of the other processes recording now.
    public static func inUse(by users: [String]) -> Bool {
        users.contains { !always.contains($0.lowercased()) }
    }

    /// At the start: decided at once.
    public mutating func begin(wanted: Bool, others: [String]) {
        cancelsEcho = wanted && !Self.inUse(by: others)
        free = 0
    }

    /// Every moment while listening. True: the microphone must be opened again the other way.
    public mutating func check(wanted: Bool, others: [String]) -> Bool {
        let may = wanted && !Self.inUse(by: others)
        if cancelsEcho {
            guard !may else { return false }
            cancelsEcho = false  // at once: someone cannot be heard
            free = 0
            return true
        }
        free = may ? free + 1 : 0
        guard free >= Self.freeChecks else { return false }
        cancelsEcho = true
        free = 0
        return true
    }
}
