import HandsfreeClient
import HandsfreeCore
import SwiftUI

/// The pages of the window, in the order the sidebar lists them.
enum MainPage: String, CaseIterable, Identifiable {
    case home = "Home", history = "History", meetings = "Meetings", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house"
        case .history: return "clock"
        case .meetings: return "person.2.wave.2"
        case .settings: return "gearshape"
        }
    }
}

/// Handsfree's one window: a quiet sidebar, and the page picked in it. The
/// parts of Settings are listed under it while it is open.
struct MainView: View {
    static let size = CGSize(width: 980, height: 700)
    static let minimum = CGSize(width: 920, height: 620)

    @ObservedObject var state: AppState

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(P.hairline).frame(width: 1).ignoresSafeArea()
            page.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .tint(P.canopy)
        .frame(minWidth: Self.minimum.width, maxWidth: .infinity, minHeight: Self.minimum.height, maxHeight: .infinity)
        .background(P.surfaceSunken.ignoresSafeArea())
    }

    @ViewBuilder var page: some View {
        switch state.page {
        case .home: HomeView(state: state)
        case .history: HistoryView(state: state)
        case .meetings: MeetingsView(state: state)
        case .settings: SettingsView(state: state)
        }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 9) {
                DropMark(size: 22, level: state.listening || (state.live && !state.muted) ? 1 : 0)
                Text("Handsfree Harness").font(T.headline).foregroundStyle(P.ink).lineLimit(1)
            }
            .padding(.horizontal, 10).padding(.bottom, 12)
            .accessibilityHidden(true)
            ForEach(MainPage.allCases) { p in
                row(p.rawValue, icon: p.icon, on: state.page == p && p != .settings) { state.page = p }
            }
            if state.page == .settings {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(SettingsView.Pane.allCases) { p in
                        row(p.rawValue, icon: p.icon, on: state.settingsPane == p, small: true) { state.settingsPane = p }
                    }
                }
                .padding(.leading, 12)
            }
            Spacer(minLength: 8)
            VStack(alignment: .leading, spacing: 5) {
                Keycap(text: state.companion.talk.display)
                Text("Hold to talk, in any app").font(T.caption).foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10).padding(.bottom, 14)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Hold \(state.companion.talk.words) to talk, in any app")
        }
        .padding(.horizontal, 12).padding(.top, 14)
        .frame(width: 204)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    func row(_ title: String, icon: String, on: Bool, small: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: small ? 12 : 14)).frame(width: 20)
                Text(title).font(.system(size: small ? 13 : 14))
                Spacer(minLength: 0)
            }
            .foregroundStyle(small && !on ? P.ink2 : P.ink)
            .padding(.horizontal, 10).frame(height: small ? 28 : 34)
            .background(RoundedRectangle(cornerRadius: 9).fill(on ? P.selected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
