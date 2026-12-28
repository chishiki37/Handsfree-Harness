import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// Settings > Providers: who runs the models. Keys and addresses live here
/// once; Settings > Models picks which provider does which job.
struct ProvidersPane: View {
    @ObservedObject var state: AppState
    @StateObject private var checks = ModelChecks()
    @ViewState private var open: String?
    @ViewState private var removing: CustomProvider?
    @ViewState private var adding = false

    var body: some View {
        SettingsPage("Providers") {
            Note("Update a key or an address here and every job that uses it follows. Pick who does what under Models.")
            Card("Companies") {
                ForEach(BrainLaunch.providers.filter { $0.keyAccount != nil }, id: \.name) { p in company(p) }
            }
            Card("On this Mac") {
                local("Local", title: "Ollama", server: .ollama)
                local("LM Studio", title: "LM Studio", server: .lmstudio)
            }
            Card("Added by you") {
                if state.setup.providers.isEmpty {
                    Note("Add your own server, or any service with an OpenAI-compatible address. Every job under Models can then use it.")
                }
                ForEach(state.setup.providers) { p in added(p) }
                if adding {
                    AddProviderForm(state: state, checks: checks) { p in
                        adding = false
                        if let p { open = p.id }
                    }
                } else {
                    Button("Add a provider") { adding = true }.buttonStyle(PrimaryButton())
                }
            }
            Note("Keys stay in your login Keychain. The engine gets only the keys your jobs need, plus OpenAI's when saved, and they are never written to a file or log.")
        }
        .confirmationDialog("Remove \(removing?.name ?? "this provider")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let p = removing { state.removeProvider(p) }
                removing = nil
            }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: {
            Text(removalNote)
        }
    }

    var removalNote: String {
        let jobs = removing.map { state.modelChoices.jobs(provider: $0.id).map(\.title) } ?? []
        return "Its key is deleted from the Keychain."
            + (jobs.isEmpty ? "" : " \(Disclosure.list(jobs)) will need another provider.")
    }

    /// The closed row: name, what it does now, and its state.
    func row(_ id: String, title: String, symbol: String, badge: Int, jobs: [ModelJob], ready: Bool, note: String) -> some View {
        Button { open = open == id ? nil : id } label: {
            HStack(spacing: 12) {
                Badge(symbol: symbol, index: badge)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(T.headline).foregroundStyle(P.ink)
                    Text(jobs.isEmpty ? "Not used by any job" : "Used for " + Disclosure.list(jobs.map(\.title)))
                        .font(T.callout).foregroundStyle(P.ink2)
                }
                Spacer(minLength: 8)
                Text(note).font(T.callout).foregroundStyle(P.ink2).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 200, alignment: .trailing)
                Circle().fill(ready ? P.landed : jobs.isEmpty ? P.ink3.opacity(0.4) : P.hold).frame(width: 7, height: 7)
                Image(systemName: open == id ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(P.ink3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(open == id ? "Closes its settings" : "Opens its settings")
    }

    func company(_ p: BrainLaunch.Provider) -> some View {
        let account = p.keyAccount ?? ""
        let saved = state.keyIsSaved(account)
        let address = state.brainBaseURL(vendor: p.vendor)
        let refused = address.map { !KeyCheck.brainAllows(baseURL: $0) } ?? false
        return VStack(alignment: .leading, spacing: 12) {
            row(p.name, title: p.name, symbol: "cloud.fill", badge: 4, jobs: state.modelChoices.jobs(provider: p.vendor), ready: saved && !refused,
                note: saved ? "Key saved" : "No key")
            if open == p.name {
                VStack(alignment: .leading, spacing: 12) {
                    KeyField(state: state, account: account, title: "Key", note: "Get one: \(p.keyHint)")
                    SettingRow("Address", note: "Change it only for a proxy. Empty uses \(p.name)'s own.") {
                        CommitField("\(p.name) address", prompt: "Default", value: address ?? "", width: 250) { raw in
                            state.changeModels { $0.setup.setAddress(raw, vendor: p.vendor) }
                        }
                    }
                    if refused { Note("Use https:// for another machine. The engine refuses this address.", color: P.holdText) }
                    if saved {
                        HStack(spacing: 10) {
                            Button("Check key") { checks.checkKey(p, baseURL: address) }.buttonStyle(SecondaryButton())
                                .disabled(checks.busy.contains(account))
                            if checks.busy.contains(account) { ProgressView().controlSize(.small) } else if let said = checks.keys[account] { Note(said) }
                        }
                    }
                }
                .padding(.leading, 46)
            }
        }
    }

    func local(_ name: String, title: String, server: ModelServer) -> some View {
        let url = state.brainBaseURL(vendor: server.rawValue) ?? server.defaultURL
        return VStack(alignment: .leading, spacing: 12) {
            row(name, title: title, symbol: "desktopcomputer", badge: 5, jobs: state.modelChoices.jobs(provider: server.rawValue),
                ready: checks.servers[server.rawValue]?.ok ?? false, note: URLComponents(string: url)?.host ?? "")
            if open == name {
                VStack(alignment: .leading, spacing: 12) {
                    SettingRow("Address") {
                        CommitField("\(title) address", prompt: server.defaultURL, value: url == server.defaultURL ? "" : url, width: 290) { raw in
                            checks.forget(server.rawValue)
                            state.changeModels { $0.setup.setURL(raw, for: server) }
                        }
                    }
                    if let problem = server.problem(with: url) { Note(problem, color: P.holdText) }
                    if let account = server.keyAccount { KeyField(state: state, account: account, title: "Key", note: "Only if your server asks for one.") }
                    CheckRow(checks: checks, id: server.rawValue, disabled: server.problem(with: url) != nil) {
                        checks.check(server.rawValue, url: url, account: server.keyAccount)
                    }
                }
                .padding(.leading, 46)
            }
        }
    }

    func added(_ p: CustomProvider) -> some View {
        let problem = p.url.isEmpty ? "Enter its address." : ModelServer.own.problem(with: p.url)
        return VStack(alignment: .leading, spacing: 12) {
            row(p.id, title: p.name, symbol: p.isLocal ? "desktopcomputer" : "network", badge: 3, jobs: state.modelChoices.jobs(provider: p.id),
                ready: problem == nil && (checks.servers[p.id]?.ok ?? true), note: URLComponents(string: p.url)?.host ?? "")
            if open == p.id {
                VStack(alignment: .leading, spacing: 12) {
                    SettingRow("Name") {
                        CommitField("Provider name", prompt: "Name", value: p.name, width: 290) { v in
                            if !v.isEmpty { update(p.id) { $0.name = v } }
                        }
                    }
                    SettingRow("Address") {
                        CommitField("Provider address", prompt: "https://api.example.com/v1", value: p.url, width: 290) { v in
                            checks.forget(p.id)
                            update(p.id) { $0.url = ModelServer.normalized(v) }
                        }
                    }
                    if let problem { Note(problem, color: P.holdText) }
                    KeyField(state: state, account: p.keyAccount, title: "Key", note: "Only if it asks for one.")
                    SwitchRow("Speaks OpenAI's Realtime protocol", note: "Only for a realtime voice server. It can then be used for Live only.",
                              isOn: Binding(get: { p.realtime }, set: { on in
                                  state.changeModels { s in
                                      var c = s.modelChoices
                                      c.setRealtime(p.id, on)
                                      s.take(c)
                                  }
                              }))
                    CheckRow(checks: checks, id: p.id, disabled: problem != nil) { checks.check(p) }
                    Button("Remove provider") { removing = p }.buttonStyle(LinkButton(color: P.cutaway))
                }
                .padding(.leading, 46)
            }
        }
    }

    func update(_ id: String, _ change: (inout CustomProvider) -> Void) {
        state.changeModels { s in
            guard let i = s.setup.providers.firstIndex(where: { $0.id == id }) else { return }
            change(&s.setup.providers[i])
        }
    }
}
