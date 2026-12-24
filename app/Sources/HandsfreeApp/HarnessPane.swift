import AppKit
import HandsfreeClient
import SwiftUI
import WebKit

/// Settings > Harness: one page with everything it knows and learns. The
/// engine serves it, on this Mac only (src/handsfree/harness/page.py), and it
/// is shown here in the window, not in a browser.
struct HarnessPane: View {
    @ObservedObject var state: AppState
    @ObservedObject private var web = HarnessWeb.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Harness").font(T.page).foregroundStyle(P.ink).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 32).padding(.top, 12).padding(.bottom, 14)
            PermissionsCard(state: state)
                .padding(.horizontal, 32)
                .fixedSize(horizontal: false, vertical: true)
            if web.phase == .shown {
                HarnessWebView(view: web.view)
            } else {
                Card {
                    Note(message)
                    SettingRow("Its folder", note: "AGENTS.md, MEMORY.md, skills and mcp.json. Edit them in any editor.") {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([HarnessWeb.folder]) }
                            .buttonStyle(SecondaryButton())
                    }
                }
                .padding(.horizontal, 32).padding(.top, 24)
                Spacer(minLength: 0)
            }
        }
        // The address changes each time the engine starts.
        .task {
            while !Task.isCancelled {
                web.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var message: String {
        if case .failed(let why) = web.phase { return "This page could not be shown: \(why) Trying again." }
        return state.status == .connected ? "Loading." : "The engine is not running yet. This page appears when it is. If it does not, check Settings > Advanced."
    }
}

/// Keeps the page while Settings shows something else, so an edit that is not
/// saved yet is still there on the way back.
@MainActor
final class HarnessWeb: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    enum Phase: Equatable { case waiting, shown, failed(String) }

    static let shared = HarnessWeb()
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".handsfree-harness")
    }

    @Published private(set) var phase = Phase.waiting
    private var address: URL?
    private var tried = Date.distantPast

    private(set) lazy var view: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let v = WKWebView(frame: .zero, configuration: config)
        v.navigationDelegate = self
        v.uiDelegate = self
        return v
    }()

    /// Where the engine says the page is. Only ever this Mac.
    static func address(in folder: URL) -> URL? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("page.json")),
              let found = try? JSONDecoder().decode([String: String].self, from: data),
              let url = found["url"].flatMap(URL.init(string:)),
              url.scheme == "http", url.host == "127.0.0.1" else { return nil }
        return url
    }

    func refresh() {
        guard let now = Self.address(in: Self.folder) else {
            address = nil
            if phase != .waiting { phase = .waiting }
            return
        }
        if now == address, phase == .shown || Date().timeIntervalSince(tried) < 5 { return }
        address = now
        tried = Date()
        // ?app: this window already has the title.
        var inApp = URLComponents(url: now, resolvingAgainstBaseURL: false)
        inApp?.query = "app"
        view.load(URLRequest(url: inApp?.url ?? now))
    }

    private func failed(_ error: Error) {
        let e = error as NSError
        // A load replaced by a newer one, or one refused below: not a failure.
        if e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        phase = .failed(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if address != nil { phase = .shown }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        address = nil
        phase = .waiting
    }

    /// This window shows that one page and nothing else.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let to = navigationAction.request.url, let address else { return .cancel }
        return to.host == address.host && to.port == address.port ? .allow : .cancel
    }

    /// "Leave without saving your changes?"
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "Leave")
        alert.addButton(withTitle: "Keep editing")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

private struct HarnessWebView: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
