import HandsfreeCore
import SwiftUI

/// "Choose running apps": opens a list of the running apps, each with a
/// checkbox. One or more can be ticked; the list stays open meanwhile.
struct AppsPicker: View {
    static let title = "Choose running apps"

    let label: String
    let running: [String]
    let picked: [String]
    let toggle: (String) -> Void
    @ViewState private var shown = false

    init(_ label: String, running: [String], picked: [String], toggle: @escaping (String) -> Void) {
        self.label = label
        self.running = running
        self.picked = picked
        self.toggle = toggle
    }

    private var current: String { SharedApps.phrase(picked) ?? Self.title }

    var body: some View {
        Button { shown = true } label: {
            HStack(spacing: 6) {
                Text(current).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10).frame(height: 28)
            .frame(maxWidth: 260)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .modifier(PillOutline(lit: shown))
        .accessibilityLabel(label)
        .accessibilityValue(current)
        .popover(isPresented: $shown, arrowEdge: .bottom) { list }
    }

    private var list: some View {
        let apps = SharedApps.listed(running: running, picked: picked)
        return VStack(alignment: .leading, spacing: 8) {
            Text(Self.title).font(T.callout.weight(.semibold)).foregroundStyle(P.ink)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(apps, id: \.self) { app in row(app) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 270, height: min(CGFloat(max(apps.count, 1)) * 24, 320))
            Note(picked.count >= SharedApps.limit ? "That is all: at most \(SharedApps.limit) apps."
                 : picked.isEmpty ? "Tick one or more." : "\(picked.count) ticked.")
        }
        .padding(12)
        .background(P.surface)
    }

    private func row(_ app: String) -> some View {
        let on = SharedApps.contains(picked, app)
        let open = SharedApps.contains(running, app)
        return Toggle(isOn: Binding(get: { on }, set: { _ in toggle(app) })) {
            Text(open ? app : "\(app) (not running)").font(T.body).foregroundStyle(open ? P.ink : P.ink2).lineLimit(1)
        }
        .toggleStyle(.checkbox)
        .disabled(!on && picked.count >= SharedApps.limit)
    }
}
