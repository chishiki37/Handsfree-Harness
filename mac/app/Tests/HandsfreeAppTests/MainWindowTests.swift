import AppKit
import SwiftUI
import Testing
@testable import HandsfreeApp

private func sampleState(_ suite: String) throws -> (AppState, UserDefaults) {
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.chatgptSignIn = .missing
    state.status = .connected
    state.tasks = []
    state.recordReadiness = { _ in }
    return (state, store)
}

/// Every page and every part of Settings opens in the same window, at the
/// same size: none of them asks for more room than the window has.
@MainActor
@Test func everyPageFitsTheOneWindow() throws {
    _ = NSApplication.shared
    let suite = "ai.handsfree.main-window-tests"
    let (state, store) = try sampleState(suite)
    defer { store.removePersistentDomain(forName: suite) }
    let window = AppWindows.make("main", state: state)
    defer { window.orderOut(nil) }
    let size = window.frame.size
    for page in MainPage.allCases {
        state.page = page
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.frame.size == size, "\(page.rawValue)")
    }
    for pane in SettingsView.Pane.allCases {
        state.settingsPane = pane
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.frame.size == size, "\(pane.rawValue)")
    }
}

/// A command typed in the bar is asked like one from Home, and what is being
/// written on Home is left alone.
@MainActor
@Test func aCommandFromTheBarLeavesTheDraftOnHome() throws {
    let suite = "ai.handsfree.bar-tests"
    let (state, store) = try sampleState(suite)
    defer { store.removePersistentDomain(forName: suite) }
    state.readPermissions = { .init(screenRecording: false, accessibility: false, microphone: .allowed) }
    state.draft = "half a request"
    #expect(!state.askFromBox("open Safari"), "a missing permission: it stays in the bar")
    #expect(!state.askFromBox("   "))
    #expect(state.draft == "half a request")
}

@MainActor
@Test func aClosedBarIsBackWhenHandsfreeIsUsed() throws {
    let suite = "ai.handsfree.bar-close-tests"
    let (state, store) = try sampleState(suite)
    defer { store.removePersistentDomain(forName: suite) }
    state.readPermissions = { .init(screenRecording: false, accessibility: false, microphone: .allowed) }
    state.overlay.model.onClose = { state.closeBox() }
    #expect(state.barShown)
    state.setBar(false)
    #expect(state.overlay.model.closed && !state.barShown)
    state.ask("open Safari")
    #expect(!state.overlay.model.closed && state.barShown)
    // Off in Settings stays off, until the switch on Home turns it on.
    state.showBuddy = false
    state.reopenBox()
    #expect(!state.barShown)
    state.setBar(true)
    #expect(state.barShown && state.showBuddy)
}

/// Home has room for a few steps only: always the one it is at.
@MainActor
@Test func homeShowsTheStepItIsAt() {
    let steps = (1...12).map { Step(id: String($0), line: "", text: "", status: $0 < 6 ? .done : $0 == 6 ? .active : .todo) }
    #expect(HomeView.latest(steps, 4).map(\.id) == ["4", "5", "6", "7"])
    #expect(HomeView.latest(steps, 1).map(\.id) == ["6"])
    #expect(HomeView.latest(steps, 10).map(\.id) == ["1", "2", "3", "4", "5", "6", "7"])
    #expect(HomeView.latest([], 4).isEmpty)
}
