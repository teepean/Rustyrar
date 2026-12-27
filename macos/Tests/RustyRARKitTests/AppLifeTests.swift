import XCTest
@testable import RustyRARKit

@MainActor final class AppLifeTests: XCTestCase {
    func testQuitsByItselfOnlyWhenNothingIsLeft() {
        let idle = AppLife(startedByRequest: true, hasWork: false, hasWindow: false, isQuitting: false)
        XCTAssertTrue(idle.quitsByItself)
        for change in [\AppLife.hasWork, \.hasWindow, \.isQuitting] {
            var life = idle
            life[keyPath: change] = true
            XCTAssertFalse(life.quitsByItself)
        }
        var opened = idle
        opened.startedByRequest = false
        XCTAssertFalse(opened.quitsByItself)
    }

    func testTurnsAreInOrder() async {
        let turns = Turns()
        var order: [Int] = []
        await turns.take()
        let others = (1...3).map { number in
            Task {
                await turns.take()
                order.append(number)
                await Task.yield()
                order.append(-number)
                turns.give()
            }
        }
        for _ in 1...20 { await Task.yield() }
        XCTAssertEqual(order, [])
        turns.give()
        for task in others { await task.value }
        XCTAssertEqual(order, [1, -1, 2, -2, 3, -3])
        // Free again.
        await turns.take()
    }
}
