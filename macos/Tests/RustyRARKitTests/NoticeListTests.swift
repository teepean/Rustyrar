import XCTest
@testable import RustyRARKit

final class NoticeListTests: XCTestCase {
    private func list(_ messages: [(String, Bool)]) -> NoticeList {
        var list = NoticeList()
        for (text, isTrusted) in messages { _ = list.add(text, isTrusted: isTrusted) }
        return list
    }

    func testOthersNeverReplaceOurOwn() {
        XCTAssertEqual(list([("ours", true), ("other", false)]).texts, ["ours"])
        XCTAssertEqual(list([("other", false), ("ours", true)]).texts, ["ours"])
        XCTAssertEqual(list([("other", false), ("newer", false)]).texts, ["newer"])
        XCTAssertEqual(list([("one", true), ("other", false), ("two", true)]).texts, ["one", "two"])
    }

    func testTellsWhetherSomethingChanged() {
        var list = NoticeList()
        XCTAssertTrue(list.add("other", isTrusted: false))
        XCTAssertFalse(list.add("other", isTrusted: false))
        XCTAssertTrue(list.add("ours", isTrusted: true))
        XCTAssertFalse(list.add("other", isTrusted: false))
        // The same thing once is enough.
        XCTAssertFalse(list.add("ours", isTrusted: true))
        XCTAssertEqual(list.texts, ["ours"])
        // Even if the text is the same, ours can no longer be replaced.
        list = self.list([("same", false), ("same", true), ("other", false)])
        XCTAssertEqual(list.texts, ["same"])
    }

    func testIsLimited() {
        let list = list((0..<500).map { ("\($0)", true) })
        XCTAssertEqual(list.texts.count, NoticeList.limit)
        XCTAssertEqual(list.texts.last, "499")
    }
}
