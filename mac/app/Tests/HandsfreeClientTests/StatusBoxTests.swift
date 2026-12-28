import CoreGraphics
import Testing
@testable import HandsfreeClient

/// The box stays where it is put, and there is no Drop on the screen.
struct StatusBoxTests {
    let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let side = CGRect(x: 1512, y: 0, width: 1920, height: 1080)

    @Test func itStartsUnderTheMenuBarAndGoesBackToWhereItWasLeft() {
        #expect(BoxPlace.home(nil, screens: [main, side], menuBar: 32) == CGPoint(x: 756, y: 61))
        #expect(BoxPlace.home(nil, screens: [main], menuBar: 0).y == 58)  // a menu bar that hides comes back over that place
        let left = CGPoint(x: 2000, y: 500)
        #expect(BoxPlace.home(left, screens: [main, side], menuBar: 32) == left)
        #expect(BoxPlace.home(left, screens: [main], menuBar: 32).x == 756)  // that screen is gone
    }

    @Test func itCannotBeLostPastAnEdge() {
        #expect(BoxPlace.inside(CGPoint(x: -400, y: 5000), main) == CGPoint(x: 148, y: 957))
        #expect(BoxPlace.inside(CGPoint(x: 700, y: 0), main).y == 58)
    }

    @Test func aDragMovesItAndIsSavedOnce() {
        let m = BuddyModel()
        m.placeBox(CGPoint(x: 700, y: 800))
        var saved: [CGPoint] = []
        m.onBoxMoved = { saved.append($0) }
        m.grabBox(at: CGPoint(x: 690, y: 800))
        m.dragBox(pointer: CGPoint(x: 1800, y: 300), pressed: true, screens: [main, side])
        #expect(m.boxPoint == CGPoint(x: 1810, y: 300) && saved.isEmpty && m.draggingBox)
        m.dragBox(pointer: CGPoint(x: 1800, y: 300), pressed: false, screens: [main, side])
        m.dragBox(pointer: CGPoint(x: 100, y: 100), pressed: false, screens: [main, side])
        #expect(saved == [CGPoint(x: 1810, y: 300)] && !m.draggingBox)
    }

    @Test func withoutTheDropAClickShowsARingAndAQuestionMarksItsPlace() {
        let m = BuddyModel()
        m.showsDrop = false
        m.preview(to: CGPoint(x: 10, y: 20))
        #expect(m.mark == CGPoint(x: 10, y: 20) && m.ripple == nil)
        m.fly(to: CGPoint(x: 10, y: 20))
        #expect(m.mark == nil && m.ripple?.point == CGPoint(x: 10, y: 20))
        m.preview(to: CGPoint(x: 30, y: 40))
        m.cancelPreview()
        #expect(m.mark == nil)
    }

    @Test func theMicrophoneButtonTalksAndInLiveItMutes() {
        #expect(BoxControls().microphoneLabel == "Talk")
        #expect(BoxControls(talking: true).microphoneLabel == "Send what you said")
        #expect(BoxControls(live: true).microphoneLabel == "Mute")
        #expect(BoxControls(live: true, muted: true).microphoneLabel == "Unmute")
        let k = BoxKeys(talk: "⌃⇧Space", mute: "⌃⌘M")
        #expect(k.microphone(BoxControls()).contains("hold ⌃⇧Space"))
        #expect(k.microphone(BoxControls(live: true)).hasSuffix("⌃⌘M"))
        #expect(BoxKeys().microphone(BoxControls()) == "Talk, then click again to send")
    }

    @Test func theBoxSaysThatLiveIsOnOrNotesAreTaken() {
        #expect(BoxControls().standing == nil)
        #expect(BoxControls(live: true).standing == "Live is on")
        #expect(BoxControls(live: true, muted: true).standing == "Live is on, muted")
        #expect(BoxControls(live: true, observing: true).standing == "Taking notes")
        #expect(BoxControls(live: true).typeTip.contains("Live"))
    }

    @Test func theHomeButtonNamesItsShortcutAndAMissedReply() {
        #expect(BoxKeys(open: "⇧⌘Space").home(missed: false).hasSuffix("⇧⌘Space"))
        #expect(BoxKeys().home(missed: true).contains("the reply you missed"))
    }

    @Test func aCommandIsTypedInTheBoxAndStaysUntilItIsSent() {
        let m = BuddyModel()
        m.beginTyping()
        #expect(!m.typing, "nobody takes it")
        var sent: [String] = [], works = false
        m.onType = { sent.append($0); return works }
        m.beginTyping()
        m.typed = "  open Safari\n"
        m.sendTyped()
        #expect(sent == ["open Safari"] && !m.typing && !m.typed.isEmpty)
        works = true
        m.beginTyping()
        m.sendTyped()
        #expect(sent.count == 2 && m.typed.isEmpty && !m.typing)
        m.beginTyping()
        m.sendTyped()
        #expect(sent.count == 2 && m.typing, "nothing typed")
    }

    @Test func theBoxIsNotForTypingWhileSomethingRunsOrNotesAreTaken() {
        let m = BuddyModel()
        m.onType = { _ in true }
        #expect(m.canType)
        m.controls = BoxControls(live: true)
        #expect(m.canType)
        m.set(state: .listening)
        #expect(m.canType, "Live waits for you")
        m.controls = BoxControls(live: true, observing: true)
        #expect(!m.canType)
        m.set(state: .idle)
        m.controls = BoxControls(talking: true)
        #expect(!m.canType)
        m.controls = BoxControls()
        m.beginTyping()
        m.typed = "half a com"
        m.set(state: .working)
        m.advance(pointer: .zero)
        #expect(!m.canType && !m.typing && m.typed == "half a com")
        m.set(state: .error, text: "Error")
        #expect(m.canType)
    }

    @Test func theBoxGrowsWithWhatIsTypedAndStaysOnTheScreen() {
        let screen = CGSize(width: 1512, height: 982)
        let low = CGPoint(x: 756, y: 793), high = CGPoint(x: 756, y: 80)
        let rest = BoxPlace.frame(at: low, typing: false, textHeight: 400, screen: screen)
        #expect(rest == CGRect(x: 616, y: 776, width: 280, height: 34))
        let line = BoxPlace.frame(at: low, typing: true, textHeight: BoxPlace.lineHeight, screen: screen)
        #expect(line == CGRect(x: 526, y: 776, width: 460, height: 34))
        let up = BoxPlace.frame(at: low, typing: true, textHeight: 48, screen: screen)
        #expect(up.height == 66 && up.maxY == rest.maxY)
        let down = BoxPlace.frame(at: high, typing: true, textHeight: 48, screen: screen)
        #expect(down.height == 66 && down.minY == 63)
        #expect(BoxPlace.frame(at: low, typing: true, textHeight: 4000, screen: screen).height == BoxPlace.maxFieldHeight + 18)
        #expect(BoxPlace.frame(at: CGPoint(x: 186, y: 500), typing: true, textHeight: 16, screen: screen).minX == 8)
        #expect(BoxPlace.textHeight("") == BoxPlace.textHeight("open Safari"))
        #expect(BoxPlace.textHeight("one\n") > BoxPlace.textHeight("one"))
        #expect(BoxPlace.textHeight(String(repeating: "many words ", count: 30)) > 3 * BoxPlace.lineHeight)
    }

    @Test func theCloseButtonShowsOnlyUnderThePointer() {
        let m = BuddyModel()
        m.pillRect = CGRect(x: 100, y: 100, width: 356, height: 34)
        m.hover(pointer: CGPoint(x: 10, y: 10), now: 1)
        #expect(!m.hovering)
        m.hover(pointer: CGPoint(x: 200, y: 110), now: 2)
        #expect(m.hovering)
        m.hover(pointer: CGPoint(x: 200, y: 300), now: 3)
        #expect(!m.hovering)
        var closed = 0
        m.onClose = { closed += 1 }
        m.close()
        #expect(m.closed && closed == 1)
        #expect(BoxControls(live: true).closeTip(busy: false).contains("Live"))
        #expect(BoxControls().closeTip(busy: true).contains("stop"))
    }

    @Test func aCaptionIsMeasuredWhole() {
        #expect(StatusBox.height("Go to the chat tab", wide: false) == 40)
        #expect(StatusBox.height("one\n\ntwo", wide: false) == 76)
    }

    @Test func aTooltipShowsOnceThePointerRestsOnAButton() {
        let m = BuddyModel()
        m.tips = [BoxTip(text: "Open Handsfree", frame: CGRect(x: 100, y: 100, width: 24, height: 24))]
        let on = CGPoint(x: 110, y: 110)
        m.hover(pointer: on, now: 10)
        #expect(m.tip == nil)
        m.hover(pointer: on, now: 10.4)
        #expect(m.tip?.text == "Open Handsfree")
        m.hover(pointer: CGPoint(x: 10, y: 10), now: 10.5)
        #expect(m.tip == nil)
    }

    @Test func aReplyThatCameWhileTheTextWasHiddenIsNotLost() {
        let m = BuddyModel()
        var saved: [Bool] = []
        m.onShowsWords = { saved.append($0) }
        m.toggleWords()
        m.say("It is 4 pm in Lisbon.")
        m.bubble = nil  // its time was up, unseen
        #expect(!m.showsWords && m.missed == "It is 4 pm in Lisbon.")
        m.toggleWords()
        #expect(m.showsWords && m.missed == nil && m.bubble?.text == "It is 4 pm in Lisbon.")
        #expect(saved == [false, true])
        m.toggleWords()
        m.say("Old")
        m.transcript("something new")  // the next request: the old reply is over
        #expect(m.missed == nil)
    }
}
