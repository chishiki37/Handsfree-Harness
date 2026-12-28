import Foundation

/// Observer mode, the parts that need no Mac: which windows look like a
/// meeting, and how a meeting link is opened for Handsfree's own participant.
public enum MeetingApps {
    /// An open window that may be a meeting.
    public struct Found: Equatable, Sendable, Identifiable {
        public var pid: Int32
        public var app: String
        public var title: String
        public var id: Int32 { pid }
        public init(pid: Int32, app: String, title: String) {
            self.pid = pid
            self.app = app
            self.title = title
        }
    }

    public static let native: [String: String] = [
        "us.zoom.xos": "Zoom", "com.microsoft.teams2": "Teams", "com.microsoft.teams": "Teams", "com.tinyspeck.slackmacgap": "Slack",
    ]
    public static let browsers: Set<String> = [
        "com.google.Chrome", "com.apple.Safari", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.brave.Browser", "org.mozilla.firefox",
    ]

    /// How much a window's title looks like the meeting itself; 0: not at all.
    public static func score(bundle: String, title: String) -> Int {
        let t = title.lowercased()
        let words = ["huddle", "meeting", "call with", "webinar"]
        if native[bundle] != nil { return words.contains { t.contains($0) } ? 3 : 1 }
        guard browsers.contains(bundle) else { return 0 }
        let service = ["zoom", "microsoft teams", "huddle"].contains { t.contains($0) }
        return service ? (words.contains { t.contains($0) } ? 3 : 2) : 0
    }

    /// Whether a window belongs to a call that is running, not just to an app
    /// that is open: the notice is posted there, and must never land in an
    /// ordinary channel. Zoom names its meeting window; the others are known
    /// by their app using the microphone.
    public static func inCall(bundle: String, title: String, mic: Bool) -> Bool {
        mic || (bundle == "us.zoom.xos" && score(bundle: bundle, title: title) == 3)
    }

    /// Whether the process `recorder` does the recording for the app `bundle`
    /// (apps use a helper: com.microsoft.teams2.modulehost).
    public static func records(_ recorder: String, for bundle: String) -> Bool {
        let r = recorder.lowercased(), b = bundle.lowercased()
        return r == b || r.hasPrefix(b + ".") || (b == "com.apple.safari" && r.hasPrefix("com.apple.webkit."))
    }

    /// The windows worth offering, best first, one per app.
    public static func offers(_ windows: [(pid: Int32, bundle: String, app: String, title: String, mic: Bool)]) -> [Found] {
        var best: [Int32: (score: Int, found: Found)] = [:]
        for w in windows {
            let s = score(bundle: w.bundle, title: w.title)
            guard s > 0, inCall(bundle: w.bundle, title: w.title, mic: w.mic), s > best[w.pid]?.score ?? 0 else { continue }
            best[w.pid] = (s, Found(pid: w.pid, app: native[w.bundle] ?? w.app, title: w.title))
        }
        return best.values.sorted { ($0.score, $1.found.app) > ($1.score, $0.found.app) }.map(\.found)
    }

    public enum LinkProblem: Error, Equatable {
        case notALink, notAMeeting
        public var message: String {
            switch self {
            case .notALink: return "Paste the whole link, starting with https://."
            case .notAMeeting: return "That is not a Zoom, Teams or Slack link."
            }
        }
    }

    /// The page to open for a meeting link: only the three services' own
    /// addresses, and Zoom's web page rather than its app.
    public static func page(for raw: String) -> Result<URL, LinkProblem> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: text), c.scheme?.lowercased() == "https", let host = c.host?.lowercased(), c.user == nil, c.password == nil
        else { return .failure(.notALink) }
        func at(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if at("zoom.us") {
            let parts = c.path.split(separator: "/").map(String.init)
            if parts.count >= 2, parts[0] == "j", parts[1].allSatisfy(\.isNumber) {
                c.host = "app.zoom.us"
                c.path = "/wc/join/\(parts[1])"
            }
        } else if !(at("teams.microsoft.com") || at("teams.live.com") || host == "app.slack.com") {
            return .failure(.notAMeeting)
        }
        return c.url.map { .success($0) } ?? .failure(.notALink)
    }

    /// `pid` and the processes it started, from every process's parent: a
    /// browser plays its sound in a helper of its own.
    public static func family(of pid: Int32, among pids: [Int32], parent: (Int32) -> Int32?) -> [Int32] {
        pids.filter { p in
            var at = p
            for _ in 0..<12 {
                if at == pid { return true }
                guard let up = parent(at), up > 1, up != at else { return false }
                at = up
            }
            return false
        }
    }
}
