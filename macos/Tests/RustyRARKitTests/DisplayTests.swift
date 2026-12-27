import XCTest
@testable import RustyRARKit

final class DisplayTests: XCTestCase {
    private func node(_ path: String, _ change: (inout ArchiveEntry) -> Void = { _ in }) -> EntryNode {
        var entry = entry(path)
        change(&entry)
        return EntryTree(entries: [entry]).roots[0]
    }

    func testNamesStayOnOneLineAndInOrder() {
        for mark in ["\n", "\r", "\u{2028}", "\u{202E}", "\u{2066}", "\u{200E}", "\u{200F}", "\u{61C}", "\t", "\u{0}"] {
            XCTAssertEqual(displayName("a\(mark)gpj.exe"), "a gpj.exe", "\(mark.unicodeScalars)")
        }
        // Emoji and Persian need their joiners.
        XCTAssertEqual(displayName("👩‍💻 می\u{200C}خواهم"), "👩‍💻 می\u{200C}خواهم")
    }

    func testLongNamesAreCutInTheMiddle() {
        let name = displayName(String(repeating: "x", count: 100_000) + ".exe")
        XCTAssertLessThan(name.unicodeScalars.count, 500)
        XCTAssertTrue(name.hasPrefix("xxx") && name.hasSuffix(".exe") && name.contains("…"))
        // One character, but very many marks.
        XCTAssertLessThan(displayName("a" + String(repeating: "\u{301}", count: 100_000)).unicodeScalars.count, 500)
    }

    func testAGapDoesNotHideTheEnd() {
        for blank in [" ", "\u{A0}", "\u{3000}", "\u{2800}", "\u{3164}", "\t", " \u{200B}"] {
            XCTAssertEqual(displayName("invoice.pdf" + String(repeating: blank, count: 300) + ".command"), "invoice.pdf … .command")
        }
        XCTAssertEqual(displayName("a   b"), "a   b")
        // Its marks have no width, and there are more than three.
        XCTAssertEqual(displayName("🏴󠁧󠁢󠁥󠁮󠁧󠁿.txt"), "🏴󠁧󠁢󠁥󠁮󠁧󠁿.txt")
    }

    func testLinksShowTheirTarget() {
        XCTAssertEqual(node("l") { $0.linkKind = .symbolic; $0.linkTarget = "../a\nb" }.displayName, "l → ../a b")
        XCTAssertEqual(node("l") { $0.linkKind = .hard }.displayName, "l → link")
        XCTAssertEqual(node("l").displayName, "l")
    }

    func testWhatIsNotKnownIsEmpty() {
        let bare = node("a") { $0.sizeUnknown = true; $0.size = 1004; $0.ratio = 0 }
        for column in SortKey.allCases where column != .name { XCTAssertEqual(bare.text(for: column), "", "\(column)") }
        XCTAssertEqual(bare.spokenText, "a, File, unknown size")
        let full = node("a.txt") { $0.compressedSize = 0; $0.ratio = 12.4; $0.crc32 = 255; $0.method = "LZMA"; $0.modified = "2026-12-27 10:00:00" }
        XCTAssertEqual(full.text(for: .crc), "000000FF")
        XCTAssertEqual(full.text(for: .ratio), "12%")
        XCTAssertEqual(full.text(for: .packed), sizeText(0))
        XCTAssertTrue(full.text(for: .modified).contains("2026"))
        XCTAssertEqual(dateText("no\ndate"), "no date")
        let folder = EntryTree(entries: [entry("d/a")]).roots[0]
        XCTAssertEqual(folder.spokenText, "d, Folder")
        for column in [SortKey.packed, .modified, .ratio, .crc, .method] { XCTAssertEqual(folder.text(for: column), "") }
    }

    func testStatus() {
        XCTAssertEqual(statusText(items: 1, size: .init(known: 5)), "1 item, " + sizeText(5))
        XCTAssertEqual(statusText(items: 128, size: .init(known: 240_000_000, isComplete: false)), "128 items, at least " + sizeText(240_000_000))
        XCTAssertEqual(statusText(items: 2, size: .init(known: 0, isComplete: false)), "2 items")
        XCTAssertEqual(statusText(items: 0, size: .init()), "0 items, " + sizeText(0))
    }
}
