import HandsfreeClient
import HandsfreeCore
import SwiftUI

// The pieces the window's pages are made of: soft grey behind, white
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
            .frame(maxWidth: 680, alignment: .leading)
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
struct PillOutline: ViewModifier {
    var lit = false
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 9).fill(P.surface))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(lit ? P.canopy : P.hairlineStrong, lineWidth: 1).allowsHitTesting(false))
    }
}

/// The current choice in a pill; a click opens the choices as a list. Its own
/// list, not a system menu: a Picker inside a Menu came up with every choice
/// greyed out in Settings, so nothing could be picked.
struct PillPicker<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    @ViewState private var shown = false
    init(_ label: String, selection: Binding<Value>, options: [(value: Value, title: String)]) {
        self.label = label
        _selection = selection
        self.options = options
    }
    var current: String { options.first { $0.value == selection }?.title ?? "Choose" }

    private static var rowHeight: CGFloat { 26 }

    var body: some View {
        Button { shown = true } label: {
            HStack(spacing: 6) {
                Text(current).font(T.body).foregroundStyle(P.ink).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10).frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .modifier(PillOutline(lit: shown))
        .accessibilityLabel(label)
        .accessibilityValue(current)
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(options.indices, id: \.self) { i in row(options[i].title, options[i].value) }
                }
            }
            .frame(width: 270, height: min(CGFloat(options.count) * Self.rowHeight, 320))
            .padding(8)
            .background(P.surface)
        }
    }

    private func row(_ title: String, _ value: Value) -> some View {
        let picked = value == selection
        return Button {
            shown = false
            if !picked { selection = value }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(P.canopy).opacity(picked ? 1 : 0)
                Text(title).font(T.body).foregroundStyle(P.ink).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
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

/// White circle with a symbol, for the few actions that need no words.
struct RoundButton: View {
    let symbol: String
    let label: String
    var filled = false
    var size: CGFloat = 30
    /// The tooltip, when it says more than the label.
    var tip: String?
    let action: () -> Void
    init(_ symbol: String, label: String, filled: Bool = false, size: CGFloat = 30, tip: String? = nil, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.filled = filled
        self.size = size
        self.tip = tip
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
        .help(tip ?? label)
        .accessibilityLabel(label)
    }
}

/// An option you turn on or off with one click: its name, how it is now, and
/// a tooltip that says what a click does. Blue while it is on.
struct QuickToggle: View {
    let symbol: String
    let title: String
    let on: Bool
    let tip: String
    let action: () -> Void
    @ViewState private var over = false
    init(_ symbol: String, _ title: String, on: Bool, tip: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.on = on
        self.tip = tip
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(on ? P.canopy : P.ink3)
                    .frame(width: 16)
                Text(title).font(T.callout).foregroundStyle(P.ink)
                Text(on ? "On" : "Off").font(T.caption).foregroundStyle(on ? P.canopy : P.ink3)
                    .frame(width: 20, alignment: .leading)  // the row does not move when it changes
            }
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 11).frame(height: 28)
            .background(Capsule().fill(on || over ? P.canopySoft : .clear))
            .background(Capsule().fill(P.surface))
            .overlay(Capsule().strokeBorder(on ? P.canopy : P.hairlineStrong, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { over = $0 }
        .help(tip)
        .accessibilityLabel(title)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityHint(tip)
    }
}

/// A card you can switch on or pick: blue edge and tint when it is.
struct Tile: ViewModifier {
    var on = false
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        content
            .background(shape.fill(on ? P.canopySoft : .clear))
            .background(shape.fill(P.surface))
            .overlay(shape.strokeBorder(on ? P.canopy : P.hairline, lineWidth: on ? 2 : 1).allowsHitTesting(false))
    }
}

/// A short thing to click, in a row of its kind.
struct Chip: View {
    let symbol: String
    let text: String
    let action: () -> Void
    @ViewState private var over = false
    init(_ symbol: String, _ text: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.text = text
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(P.canopy)
                Text(text).font(T.callout).foregroundStyle(P.ink).lineLimit(1)
            }
            .padding(.horizontal, 11).frame(height: 28)
            .background(Capsule().fill(over ? P.canopySoft : .clear))
            .background(Capsule().fill(P.surface))
            .overlay(Capsule().strokeBorder(over ? P.canopy : P.hairlineStrong, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { over = $0 }
    }
}

/// One after another, on as many rows as they need.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let places = arrange(subviews, width: bounds.width).places
        for (view, p) in zip(subviews, places) {
            view.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), anchor: .topLeading, proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (places: [CGPoint], size: CGSize) {
        var places: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let s = view.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width {
                x = 0
                y += row + spacing
                row = 0
            }
            places.append(CGPoint(x: x, y: y))
            x += s.width + spacing
            row = max(row, s.height)
            widest = max(widest, x - spacing)
        }
        return (places, CGSize(width: widest, height: y + row))
    }
}
