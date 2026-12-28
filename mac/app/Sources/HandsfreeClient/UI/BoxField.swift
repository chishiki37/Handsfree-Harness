import AppKit
import SwiftUI

/// The field in the box: Return sends, Shift-Return or Option-Return starts a
/// new line, Esc leaves it. It takes the keyboard as soon as it is there and
/// Handsfree does not become the active app, so the app you are in stays in
/// front and the command is about that one. `OverlayController` hands the
/// keyboard back.
struct BoxField: NSViewRepresentable {
    static let prompt = "Type a command"

    let model: BuddyModel
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSScrollView {
        let v = BoxTextView(frame: CGRect(x: 0, y: 0, width: BoxPlace.fieldWidth, height: BoxPlace.lineHeight))
        v.delegate = context.coordinator
        v.isRichText = false
        v.importsGraphics = false
        v.allowsUndo = true
        v.isAutomaticQuoteSubstitutionEnabled = false
        v.isAutomaticDashSubstitutionEnabled = false
        v.isAutomaticTextReplacementEnabled = false
        v.isContinuousSpellCheckingEnabled = false
        v.drawsBackground = false
        v.font = BoxPlace.fieldFont
        v.textColor = NSColor(Theme.Palette.ink)
        v.insertionPointColor = NSColor(Theme.Palette.canopy)
        v.textContainerInset = .zero
        v.textContainer?.lineFragmentPadding = 0
        v.textContainer?.widthTracksTextView = true
        v.isHorizontallyResizable = false
        v.isVerticallyResizable = true
        v.minSize = .zero
        v.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        v.autoresizingMask = [.width]
        v.setAccessibilityLabel(Self.prompt)
        v.string = text
        let s = NSScrollView(frame: v.frame)
        s.drawsBackground = false
        s.borderType = .noBorder
        s.hasVerticalScroller = false
        s.verticalScrollElasticity = .none
        s.documentView = v
        return s
    }

    /// Called on every frame of the overlay: only a text changed from outside is set.
    func updateNSView(_ s: NSScrollView, context: Context) {
        guard let v = s.documentView as? NSTextView, v.string != text else { return }
        v.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: BuddyModel
        init(_ model: BuddyModel) { self.model = model }

        func textDidChange(_ notification: Notification) {
            if let v = notification.object as? NSTextView { model.typed = v.string }
        }

        func textView(_ v: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    v.insertNewlineIgnoringFieldEditor(nil)
                } else {
                    model.sendTyped()
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)), #selector(NSTextView.complete(_:)):
                model.endTyping()
                return true
            default:
                return false
            }
        }
    }
}

final class BoxTextView: NSTextView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = self.window else { return }
            w.makeKey()
            w.makeFirstResponder(self)
            self.setSelectedRange(NSRange(location: (self.string as NSString).length, length: 0))
        }
    }
}
