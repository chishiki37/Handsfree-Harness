import AppKit
import SwiftUI

/// What the box has to know about the app. Its other options are on Home.
public struct BoxControls: Equatable, Sendable {
    public var live: Bool
    public var muted: Bool
    /// Push to talk is recording (Live is off).
    public var talking: Bool
    /// Observer mode is on: a meeting is being written down.
    public var observing: Bool
    public init(live: Bool = false, muted: Bool = false, talking: Bool = false, observing: Bool = false) {
        self.observing = observing
        self.live = live
        self.muted = muted
        self.talking = talking
    }

    /// Closing the box leaves nothing running out of sight.
    func closeTip(busy: Bool) -> String {
        if live { return "Close, and turn Live off" }
        return busy || talking ? "Close, and stop what it is doing" : "Close until you next use Handsfree"
    }

    var microphoneSymbol: String {
        if live { return muted ? "mic.slash.fill" : "mic.fill" }
        return talking ? "arrow.up" : "mic.fill"
    }

    var microphoneLabel: String {
        if live { return muted ? "Unmute" : "Mute" }
        return talking ? "Send what you said" : "Talk"
    }

    /// With nothing else to say, the box still says that Live is on or that a
    /// meeting is written down: it has no switch for them.
    var standing: String? {
        if observing { return "Taking notes" }
        if live { return muted ? "Live is on, muted" : "Live is on" }
        return nil
    }

    var typeTip: String {
        live ? "Type a command, then press Return. Turn Live off on Home" : "Type a command, then press Return"
    }
}

/// The shortcuts the tooltips name, as they are set now ("" = none).
public struct BoxKeys: Equatable, Sendable {
    public var talk: String
    public var mute: String
    public var open: String
    public init(talk: String = "", mute: String = "", open: String = "") {
        self.talk = talk
        self.mute = mute
        self.open = open
    }

    static func with(_ text: String, _ keys: String) -> String { keys.isEmpty ? text : "\(text)  \(keys)" }

    func microphone(_ c: BoxControls) -> String {
        if c.live { return Self.with(c.muted ? "Unmute, so it hears you again" : "Mute, so it stops listening", mute) }
        if c.talking { return "Send what you said" }
        return talk.isEmpty ? "Talk, then click again to send" : "Talk, then click again to send  (or hold \(talk))"
    }

    /// `missed`: a reply came while the captions were off.
    func home(missed: Bool) -> String {
        Self.with(missed ? "Open Home. Turn captions on there to see the reply you missed" : "Open Home: the other options are there", open)
    }
}

/// What a button does, and where it is on the screen.
struct BoxTip: Equatable {
    var text: String
    var frame: CGRect
}

struct BoxTipsKey: PreferenceKey {
    static var defaultValue: [BoxTip] = []
    static func reduce(value: inout [BoxTip], nextValue: () -> [BoxTip]) { value += nextValue() }
}

/// The tooltip. macOS shows its own only for the active app, which Handsfree
/// is not while you use its box, so the overlay draws it.
struct BoxTipView: View {
    let tip: BoxTip
    let screen: CGSize
    /// Above the button, or below it when the box is at the top.
    let up: Bool

    var body: some View {
        let half = (CGFloat(tip.text.count) * 6.6 + 22) / 2
        let x = min(max(tip.frame.midX, half + 8), max(half + 8, screen.width - half - 8))
        Text(tip.text)
            .font(Theme.Typography.callout)
            .foregroundStyle(Theme.Palette.ink)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(Theme.Palette.hairlineStrong, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
            .position(x: x, y: up ? tip.frame.minY - 24 : tip.frame.maxY + 24)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Where the box sits. Quartz global points, top-left origin.
enum BoxPlace {
    static let rowHeight: CGFloat = 34
    static let width: CGFloat = 280
    /// The words under it.
    static let captionWidth: CGFloat = 388
    /// Between the menu bar and the box at first.
    static let menuBarGap: CGFloat = 12

    /// While you type in it: wider, then taller with every line, up to eight.
    static let typingWidth: CGFloat = 460
    static let fieldWidth: CGFloat = typingWidth - 67
    static let lineHeight: CGFloat = 16
    static let maxFieldHeight: CGFloat = lineHeight * 8
    static let fieldFont = NSFont.systemFont(ofSize: 13)

    /// How tall the typed text is, all lines of it.
    static func textHeight(_ text: String) -> CGFloat {
        let whole = text.isEmpty || text.hasSuffix("\n") ? text + " " : text  // a new, empty line counts
        let r = (whole as NSString).boundingRect(
            with: CGSize(width: fieldWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: fieldFont], context: nil)
        return max(lineHeight, r.height.rounded(.up))
    }

    /// The box as it is drawn, in its screen's points. `at` is the middle of
    /// the box at rest: it grows down from there in the upper half of the
    /// screen and up in the lower half, so it stays clear of the edges.
    static func frame(at: CGPoint, typing: Bool, textHeight: CGFloat, screen: CGSize) -> CGRect {
        let w = typing ? typingWidth : width
        let h = typing ? max(rowHeight, min(textHeight, maxFieldHeight) + 18) : rowHeight
        let x = min(max(at.x - w / 2, 8), max(8, screen.width - w - 8))
        let y = at.y > screen.height / 2 ? at.y + rowHeight / 2 - h : at.y - rowHeight / 2
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// The middle of the box: where the user left it, when that screen is
    /// there, else just under the menu bar in the middle of the main one.
    static func home(_ saved: CGPoint?, screens: [CGRect], menuBar: CGFloat) -> CGPoint {
        if let p = saved, let s = screens.first(where: { $0.contains(p) }) { return inside(p, s) }
        let s = screens.first ?? .zero
        return inside(CGPoint(x: s.midX, y: s.minY + menuBar + menuBarGap + rowHeight / 2), s)
    }

    /// Kept where all of it can be reached, and clear of the menu bar.
    static func inside(_ p: CGPoint, _ s: CGRect) -> CGPoint {
        let left = s.minX + width / 2 + 8, right = max(left, s.maxX - width / 2 - 8)
        let top = s.minY + 58, bottom = max(s.minY + 58, s.maxY - 25)
        return CGPoint(x: min(max(p.x, left), right), y: min(max(p.y, top), bottom))
    }
}

/// The box: what Handsfree is doing. Click its text to type a command, talk
/// (in Live: mute), stop what runs, or open Home, where the other options are.
/// It stays where it is put; drag it to move it. It grows only with what you type. What it hears and
/// says is in a panel of its own under it (above it when there is no room
/// below), which is as large as its text and lets clicks through. A question
/// goes there too.
struct StatusBox: View {
    @ObservedObject var model: BuddyModel
    let time: Double
    let screen: CGSize
    /// The middle of the box at rest, in this screen's points.
    let at: CGPoint

    var area: CGRect {
        BoxPlace.frame(at: at, typing: model.typing, textHeight: model.typedHeight, screen: screen)
    }

    static let gap: CGFloat = 6

    var busy: Bool { model.state == .thinking || model.state == .working }
    var closable: Bool { model.hovering && model.confirm == nil && model.watch == nil && !model.controls.observing && model.onClose != nil }
    /// An error says more than fits in the box: the word is there, the rest under it.
    var stateText: String {
        if model.state == .error { return model.state.word }
        if let watching = model.watchText { return watching }
        if model.controls.observing, model.state == .idle || model.state == .listening { return "Taking notes" }
        if model.controls.live, model.controls.muted, model.state == .listening { return "Muted" }
        return model.labelText.isEmpty ? model.controls.standing ?? "Ready" : model.labelText
    }

    /// The words under the box; nil when there are none or they are hidden.
    var caption: BuddyModel.Bubble? {
        if model.showsWords, let b = model.bubble { return b }
        if model.state == .error, !model.labelText.isEmpty {
            return BuddyModel.Bubble(text: model.labelText, style: .say, start: time - 1.5)  // shown whole, hidden text or not
        }
        if let steps = model.watchLines { return BuddyModel.Bubble(text: steps, style: .say, start: time - 1.5) }
        return nil
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            box
                .background(measured)
                .overlay(alignment: .topLeading) {
                    if closable { closeButton.offset(x: -7, y: -8) }
                }
                .position(x: area.midX, y: area.midY)
            if let c = model.confirm {
                panel(width: CGFloat(c.summary.count) * 7 + 250, height: 34) {
                    ConfirmPill(summary: c.summary, remaining: c.remaining(at: time), total: c.total, hovering: c.hoverStart != nil,
                                onApprove: { model.answerConfirm(true, source: $0) }, onCancel: { model.answerConfirm(false) })
                        .onHover { model.hoverConfirm($0) }
                        .background(measured)
                }
            } else if let b = caption {
                let wide = b.text.count > 160
                let width: CGFloat = wide ? 440 : BoxPlace.captionWidth
                panel(width: width, height: Self.height(b.text, wide: wide)) {
                    CaptionPanel(bubble: b, time: time, width: width, lines: max(4, Int(screen.height * 0.6 / 18)))
                }
                .allowsHitTesting(false)
            }
        }
    }

    /// The parts that take clicks.
    var measured: some View {
        GeometryReader { g in
            Color.clear.preference(key: PillFrameKey.self, value: g.frame(in: .named("overlay")))
        }
    }

    /// About how tall a text is, all of it: known before it is typed out, so
    /// the panel does not change sides while it is.
    static func height(_ text: String, wide: Bool) -> CGFloat {
        let perLine = wide ? 60 : 36
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + $1.count / perLine + 1 }
        return CGFloat(lines) * 18 + 22
    }

    /// Something under the box, or above it when that much does not fit.
    func panel<Content: View>(width: CGFloat, height: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        let half = min(width, screen.width - 16) / 2
        let x = min(max(at.x, half + 8), max(half + 8, screen.width - half - 8))
        let below = area.maxY + Self.gap
        let above = max(0, area.minY - Self.gap)
        let under = screen.height - below - 8 >= height || screen.height - below > above
        let room = under ? max(0, screen.height - below) : above
        return content()
            .frame(width: screen.width, height: room, alignment: under ? .top : .bottom)
            .position(x: x, y: under ? below + room / 2 : room / 2)
    }

    /// Only begins the move: `OverlayController.step` follows the pointer, so
    /// it also works across screens.
    var drag: some Gesture {
        DragGesture(minimumDistance: 3).onChanged { _ in model.grabBox() }
    }

    /// Shown while the pointer is over the box.
    var closeButton: some View {
        Button { model.close() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(Theme.Palette.ink2)
                .frame(width: 20, height: 20)
                .floatingSurface(Circle(), material: .regularMaterial)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .boxTip(model.controls.closeTip(busy: canStop))
        .background(measured)
        .accessibilityLabel("Close")
    }

    /// What it is doing. With nothing running, a click on it types a command.
    @ViewBuilder var label: some View {
        if model.canType {
            let rest = model.labelText.isEmpty && model.watch == nil && model.controls.standing == nil ? BoxField.prompt : stateText
            Text(model.typed.isEmpty ? rest : model.typed.replacingOccurrences(of: "\n", with: " "))
                .font(Theme.Typography.label)
                .foregroundStyle(model.typed.isEmpty ? Theme.Palette.ink2 : Theme.Palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { model.beginTyping() }
                .boxTip(model.controls.typeTip)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Type a command")
                .accessibilityAction { model.beginTyping() }
        } else {
            HStack(spacing: 7) {
                LabelPill(state: model.state, text: stateText, time: time, onStop: {}).labelText
                    .lineLimit(1)
                    .truncationMode(.tail)
                if busy { BusyDots(time: time) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    var field: some View {
        BoxField(model: model, text: model.typed)
            .overlay(alignment: .topLeading) {
                if model.typed.isEmpty {
                    Text(BoxField.prompt).font(Theme.Typography.body).foregroundStyle(Theme.Palette.ink3)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: BoxPlace.fieldWidth, height: area.height - 18)
            .padding(.vertical, 9)
    }

    /// Red while you are watched or a meeting is written down, blue while Live is on.
    var dot: Color {
        if model.watch != nil || model.controls.observing { return Theme.Palette.cutaway }
        if model.state != .idle { return model.state.dot }
        return model.controls.live && !model.controls.muted ? Theme.Palette.canopy : Theme.Palette.ink.opacity(0.35)
    }

    var box: some View {
        HStack(alignment: .bottom, spacing: 7) {
            Circle().fill(dot)
                .frame(width: 7, height: 7)
                .scaleEffect(model.state == .listening ? 1 + 0.9 * model.micLevel : 1)
                .frame(width: 14, height: 14)
                .padding(.top, 10)
                .frame(maxHeight: .infinity, alignment: .top)
            if model.typing {
                field
                sendButton.padding(.bottom, 5)
            } else {
                label
                HStack(spacing: 7) {
                    if let w = model.watch { watchButtons(w.phase == "review") } else { buttons }
                }
                .padding(.bottom, 5)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(width: area.width, height: area.height)
        .floatingSurface(RoundedRectangle(cornerRadius: BoxPlace.rowHeight / 2, style: .continuous), material: .regularMaterial)
        .contentShape(RoundedRectangle(cornerRadius: BoxPlace.rowHeight / 2, style: .continuous))
        .gesture(drag)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Handsfree, \(stateText)")
    }

    /// Beside the field.
    var sendButton: some View {
        let empty = model.typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return BoxButton(symbol: "arrow.up", label: "Send",
                         tip: empty ? "Type a command first" : "Send  (Return). Shift-Return adds a line", on: !empty) { model.sendTyped() }
            .opacity(empty ? 0.35 : 1)
    }

    /// While the user shows a job, and until it is saved.
    @ViewBuilder func watchButtons(_ review: Bool) -> some View {
        BoxButton(symbol: "checkmark", label: review ? "Save it" : "Done",
                  tip: review ? "Save these steps as a skill" : "Done: show me what you saw", on: true) { model.onWatch?(review ? "save it" : "done") }
        BoxButton(symbol: "xmark", label: "Never mind", tip: "Never mind: keep nothing") { model.onWatch?("never mind") }
    }

    /// Stop, only while there is something to stop; talk, or mute in Live; and Home.
    @ViewBuilder var buttons: some View {
        if canStop {
            BoxButton(symbol: "stop.fill", label: "Stop", tip: "Stop what it is doing  (or press Esc twice)") { model.onStop?() }
        }
        BoxButton(symbol: model.controls.microphoneSymbol, label: model.controls.microphoneLabel,
                  tip: model.keys.microphone(model.controls),
                  on: model.controls.talking || (model.controls.live && !model.controls.muted),
                  warn: model.controls.live && model.controls.muted) { model.onMicrophone?() }
        BoxButton(symbol: "house.fill", label: "Open Home", tip: model.keys.home(missed: model.missed != nil),
                  badge: model.missed != nil) { model.onHome?() }
    }

    var canStop: Bool { busy || model.state == .waiting }
}

/// What it heard (with a caret) or says.
struct CaptionPanel: View {
    let bubble: BuddyModel.Bubble
    let time: Double
    let width: CGFloat
    let lines: Int

    var body: some View {
        HStack(alignment: .bottom, spacing: 1) {
            Text(String(bubble.text.prefix(bubble.visible(at: time))))
                .font(Theme.Typography.bubble)
                .foregroundStyle(bubble.style == .transcript ? Theme.Palette.ink2 : Theme.Palette.ink)
            if bubble.style == .transcript {
                Rectangle().fill(Theme.Palette.canopy).frame(width: 1.5, height: 15)
                    .opacity(time.truncatingRemainder(dividingBy: 1) < 0.5 ? 1 : 0)
            }
        }
        .lineLimit(lines)
        .frame(width: width - 28, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .floatingSurface(RoundedRectangle(cornerRadius: 14, style: .continuous), material: .regularMaterial)
        .opacity(bubble.opacity(at: time))
    }
}

struct BoxButton: View {
    let symbol: String
    let label: String
    let tip: String
    var on = false
    var warn = false
    /// Something new behind it.
    var badge = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(warn ? Theme.Palette.cutaway : on ? Theme.Palette.canopy : Theme.Palette.ink)
                .frame(width: 24, height: 24)
                .background(Circle().fill(warn ? Theme.Palette.cutaway.opacity(0.14)
                    : on ? Theme.Palette.canopy.opacity(0.16) : Theme.Palette.ink.opacity(0.08)))
                .overlay(alignment: .topTrailing) {
                    if badge { Circle().fill(Theme.Palette.canopy).frame(width: 7, height: 7) }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .boxTip(tip)
        .accessibilityLabel(label)
    }
}

extension View {
    /// What it does, said by the box's tooltip.
    func boxTip(_ text: String) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: BoxTipsKey.self, value: [BoxTip(text: text, frame: g.frame(in: .named("overlay")))])
        })
    }
}

/// Three dots that take turns: it is working on it.
struct BusyDots: View {
    let time: Double

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { i in
                Circle().fill(Theme.Palette.canopy).frame(width: 4.5, height: 4.5).opacity(brightness(i))
            }
        }
        .accessibilityHidden(true)
    }

    func brightness(_ i: Int) -> Double {
        if Theme.Motion.reduce { return 0.7 }
        return 0.25 + 0.75 * max(0, sin(2 * .pi * (time / 1.2 - Double(i) * 0.16)))
    }
}

/// Where Handsfree points, or is about to act and asks first.
struct MarkRing: View {
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.9), lineWidth: 4)
            Circle().stroke(Theme.Palette.canopy, lineWidth: 2)
        }
        .frame(width: 24, height: 24)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
