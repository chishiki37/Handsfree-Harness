import AppKit
import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// What macOS must allow before Handsfree Harness can work: what is on, what
/// is off, and the way to turn it on. Folded to one line while all is well.
struct PermissionsCard: View {
    @ObservedObject var state: AppState
    @StateObject private var perms = PermissionsModel()  // read again every second while shown
    @StateObject private var mic = MicrophonePermission()
    @ViewState private var open: Bool?
    @ViewState private var resetting = false
    @ViewState private var said: String?

    struct Item: Identifiable {
        let id: String  // the name tccutil knows it by
        let name: String
        let why: String
        let pane: String
        let on: Bool
    }

    static let app = "Handsfree Harness"

    static func items(_ p: InputReadiness.Permissions) -> [Item] {
        [
            Item(id: "ScreenCapture", name: "Screen & System Audio Recording", why: "To see what is on your screen",
                 pane: "Privacy_ScreenCapture", on: p.screenRecordingWorks),
            Item(id: "Accessibility", name: ControlPermission.name(), why: "To click and type for you",
                 pane: "Privacy_Accessibility", on: p.accessibility),
            Item(id: "Microphone", name: "Microphone", why: "To hear you",
                 pane: "Privacy_Microphone", on: p.microphone == .allowed),
        ]
    }

    var body: some View {
        let items = Self.items(state.currentPermissions())
        let off = items.filter { !$0.on }
        let shown = open ?? !off.isEmpty
        Card {
            SettingRow("Permissions", note: off.isEmpty ? "Everything it needs is on."
                       : "\(off.count) of \(items.count) off, so it cannot work fully yet.") {
                HStack(spacing: 10) {
                    Image(systemName: off.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(off.isEmpty ? P.landed : P.cutaway)
                        .accessibilityHidden(true)
                    Button(shown ? "Hide" : "Show") { open = !shown }.buttonStyle(SecondaryButton())
                }
            }
            if shown {
                ForEach(items) { item in
                    SettingRow(item.name, note: item.why) {
                        if item.on {
                            Label("On", systemImage: "checkmark.circle.fill").font(T.callout).foregroundStyle(P.landed)
                        } else {
                            Button("Turn on") { turnOn(item) }.buttonStyle(SecondaryButton())
                                .accessibilityLabel("Turn on \(item.name)")
                        }
                    }
                }
                if !off.isEmpty { steps(off) }
            }
        }
        .onAppear { perms.poll() }
        .onDisappear { perms.stopPolling() }
    }

    @ViewBuilder private func steps(_ off: [Item]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Note("1. Press Turn on. System Settings opens at the right place.")
            Note("2. Turn on the switch next to \(Self.app). The original Handsfree is a separate app with its own switch, and it does not count here.")
            Note("3. Come back and press Quit and reopen.")
            if let note = ControlPermission.note() { Note(note) }
        }
        SettingRow("Not in the list?", note: "Press + under the list in System Settings, then drag in this app or pick it.") {
            Button("Show the app") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                .buttonStyle(SecondaryButton())
        }
        SettingRow("Its switch is on, but it is off here?",
                   note: said ?? "macOS is holding on to an older copy. This clears that entry for \(Self.app) only, then asks again.") {
            Button(resetting ? "Clearing" : "Ask again") { startOver(off) }
                .buttonStyle(SecondaryButton())
                .disabled(resetting)
        }
        SettingRow("Done?") {
            Button("Quit and reopen") { Self.reopen() }.buttonStyle(SecondaryButton())
        }
    }

    private func turnOn(_ item: Item) {
        if item.id == "Microphone" {
            Task { await mic.resolve { PermissionsModel.open(item.pane) } }
        } else {
            PermissionsModel.open(item.pane)  // asks first: macOS lists an app only once it has asked
        }
    }

    /// Forget macOS's answers for this app, only for what is off here.
    private func startOver(_ off: [Item]) {
        guard let id = Bundle.main.bundleIdentifier else { return }
        resetting = true
        let services = off.map(\.id)
        Task {
            let ok = await Task.detached { services.allSatisfy { Self.reset($0, id) } }.value
            resetting = false
            said = ok ? "Cleared. Turn the switch on in System Settings, then quit and reopen."
                : "macOS did not clear it. In System Settings, select \(Self.app), remove it with -, and add this copy with +."
            if ok, let first = off.first { turnOn(first) }
        }
    }

    nonisolated static func reset(_ service: String, _ bundle: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", service, bundle]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// macOS gives some permissions to a running app only after it starts again.
    static func reopen() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh",
                       String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        try? p.run()
        NSApp.terminate(nil)
    }
}
