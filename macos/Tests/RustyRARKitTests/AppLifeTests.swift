import FinderShared
import XCTest
@testable import RustyRARKit

@MainActor final class AppLifeTests: XCTestCase {
    func testQuitsByItselfOnlyWhenNothingIsLeft() {
        let idle = AppLife(startedByRequest: true, isWorking: false, isBusy: false, hasWindow: false, isQuitting: false)
        XCTAssertTrue(idle.quitsByItself)
        for change in [\AppLife.isWorking, \.isBusy, \.hasWindow, \.isQuitting] {
            var life = idle
            life[keyPath: change] = true
            XCTAssertFalse(life.quitsByItself)
        }
        var opened = idle
        opened.startedByRequest = false
        XCTAssertFalse(opened.quitsByItself)
    }

    func testWhatQuittingDoes() {
        var life = AppLife(startedByRequest: false, isWorking: false, isBusy: true, hasWindow: true, isQuitting: false)
        // An open message is no reason to ask.
        XCTAssertEqual(life.quitting, .now)
        life.hasUntold = true
        XCTAssertEqual(life.quitting, .tell)
        life.isWorking = true
        XCTAssertEqual(life.quitting, .ask)
        life.isQuitting = true
        XCTAssertEqual(life.quitting, .isAsking)
    }

    // ---- What arrives while the app quits ----

    private func late(_ urls: [URL]) -> LateURLs {
        var late = LateURLs()
        urls.forEach { late.add($0) { $0.token == "secret" } }
        return late
    }

    func testOnlyTheUserKeepsTheAppRunning() throws {
        let trusted = FinderRequest(command: .test, paths: ["/a"], token: "secret").url
        let file = URL(exactPath: "/a.zip")
        let others = [
            FinderRequest(command: .test, paths: ["/a"]).url,
            FinderRequest(command: .test, paths: ["/a"], token: "wrong").url,
            try XCTUnwrap(URL(string: "rustyrar://run?cmd=nothing")), try XCTUnwrap(URL(string: "https://example.com")),
        ]
        XCTAssertEqual(late(others).urls, [])
        XCTAssertFalse(late(others).keepsAppRunning)
        XCTAssertEqual(late(others + [trusted, file]).urls, [trusted, file])
        XCTAssertTrue(late([trusted]).keepsAppRunning)
        XCTAssertTrue(late([file]).keepsAppRunning)
        // Any web page can open this one.
        XCTAssertEqual(late([FinderRequest.prepareURL]).urls, [FinderRequest.prepareURL])
        XCTAssertFalse(late([FinderRequest.prepareURL]).keepsAppRunning)
    }

    func testLateURLsAreLimited() {
        let files = (0..<5000).map { URL(exactPath: "/\($0)") }
        XCTAssertEqual(late(files).urls, Array(files.prefix(LateURLs.limit)))
        // Nor can many of these keep out what the user wants.
        let prepares = Array(repeating: FinderRequest.prepareURL, count: 5000)
        XCTAssertEqual(late(prepares + [files[0]]).urls, [FinderRequest.prepareURL, files[0]])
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
