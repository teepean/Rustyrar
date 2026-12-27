@testable import FinderShared
import XCTest

private func file(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: false) }
private func folder(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

private func menu(_ urls: [URL], folders: [URL] = [], settings: FinderMenuSettings = FinderMenuSettings()) -> [MenuNode] {
    menuModel(for: urls, isDirectory: { folders.contains($0) }, settings: settings)
}

private func item(_ title: String, _ command: FinderCommand, _ checksum: ChecksumKind? = nil) -> MenuNode {
    .item(title: title, command: command, checksum: checksum)
}

private let checksumMenu = MenuNode.submenu(title: "CRC SHA", children: [
    item("CRC-32", .checksum, .crc32),
    item("MD5", .checksum, .md5),
    item("SHA-1", .checksum, .sha1),
    item("SHA-256", .checksum, .sha256),
    item("SHA-512", .checksum, .sha512),
    item("All", .checksum),
])

private func compressItems(_ name: String) -> [MenuNode] {
    [
        item("Add to Archive…", .add),
        item("Compress and Email…", .email),
        item("Add to \"\(name).7z\"", .add7z),
        item("Compress to \"\(name).7z\" and Email", .email7z),
        item("Add to \"\(name).zip\"", .addZip),
        item("Compress to \"\(name).zip\" and Email", .emailZip),
    ]
}

/// The commands of all items, in order.
private func commands(_ nodes: [MenuNode]) -> [FinderCommand] {
    nodes.flatMap { node -> [FinderCommand] in
        switch node {
        case let .item(_, command, _): return [command]
        case .separator: return []
        case let .submenu(_, children): return commands(children)
        }
    }
}

private func titles(_ nodes: [MenuNode]) -> [String] {
    nodes.flatMap { node -> [String] in
        switch node {
        case let .item(title, _, _): return [title]
        case .separator: return ["-"]
        case let .submenu(title, children): return [title] + titles(children)
        }
    }
}

private func assertSeparatorsAreClean(_ nodes: [MenuNode], file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNotEqual(nodes.first, .separator, "leading separator", file: file, line: line)
    XCTAssertNotEqual(nodes.last, .separator, "trailing separator", file: file, line: line)
    for (a, b) in zip(nodes, nodes.dropFirst()) {
        XCTAssertFalse(a == .separator && b == .separator, "doubled separator", file: file, line: line)
    }
    for case let .submenu(_, children) in nodes {
        XCTAssertFalse(children.isEmpty, "empty submenu", file: file, line: line)
        assertSeparatorsAreClean(children, file: file, line: line)
    }
}

private let extractCommands: Set<FinderCommand> = [.open, .extractFiles, .extractHere, .extractToFolder, .test]

final class MenuModelTests: XCTestCase {
    func testSingleArchiveMenuMatchesSpec() {
        let expected: [MenuNode] = [
            .submenu(title: "RustyRAR", children: [
                item("Open Archive", .open),
                item("Extract Files…", .extractFiles),
                item("Extract Here", .extractHere),
                item("Extract to \"holiday/\"", .extractToFolder),
                item("Test Archive", .test),
                .separator,
            ] + compressItems("holiday")),
            checksumMenu,
        ]
        XCTAssertEqual(menu([file("/Users/x/Stuff/holiday.zip")]), expected)
    }

    func testPlainFilesHaveNoExtractItems() {
        XCTAssertEqual(menu([file("/Users/x/Stuff/notes.txt")]), [
            .submenu(title: "RustyRAR", children: compressItems("notes")),
            checksumMenu,
        ])
    }

    func testFolderNamedLikeAnArchiveIsNotOne() {
        // The URL itself does not say it is a folder; only `isDirectory` does.
        let url = file("/Users/x/Stuff/old.zip")
        XCTAssertEqual(menu([url], folders: [url]), [
            .submenu(title: "RustyRAR", children: compressItems("old.zip")),
            checksumMenu,
        ])
    }

    func testMixedSelectionHasNoExtractItems() {
        let nodes = menu([file("/a/Stuff/one.zip"), file("/a/Stuff/notes.txt")])
        XCTAssertEqual(nodes, [.submenu(title: "RustyRAR", children: compressItems("Stuff")), checksumMenu])
    }

    func testSeveralArchivesHaveNoOpenItem() {
        XCTAssertEqual(menu([file("/a/Stuff/one.zip"), file("/a/Stuff/two.rar")]), [
            .submenu(title: "RustyRAR", children: [
                item("Extract Files…", .extractFiles),
                item("Extract Here", .extractHere),
                item("Extract to \"*/\"", .extractToFolder),
                item("Test Archive", .test),
                .separator,
            ] + compressItems("Stuff")),
            checksumMenu,
        ])
    }

    func testEmptySelectionGivesNoMenu() {
        XCTAssertEqual(menu([]), [])
    }

    func testDisabledItemsAndEmptyGroupsVanish() {
        let archive = [file("/a/holiday.zip")]
        // Every combination of turned-off commands, with and without the submenu.
        let all = FinderCommand.allCases
        for mask in 0..<(1 << all.count) {
            let enabled = Set(all.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element))
            for useSubmenu in [true, false] {
                let nodes = menu(archive, settings: FinderMenuSettings(enabled: enabled, useSubmenu: useSubmenu))
                assertSeparatorsAreClean(nodes)
                XCTAssertEqual(Set(commands(nodes)), enabled)
            }
        }

        let onlyCompress = menu(archive, settings: FinderMenuSettings(enabled: [.addZip]))
        XCTAssertEqual(onlyCompress, [
            .submenu(title: "RustyRAR", children: [item("Add to \"holiday.zip\"", .addZip)]),
        ])
        XCTAssertEqual(menu(archive, settings: FinderMenuSettings(enabled: [.checksum])), [checksumMenu])
    }

    func testEverythingOffGivesNoMenu() {
        for useSubmenu in [true, false] {
            let settings = FinderMenuSettings(enabled: [], useSubmenu: useSubmenu)
            XCTAssertEqual(menu([file("/a/holiday.zip")], settings: settings), [])
        }
        // Only extract items are on, and nothing to extract.
        let settings = FinderMenuSettings(enabled: extractCommands)
        XCTAssertEqual(menu([file("/a/notes.txt")], settings: settings), [])
    }

    func testWithoutSubmenuItemsAreTopLevel() {
        let nodes = menu([file("/a/holiday.zip")], settings: FinderMenuSettings(useSubmenu: false))
        XCTAssertEqual(nodes, [
            item("Open Archive", .open),
            item("Extract Files…", .extractFiles),
            item("Extract Here", .extractHere),
            item("Extract to \"holiday/\"", .extractToFolder),
            item("Test Archive", .test),
            .separator,
        ] + compressItems("holiday") + [checksumMenu])
    }

    /// The same pairs as the engine's `archive_folder_stem` is tested with.
    func testExtractFolderNameDropsTheWholeSuffix() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .appendingPathComponent("../../../../crates/rustyrar-core/tests/fixtures/folder_names.json")
            .standardized
        let cases = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: fixture))
        XCTAssertFalse(cases.isEmpty)
        for pair in cases {
            let found = archiveFolderStem(URL(exactPath: "/a/\(pair[0])"))
            XCTAssertEqual(Array(found.utf8), Array(pair[1].utf8), "\(pair[0].debugDescription): \(found.debugDescription)")
        }
        XCTAssertTrue(titles(menu([file("/a/...zip")])).contains("Extract to \"archive/\""))
    }

    /// The engine's own names for these are longer, so they are not in the shared list; see `RustEngine`.
    func testGzipAndBz() {
        for (name, folder) in [("notes.txt.gzip", "notes.txt"), ("notes.txt.bz", "notes.txt"), ("photos.tar.gzip", "photos"), ("photos.tar.bz", "photos"),
                               ("Photos.TAR.GZIP", "Photos"), ("...gzip", "archive")] {
            let shown = menu([file("/a/" + name)])
            XCTAssertTrue(titles(shown).contains("Extract to \"\(folder)/\""), name)
            XCTAssertEqual(Array(commands(shown).prefix(5)), [.open, .extractFiles, .extractHere, .extractToFolder, .test], name)
        }
    }

    func testTitlesReplaceControlCharacters() {
        let url = file("/a/one\ntwo\r\nthree\tfour\u{2028}five\u{202E}six.zip")
        for title in titles(menu([url])) {
            for scalar in title.unicodeScalars {
                XCTAssertFalse(["\n", "\r", "\t", "\u{2028}", "\u{202E}"].contains(scalar), title.debugDescription)
            }
        }
        XCTAssertTrue(titles(menu([url])).contains("Extract to \"one two  three four five six/\""))
    }

    func testTitlesShortenLongNamesInTheMiddle() {
        let name = "start-" + String(repeating: "x", count: 200) + "-end"
        let url = file("/a/\(name).zip")
        let all = titles(menu([url]))
        let extract = all.first { $0.hasPrefix("Extract to ") }!
        XCTAssertTrue(extract.hasPrefix("Extract to \"start-"), extract)
        XCTAssertTrue(extract.hasSuffix("-end/\""), extract)
        XCTAssertTrue(extract.contains("…"))
        XCTAssertLessThanOrEqual(extract.count, 55)
        // The extension stays readable.
        XCTAssertTrue(all.contains { $0.hasSuffix("-end.7z\"") })
    }

    func testTitlesKeepOrdinaryNames() {
        let name = "Päivän kuvat 🎉 👨‍👩‍👧 (2026) & co."
        XCTAssertTrue(titles(menu([file("/a/\(name).zip")])).contains("Extract to \"\(name)/\""))
    }

    // ---- For Settings ----

    func testItemsForSettings() {
        let items = menuItems(named: "name")
        XCTAssertEqual(items.map(\.command), FinderCommand.allCases)
        XCTAssertEqual(items.map(\.title), [
            "Open Archive", "Extract Files…", "Extract Here", "Extract to \"name/\"", "Test Archive",
            "Add to Archive…", "Compress and Email…", "Add to \"name.7z\"", "Compress to \"name.7z\" and Email", "Add to \"name.zip\"",
            "Compress to \"name.zip\" and Email", "CRC SHA",
        ])
    }

    /// Then the extension gives Finder no menu.
    func testNothingIsLeft() {
        for useSubmenu in [true, false] {
            XCTAssertEqual(menu([file("/a.zip")], settings: FinderMenuSettings(enabled: [], useSubmenu: useSubmenu)), [])
        }
    }
}
