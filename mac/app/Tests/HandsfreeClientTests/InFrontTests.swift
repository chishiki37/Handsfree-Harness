import Testing
@testable import HandsfreeClient

/// Handsfree's own window can be the active one (Live was switched on there):
/// a request is still about the app behind it.
struct InFrontTests {
    private func pick(_ front: Int32?, _ menuBar: Int32?) -> Int32? {
        Apps.chooseInFront(front, menuBar: { menuBar }, own: 1, pid: { $0 })
    }

    @Test func theActiveAppIsInFront() { #expect(pick(7, 9) == 7) }
    @Test func behindHandsfreeIsTheAppWithTheMenuBar() { #expect(pick(1, 9) == 9) }
    @Test func neverHandsfreeItself() {
        #expect(pick(1, 1) == nil)
        #expect(pick(1, nil) == nil)
    }
}
