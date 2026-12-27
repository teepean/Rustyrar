import XCTest
@testable import RustyRARKit

func entry(_ path: String, _ size: UInt64 = 1, isDir: Bool = false, modified: String? = nil) -> ArchiveEntry {
    let slash = path.lastIndex(of: "/")
    return ArchiveEntry(path: path, name: slash.map { String(path[path.index(after: $0)...]) } ?? path,
                        parent: slash.map { String(path[..<$0]) } ?? "", isDir: isDir, size: size, modified: modified)
}

final class EntryTreeTests: XCTestCase {
    /// A RAR can call a link a folder too.
    func testALinkThatIsCalledAFolder() throws {
        var link = entry("d/link", 0, isDir: true)
        link.linkKind = .symbolic
        let tree = EntryTree(entries: [entry("d", 0, isDir: true), link, entry("d/a", 3)])
        let node = try XCTUnwrap(tree.allNodes.first { $0.name == "link" })
        XCTAssertEqual(node.kind, .link)
        XCTAssertFalse(node.isFolder)
        XCTAssertEqual(tree.path(of: node), "d/link")
        XCTAssertEqual(tree.size(of: tree.roots[0]).known, 3)
    }

    private func tree(_ paths: String...) -> EntryTree { EntryTree(entries: paths.map { entry($0) }) }

    /// Every row, with its depth as spaces.
    private func rows(_ tree: EntryTree) -> [String] {
        var rows: [String] = []
        var open = tree.roots.reversed().map { ($0, 0) }
        while let (node, depth) = open.popLast() {
            rows.append(String(repeating: " ", count: depth) + node.name + (node.isFolder ? "/" : ""))
            open += tree.children(of: node).reversed().map { ($0, depth + 1) }
        }
        return rows
    }

    func testMissingParentsAreCreated() throws {
        let tree = tree("a/b/c.txt", "a/d.txt")
        XCTAssertEqual(rows(tree), ["a/", " b/", "  c.txt", " d.txt"])
        let b = try XCTUnwrap(tree.children(of: tree.roots[0]).first)
        XCTAssertNil(b.entry)
        XCTAssertEqual(tree.path(of: b), "a/b")
        XCTAssertEqual(tree.parent(of: b), tree.roots[0])
        XCTAssertNil(tree.parent(of: tree.roots[0]))
    }

    func testAFolderThatComesAfterItsContents() {
        let tree = EntryTree(entries: [entry("a/b"), entry("a", 0, isDir: true, modified: "2026-01-01 00:00:00"),
                                       entry("a", 0, isDir: true)])
        XCTAssertEqual(rows(tree), ["a/", " b"])
        XCTAssertEqual(tree.roots[0].entry?.modified, "2026-01-01 00:00:00")
        XCTAssertEqual(tree.count, 2)
    }

    func testHiddenMacFiles() {
        let tree = EntryTree(entries: [entry("a.txt", 5), entry("__MACOSX", isDir: true), entry("__MACOSX/._a.txt", 7),
                                       entry(".DS_Store", 9), entry("d/.DS_Store", 9), entry("d/b", 6)])
        XCTAssertEqual(rows(tree), ["d/", " b", "a.txt"])
        XCTAssertEqual(tree.size, .init(known: 11, isComplete: true))
        XCTAssertTrue(tree.hidesSomething)
    }

    func testSortFoldersFirst() {
        let tree = tree("b10.txt", "b2.txt", "z/x", "A.txt", "c/x")
        XCTAssertEqual(tree.roots.map(\.name), ["c", "z", "A.txt", "b2.txt", "b10.txt"])
        XCTAssertEqual(tree.sorted(by: .name, ascending: false).roots.map(\.name), ["z", "c", "b10.txt", "b2.txt", "A.txt"])
    }

    func testSortByOtherColumns() {
        var unknown = entry("unknown", 0)
        unknown.sizeUnknown = true
        let tree = EntryTree(entries: [entry("d/x"), entry("big", 30, modified: "2025-01-01 00:00:00"), unknown,
                                       entry("small", 2, modified: "2026-01-01 00:00:00"), entry("also small", 2)])
        func names(_ key: SortKey, _ ascending: Bool) -> [String] { tree.sorted(by: key, ascending: ascending).roots.map(\.name) }
        // What is not known comes last both ways, and equal ones are by name.
        XCTAssertEqual(names(.size, true), ["d", "also small", "small", "big", "unknown"])
        XCTAssertEqual(names(.size, false), ["d", "big", "also small", "small", "unknown"])
        XCTAssertEqual(names(.modified, true), ["d", "big", "small", "also small", "unknown"])
        XCTAssertEqual(names(.modified, false), ["d", "small", "big", "also small", "unknown"])
        for key in SortKey.allCases {
            XCTAssertEqual(Set(names(key, true)), Set(tree.roots.map(\.name)))
        }
    }

    func testSearchFindsNestedItems() {
        let tree = tree("a/b/Caf\u{E9}.txt", "a/cafes/x", "other")
        XCTAssertEqual(tree.search("cafe").map(\.name), ["cafes", "Caf\u{E9}.txt"])
        XCTAssertEqual(tree.search("cafe").map { tree.path(of: $0) }, ["a/cafes", "a/b/Caf\u{E9}.txt"])
        XCTAssertEqual(tree.search("nothing"), [])
        XCTAssertEqual(tree.search("").count, 0)
        let sorted = EntryTree(entries: [entry("x/a1", 1), entry("y/a2", 2)]).sorted(by: .size, ascending: false)
        XCTAssertEqual(sorted.search("a").map(\.name), ["a2", "a1"])
    }

    func testStrangePaths() {
        let paths = ["../x", "/abs", "same", "same", "both", "both/in", "a//b", "./c", "", "/", "..", "C:\\w", "\u{E4}/1", "a\u{308}/2"]
        let tree = EntryTree(entries: paths.map { entry($0) })
        let names = rows(tree)
        XCTAssertEqual(names.filter { $0 == "same" }.count, 2)
        XCTAssertTrue(names.contains("both") && names.contains("both/"))
        XCTAssertTrue(names.contains("../") && names.contains("//"))
        // Each entry is a row, and keeps its own path.
        XCTAssertEqual(tree.allNodes.compactMap { $0.entry?.path }.count, paths.count)
        // The two forms of the letter are two folders, as the engine compares bytes.
        XCTAssertEqual(names.filter { $0 == "\u{E4}/" }.count, 2)
    }

    /// The names of folders must not fill the memory, and nothing may recurse this deep.
    func testVeryDeepPath() {
        let deep = Array(repeating: "a", count: 30_000).joined(separator: "/")
        let tree = EntryTree(entries: (0..<20).map { entry(deep + "/\($0)") })
        XCTAssertLessThan(tree.count, 600)
        XCTAssertEqual(tree.search("a").count, tree.count)
        let last = tree.allNodes.first { $0.entry?.path.hasSuffix("/7") ?? false }
        XCTAssertEqual(last.map { tree.path(of: $0) }, deep + "/7")
    }

    func testFind() {
        let tree = tree("a/b/c", "a/b", "d")
        XCTAssertEqual(tree.folder(at: "a/b").map { tree.path(of: $0) }, "a/b")
        XCTAssertEqual(tree.folder(at: "a/b")?.isFolder, true)
        XCTAssertNil(tree.folder(at: "a/x"))
        XCTAssertNil(tree.folder(at: "d"))
    }

    func testTopmost() {
        let tree = tree("a/b/c", "a/b/d", "e")
        let all = tree.allNodes
        XCTAssertEqual(tree.topmost(all).map { tree.path(of: $0) }.sorted(), ["a", "e"])
        XCTAssertEqual(tree.topmost(all.filter { !$0.isFolder }).count, 3)
    }

    func testSizes() {
        var unknown = entry("d/u", 1004)
        unknown.sizeUnknown = true
        let tree = EntryTree(entries: [entry("d/a", 5), unknown, entry("b", .max), entry("c", 1)])
        XCTAssertEqual(tree.size(of: tree.roots[0]), .init(known: 5, isComplete: false))
        XCTAssertEqual(tree.size, .init(known: .max, isComplete: false))
        XCTAssertNil(tree.allNodes.first { $0.name == "u" }?.size)
    }

    private func many(_ count: Int) -> [ArchiveEntry] {
        (0..<count).map { entry("folder \($0 % 100)/file \($0 &* 7919 % count).txt", UInt64($0 % 1000)) }
    }

    func testTenThousandEntriesUnderHalfASecond() {
        let entries = many(10_000)
        let start = ContinuousClock.now
        let tree = EntryTree(entries: entries).sorted(by: .size, ascending: false)
        XCTAssertEqual(tree.search("file").count, 10_000)
        let time = ContinuousClock.now - start
        print("10,000 entries: \(time)")
        // With the thread sanitizer, everything takes many times longer.
        let isSlow = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil
        if !isSlow { XCTAssertLessThan(time, .milliseconds(500)) }
        XCTAssertEqual(tree.count, 10_100)
    }

    func testManyInOneFolder() {
        let entries = (0..<200_000).map { entry("file \($0 &* 7919 % 200_000).txt", UInt64($0 % 1000)) }
        var start = ContinuousClock.now
        func lap(_ what: String) {
            print("200,000 entries, \(what): \(ContinuousClock.now - start)")
            start = .now
        }
        let tree = EntryTree(entries: entries)
        lap("build")
        XCTAssertEqual(tree.roots.prefix(3).map(\.name), ["file 0.txt", "file 1.txt", "file 2.txt"])
        _ = tree.sorted(by: .size, ascending: true)
        lap("sort by size")
        XCTAssertEqual(tree.search("9").first?.name, "file 9.txt")
        lap("search")
    }

    func testCancelledWorkStops() async {
        let entries = many(100_000)
        let task = Task.detached { () -> Bool in
            while !Task.isCancelled { await Task.yield() }
            let start = ContinuousClock.now
            do {
                _ = try EntryTree(checking: entries)
                return false
            } catch {
                return error is CancellationError && ContinuousClock.now - start < .seconds(1)
            }
        }
        task.cancel()
        let stopped = await task.value
        XCTAssertTrue(stopped)
    }
}
