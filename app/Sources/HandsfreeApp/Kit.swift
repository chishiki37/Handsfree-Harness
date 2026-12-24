import HandsfreeClient
import HandsfreeCore
import SwiftUI

// The pieces Settings and the panel are made of: soft grey behind, white
// rounded cards, roomy rows, pill menus and coloured badges.

/// A round-cornered blob: a circle whose edge waves `lobes` times.
struct BlobShape: Shape {
    var lobes: Int
    var depth: CGFloat
    var turn: CGFloat = 0
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let base = min(rect.width, rect.height) / 2 / (1 + depth)
        var p = Path()
        for i in 0..<120 {
            let a = CGFloat(i) / 120 * 2 * .pi
            let r = base * (1 + depth * cos(CGFloat(lobes) * a + turn))
            let at = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
            if i == 0 { p.move(to: at) } else { p.addLine(to: at) }
        }
        p.closeSubpath()
        return p
    }
}

/// A coloured blob with a white symbol.
struct Badge: View {
    let symbol: String
    var index = 0
    var size: CGFloat = 34
    private static let shapes: [(Int, CGFloat)] = [(3, 0.06), (5, 0.05), (4, 0.05), (0, 0), (6, 0.04), (4, 0.09), (7, 0.04)]
    var body: some View {
        let (lobes, depth) = Self.shapes[index % Self.shapes.count]
        ZStack {
            BlobShape(lobes: lobes, depth: depth, turn: CGFloat(index)).fill(P.badges[index % P.badges.count])
            Image(systemName: symbol).font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A page of settings: big title, then cards, scrolling.
struct SettingsPage<Content: View>: View {
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(title).font(T.page).foregroundStyle(P.ink).accessibilityAddTraits(.isHeader)
                content
            }
            .padding(.horizontal, 32).padding(.top, 12).padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A titled white card. Each view in it is a row, with a line between rows.
struct Card<Content: View>: View {
    var title: String?
    let content: Content
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { FormHeader(title).padding(.leading, 14).accessibilityAddTraits(.isHeader) }
            _VariadicView.Tree(DividedRows()) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surface))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairline, lineWidth: 1))
        }
    }
}

struct DividedRows: _VariadicView_MultiViewRoot {
    @ViewBuilder func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { child in
                child.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                if child.id != last { Rectangle().fill(P.hairline).frame(height: 1).padding(.horizontal, 14) }
            }
        }
    }
}

/// Title and note on the left, a control on the right.
struct SettingRow<Trailing: View>: View {
    let title: String
    var note: String?
    let trailing: Trailing
    init(_ title: String, note: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.note = note
        self.trailing = trailing()
    }
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(T.body).foregroundStyle(P.ink)
                if let note { Note(note) }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

struct Note: View {
    let text: String
    var color: Color = P.ink2
    init(_ text: String, color: Color = P.ink2) {
        self.text = text
        self.color = color
    }
    var body: some View {
        Text(text).font(T.callout).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

/// A switch with a title and, under it, what it does.
struct SwitchRow: View {
    let title: String
    var note: String?
    @Binding var isOn: Bool
    init(_ title: String, note: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.note = note
        _isOn = isOn
    }
    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(T.body).foregroundStyle(P.ink)
                if let note { Note(note) }
            }
        }
        .toggleStyle(CanopySwitch())
    }
}

/// The outline pills and fields share.
private struct PillOutline: ViewModifier {
    var lit = false
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 9).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(lit ? P.canopy : P.hairlineStrong, lineWidth: 1).allowsHitTesting(false))
    }
}

/// A menu that shows the current choice in a pill.
struct PillPicker<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    init(_ label: String, selection: Binding<Value>, options: [(value: Value, title: String)]) {
        self.label = label
        _selection = selection
        self.options = options
    }
    var current: String { options.first { $0.value == selection }?.title ?? "Choose" }
    var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(options.indices, id: \.self) { i in Text(options[i].title).tag(options[i].value) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(current).font(T.body).foregroundStyle(P.ink).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10).frame(height: 28)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .modifier(PillOutline())
        .accessibilityLabel(label)
        .accessibilityValue(current)
    }
}

/// A text field that hands its value over on Return or when you leave it, so
/// the engine does not restart on every letter. `suggestions` fill a menu.
struct CommitField: View {
    let label: String
    let prompt: String
    let value: String
    var suggestions: [String] = []
    var width: CGFloat = 250
    let commit: (String) -> Void
    @ViewState private var draft = ""
    @FocusState private var focused: Bool

    init(_ label: String, prompt: String, value: String, suggestions: [String] = [], width: CGFloat = 250,
         commit: @escaping (String) -> Void) {
        self.label = label
        self.prompt = prompt
        self.value = value
        self.suggestions = suggestions
        self.width = width
        self.commit = commit
    }

    private func send() {
        let v = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if v != value { commit(v) }
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField(prompt, text: $draft)
                .textFieldStyle(.plain).font(T.mono).foregroundStyle(P.ink)
                .focused($focused)
                .onSubmit { send() }
                .accessibilityLabel(label)
            if !suggestions.isEmpty {
                Menu {
                    ForEach(suggestions, id: \.self) { s in Button(s) { commit(s) } }
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(P.ink2)
                        .frame(width: 18, height: 22).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("\(label): suggestions")
            }
        }
        .padding(.leading, 10).padding(.trailing, 6)
        .frame(width: width, height: 28)
        .modifier(PillOutline(lit: focused))
        .onAppear { draft = value }
        .onChange(of: value) { _, v in draft = v }
        .onChange(of: focused) { _, f in if !f { send() } }
    }
}

/// White circle with a symbol, like the buttons at the top of the panel.
struct RoundButton: View {
    let symbol: String
    let label: String
    var filled = false
    var size: CGFloat = 30
    let action: () -> Void
    init(_ symbol: String, label: String, filled: Bool = false, size: CGFloat = 30, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.filled = filled
        self.size = size
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(filled ? .white : P.ink)
                .frame(width: size, height: size)
                .background(Circle().fill(filled ? P.canopy : P.surface))
                .overlay(Circle().stroke(filled ? .clear : P.hairline, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}
