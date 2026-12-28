import CoreGraphics
import Foundation
import Testing
@testable import HandsfreeCore

// The window must land fully inside the visible frame (NSScreen.visibleFrame:
// no menu bar, no notch strip, no Dock) of the screen it opens on. All rects
// in AppKit screen coordinates.

/// A 1920x1080 display: 25-point menu bar, Dock at the bottom.
private let fullHD = (frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                      visible: CGRect(x: 0, y: 70, width: 1920, height: 985))
/// A 2560x1440 display above the 1920x1080 main one, with its own menu bar and no Dock.
private let above = (frame: CGRect(x: -320, y: 1080, width: 2560, height: 1440),
                     visible: CGRect(x: -320, y: 1080, width: 2560, height: 1415))

@Test func aWindowPastTheVisibleFrameIsMovedJustInside() {
    let v = fullHD.visible
    let underMenuBar = CGRect(x: 900, y: 1080 - 700, width: 980, height: 700)
    #expect(CommandBox.clamped(underMenuBar, to: v) == CGRect(x: 900, y: 1055 - 700, width: 980, height: 700))
    #expect(CommandBox.clamped(CGRect(x: 1700, y: 300, width: 980, height: 700), to: v).minX == 940)
    // Taller than the screen: shorter from the bottom.
    #expect(CommandBox.clamped(CGRect(x: 100, y: 0, width: 980, height: 1200), to: v) == CGRect(x: 100, y: 70, width: 980, height: 985))
    // Inside already: left where it is.
    let inside = CGRect(x: 100, y: 200, width: 980, height: 700)
    #expect(CommandBox.clamped(inside, to: v) == inside)
}

@Test func withASecondDisplayTheWindowOpensOnTheOneWithThePointer() {
    let screens = [fullHD, above]  // main first, as NSScreen.screens
    #expect(CommandBox.visibleFrame(at: CGPoint(x: 100, y: 2000), screens: screens) == above.visible)
    #expect(CommandBox.visibleFrame(at: CGPoint(x: 500, y: 500), screens: screens) == fullHD.visible)
    #expect(CommandBox.visibleFrame(at: CGPoint(x: -300, y: 2519), screens: screens) == above.visible)  // top-left corner
    #expect(CommandBox.visibleFrame(at: CGPoint(x: 5000, y: 5000), screens: screens) == fullHD.visible)  // off every display: main
    #expect(CommandBox.visibleFrame(at: .zero, screens: []) == nil)
    // One hanging off the upper display's left edge moves right onto it.
    #expect(CommandBox.clamped(CGRect(x: -400, y: 1500, width: 980, height: 700), to: above.visible).minX == -320)
}

@Test func openShortcutDefaultsToShiftCommandSpaceAndKeepsAnExplicitNone() throws {
    #expect(CompanionSettings().open == Shortcut.defaultOpen)
    #expect(Shortcut.defaultOpen.display == "⇧⌘Space")
    #expect(ShortcutRules.conflict(Shortcut.defaultOpen) == nil)
    // Never the talk shortcut on any Mac: ⌃Space, or ⌃⇧Space where macOS holds ⌃Space.
    #expect(Shortcut.defaultOpen != Shortcut.defaultTalk)
    #expect(Shortcut.defaultOpen != Shortcut(keyCode: 49, modifiers: [.control, .shift]))
    // Not a VoiceOver command (⌃⌥ is the VoiceOver modifier) or an input-source default (⌃Space, ⌃⌥Space).
    #expect(!Shortcut.defaultOpen.modifiers.isSuperset(of: [.control, .option]))
    #expect(ShortcutRules.allowed(Shortcut.defaultOpen, others: [Shortcut.defaultTalk]))
    // Settings saved before the shortcut existed get it.
    let old = try JSONDecoder().decode(CompanionSettings.self, from: Data(#"{"memoryEnabled":true}"#.utf8))
    #expect(old.open == Shortcut.defaultOpen)
    // Turned off stays off across a save and load.
    var off = CompanionSettings()
    off.open = nil
    let back = try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off))
    #expect(back.open == nil)
    // A saved open shortcut equal to talk is dropped, talk wins.
    var clash = CompanionSettings()
    clash.talk = Shortcut.defaultOpen
    let loaded = try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(clash))
    #expect(loaded.talk == Shortcut.defaultOpen)
    #expect(loaded.open == nil)
}

@Test func defaultOpenShortcutIsFreeOnAMacWithFiveKeyboardLayouts() {
    // macOS input-source shortcuts (60, 61) never hold it, and it is never
    // the talk shortcut, whichever default talk this Mac gets.
    for sources in [1, 2, 5] {
        #expect(!SystemShortcuts.holds(Shortcut.defaultOpen, symbolicHotKeys: nil, keyboardSources: sources))
        let talk = SystemShortcuts.defaultTalk(symbolicHotKeys: nil, keyboardSources: sources)
        #expect(talk != Shortcut.defaultOpen)
        #expect(CommandBox.openShortcutProblem(open: Shortcut.defaultOpen, talk: talk, stop: nil, systemHeld: false) == nil)
    }
    #expect(Shortcut.defaultOpen != SystemShortcuts.fallbackTalk)
}

@Test func openShortcutClashesAreSaidPlainly() {
    let open = Shortcut.defaultOpen
    let talk = Shortcut.defaultTalk
    #expect(CommandBox.openShortcutProblem(open: open, talk: talk, stop: nil, systemHeld: false) == nil)
    #expect(CommandBox.openShortcutProblem(open: nil, talk: talk, stop: nil, systemHeld: true) == nil)
    #expect(CommandBox.openShortcutProblem(open: open, talk: open, stop: nil, systemHeld: false)?
        .contains("is your talk shortcut") == true)
    #expect(CommandBox.openShortcutProblem(open: open, talk: talk, stop: open, systemHeld: false)?
        .contains("is your stop shortcut") == true)
    #expect(CommandBox.openShortcutProblem(open: open, talk: talk, stop: nil, systemHeld: true)?
        .contains("switches the keyboard input source") == true)
    #expect(CommandBox.openShortcutProblem(open: open, talk: talk, stop: nil, systemHeld: false, registered: false)?
        .contains("already used by another app") == true)
    // Every note says where to fix it.
    #expect(CommandBox.openShortcutProblem(open: open, talk: open, stop: nil, systemHeld: false)?
        .contains("Settings > Shortcuts") == true)
}

@Test func everyHandsfreeShortcutNeedsItsOwnKeys() {
    let c = ShortcutRules.conflict(Shortcut.defaultTalk, others: [Shortcut.defaultTalk])
    #expect(c?.blocking == true)
    #expect(c?.message.contains("already a Handsfree shortcut") == true)
    #expect(!ShortcutRules.allowed(Shortcut(keyCode: 53, modifiers: [.control]), others: []))  // Esc
    #expect(!ShortcutRules.allowed(Shortcut("cmd+space")!, others: []))  // Spotlight
}
