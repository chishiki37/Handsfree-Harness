import HandsfreeClient
import HandsfreeCore
import SwiftUI

// What Settings > Models and Settings > Providers share: a model menu you can
// search, and the form that adds a provider.

/// The model of a job: a pill that opens a searchable list. A name that is
/// not in the list can be typed: not every service lists everything it has.
struct ModelMenu: View {
    let label: String
    /// "" = whatever the server serves, or none picked yet.
    let current: String
    /// Title of "whatever it serves"; nil where a model must be named.
    let open: String?
    let names: [String]
    let loading: Bool
    let appear: () -> Void
    let commit: (String) -> Void
    @ViewState private var shown = false
    @ViewState private var text = ""
    @FocusState private var searching: Bool

    init(label: String, current: String, open: String?, names: [String], loading: Bool,
         appear: @escaping () -> Void = {}, commit: @escaping (String) -> Void) {
        self.label = label
        self.current = current
        self.open = open
        self.names = names
        self.loading = loading
        self.appear = appear
        self.commit = commit
    }

    /// Rows drawn at once; a router lists hundreds.
    private static let most = 200

    var title: String { current.isEmpty ? open ?? "Pick a model" : current }
    var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var found: [String] {
        let all = current.isEmpty || names.contains(current) ? names : [current] + names
        return ModelCatalog.search(all, typed)
    }

    var body: some View {
        Button {
            text = ""
            appear()
            shown = true
        } label: {
            HStack(spacing: 6) {
                Text(title).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10).frame(height: 28).frame(maxWidth: 290)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(PillOutline(lit: shown))
        .accessibilityLabel(label)
        .accessibilityValue(title)
        .popover(isPresented: $shown, arrowEdge: .bottom) { list }
    }

    private func pick(_ name: String) {
        shown = false
        if name != current { commit(name) }
    }

    private func row(_ title: String, picked: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(P.canopy).opacity(picked ? 1 : 0)
                Text(title).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search, or type a model name", text: $text)
                .textFieldStyle(.plain).font(T.mono).foregroundStyle(P.ink)
                .focused($searching)
                .padding(.horizontal, 10).frame(height: 28)
                .modifier(PillOutline(lit: searching))
                .onSubmit { if !typed.isEmpty { pick(found.first ?? typed) } }
                .accessibilityLabel("\(label): search")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let open, typed.isEmpty { row(open, picked: current.isEmpty) { pick("") } }
                    ForEach(found.prefix(Self.most), id: \.self) { name in row(name, picked: name == current) { pick(name) } }
                    if !typed.isEmpty, !names.contains(typed) { row("Use \u{201C}\(typed)\u{201D}", picked: false) { pick(typed) } }
                }
            }
            .frame(height: 260)
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Note("Asking for its models")
                }
            } else if found.count > Self.most {
                Note("\(found.count) models. Type to narrow them down.")
            } else if names.isEmpty {
                Note("It has listed no models yet. Type a name.")
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(P.surface)
        .onAppear { searching = true }
    }
}

/// Adds a provider: pick a service or your own server, paste its key, done.
/// It is asked for its models first, so a wrong address or key shows here.
struct AddProviderForm: View {
    @ObservedObject var state: AppState
    @ObservedObject var checks: ModelChecks
    /// Offers the realtime protocol, which only Live can use.
    var forLive = true
    /// Only for a server that speaks replies.
    var forSpeech = false
    /// The provider added, nil when cancelled.
    let done: (CustomProvider?) -> Void
    @ViewState private var service = ""
    @ViewState private var name = ""
    @ViewState private var url = ""
    @ViewState private var key = ""
    @ViewState private var realtime = false
    @ViewState private var trouble: String?
    @ViewState private var asking = false

    private var templates: [(name: String, url: String)] { forSpeech ? SpeechService.templates : CustomProvider.templates }

    var address: String { ModelServer.normalized(url) }
    var problem: String? { url.isEmpty ? nil : ModelServer.own.problem(with: url) }
    var ready: Bool { !address.isEmpty && problem == nil && !asking }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingRow("Service") {
                PillPicker("Service", selection: Binding(get: { service }, set: { v in
                    service = v
                    let t = templates.first { $0.name == v }
                    name = t?.name ?? ""
                    url = t?.url ?? ""
                    trouble = nil
                }), options: [(value: "", title: "My own server, or another service")] + templates.map { (value: $0.name, title: $0.name) })
            }
            SettingRow("Address", note: forSpeech ? "Any server with OpenAI's /audio/speech." : "Any OpenAI-compatible address.") {
                field("Provider address", prompt: "http://127.0.0.1:8000/v1", text: $url)
            }
            if let problem { Note(problem, color: P.holdText) }
            SettingRow("Name") { field("Provider name", prompt: CustomProvider.name(for: address), text: $name) }
            SettingRow("Key", note: "Kept in your Keychain. Leave it empty if it needs none.") {
                SecureField("Paste the key", text: $key)
                    .textFieldStyle(.plain).font(T.mono)
                    .padding(.horizontal, 10).frame(width: 250, height: 28)
                    .modifier(PillOutline())
                    .accessibilityLabel("Provider key")
            }
            if forLive {
                SwitchRow("Speaks OpenAI's Realtime protocol", note: "Only for a realtime voice server. It can then be used for Live only.", isOn: $realtime)
            }
            HStack(spacing: 10) {
                Button("Add") { add(checked: false) }.buttonStyle(PrimaryButton()).disabled(!ready)
                if trouble != nil { Button("Add anyway") { add(checked: true) }.buttonStyle(SecondaryButton()).disabled(!ready) }
                Button("Cancel") { done(nil) }.buttonStyle(LinkButton())
                if asking { ProgressView().controlSize(.small) }
            }
            if let trouble { Note(trouble, color: P.cutaway) }
        }
    }

    private func field(_ label: String, prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain).font(T.mono).foregroundStyle(P.ink)
            .padding(.horizontal, 10).frame(width: 250, height: 28)
            .modifier(PillOutline())
            .accessibilityLabel(label)
    }

    private func add(checked: Bool) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = CustomProvider(name: title.isEmpty ? CustomProvider.name(for: address) : title, url: address, realtime: realtime)
        if checked {
            save(p, secret)
            return
        }
        asking = true
        trouble = nil
        checks.check(p, key: secret) { result in
            asking = false
            if result.ok { save(p, secret) } else { trouble = result.message }
        }
    }

    private func save(_ p: CustomProvider, _ secret: String) {
        guard state.addProvider(p, key: secret) else {
            trouble = "Could not save the key to the Keychain. Try again."
            return
        }
        key = ""
        done(p)
    }
}
