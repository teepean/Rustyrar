import FinderShared
import XCTest
@testable import RustyRARKit

final class ModelsTests: XCTestCase {
    private struct Reply<Value: Codable>: Codable { let ok: Value }

    /// The example with this name in the header of the engine.
    private func example(_ name: String) throws -> Data {
        let header = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CRustyRAR/include/rustyrar.h").standardizedFileURL
        let lines = try String(contentsOf: header, encoding: .utf8).components(separatedBy: "\n")
        let start = " *   \(name): "
        let line = try XCTUnwrap(lines.first { $0.hasPrefix(start) }, name)
        return Data(line.dropFirst(start.count).utf8)
    }

    /// Reads the example and writes it again: all fields must be there, with their names.
    private func check<T: Codable>(_ type: T.Type, _ name: String, line: UInt = #line) throws {
        let data = try example(name)
        let again = try JSONEncoder().encode(JSONDecoder().decode(type, from: data))
        XCTAssertEqual(try plain(again), try plain(data), name, line: line)
    }

    /// Without the fields that are null, because those can be left out.
    private func plain(_ data: Data) throws -> NSObject {
        func clean(_ value: Any) -> Any {
            if let object = value as? [String: Any] {
                return object.filter { !($0.value is NSNull) }.mapValues(clean)
            }
            return (value as? [Any])?.map(clean) ?? value
        }
        return try XCTUnwrap(clean(JSONSerialization.jsonObject(with: data)) as? NSObject)
    }

    func testTheExamplesOfTheHeader() throws {
        try check(ArchiveRequest.self, "list request")
        try check(Reply<ArchiveListing>.self, "list reply")
        try check(ExtractRequest.self, "extract request")
        try check(Reply<OperationSummary>.self, "extract reply")
        try check(CreateRequest.self, "create request")
        try check(Reply<OperationSummary>.self, "create reply")
        try check(ArchiveRequest.self, "test request")
        try check(Reply<TestSummary>.self, "test reply")
        try check(EntryRequest.self, "extract_entry request")
        try check(Reply<ExtractedEntry>.self, "extract_entry reply")
        try check(ChecksumRequest.self, "checksum request")
        try check(Reply<[FileChecksums]>.self, "checksum reply")
        try check(DefaultsRequest.self, "sevenz_defaults request")
        try check(Reply<SevenZAdvanced>.self, "sevenz_defaults reply")
        try check(DestinationRequest.self, "destination request")
        try check(Reply<DestinationReply>.self, "destination reply")
        try check(ProgressEvent.self, "event")
    }

    /// Results of a test from before and after the engine tells what it has left out.
    func testATestWithAndWithoutNotes() throws {
        let start = #"{"archivePath":"/x/a.iso","format":"iso","filesTested":1,"bytesVerified":5,"elapsedMs":1,"ok":true"#
        func skipped(_ rest: String) throws -> [SkippedEntry]? { try JSONDecoder().decode(TestSummary.self, from: Data((start + rest + "}").utf8)).skipped }
        XCTAssertNil(try skipped(""))
        XCTAssertEqual(try skipped(#","skipped":[]"#), [])
        XCTAssertEqual(try skipped(#","skipped":[{"path":"a.iso","reason":"why"}]"#), [SkippedEntry(path: "a.iso", reason: "why")])
    }

    /// As in `libarchive_fmt.rs`.
    func testPartsOfADiscImageThatWereNotRead() {
        func parts(_ label: String) -> [UnreadPart] {
            var listing = listing(URL(exactPath: "/x/a.iso"))
            listing.formatLabel = label
            return listing.unreadParts
        }
        XCTAssertEqual(parts("ISO"), [])
        XCTAssertEqual(parts("RAR • 3 volumes"), [])
        XCTAssertEqual(parts("ISO • without its UDF part"), [.udf])
        XCTAssertEqual(parts("ISO • without its Rock Ridge part"), [.rockRidge])
        XCTAssertEqual(parts("ISO • without its UDF part • without its Rock Ridge part"), [.udf, .rockRidge])
        XCTAssertEqual(parts("ISO • without its HFS part"), [.other])
    }

    func testHugeNumbers() throws {
        var text = String(decoding: try example("list reply"), as: UTF8.self)
        text = text.replacingOccurrences(of: "\"totalUncompressed\": 10", with: "\"totalUncompressed\": 18446744073709551615")
        let reply = try JSONDecoder().decode(Reply<ArchiveListing>.self, from: Data(text.utf8))
        XCTAssertEqual(reply.ok.totalUncompressed, .max)
        XCTAssertEqual(reply.ok.entries.map(\.linkKind), [nil, .symbolic])
        XCTAssertEqual(reply.ok.unsafeCount, 1)
    }

    func testPathsKeepTheirBytes() throws {
        for path in ["/x/\u{E4}", "/x/a\u{308}"] {
            let request = CreateRequest(inputs: [URL(exactPath: path)], outputPath: URL(exactPath: path), format: .zip)
            let read = try JSONDecoder().decode(CreateRequest.self, from: JSONEncoder().encode(request))
            XCTAssertEqual(Array(read.outputPath.exactPath.utf8), Array(path.utf8))
            XCTAssertEqual(Array(read.inputs[0].exactPath.utf8), Array(path.utf8))
        }
    }

    func testPasswordsAreNotInDescriptions() {
        let extract = ExtractRequest(archivePath: URL(exactPath: "/a.zip"), target: .here, password: "hunter2")
        let create = CreateRequest(inputs: [], outputPath: URL(exactPath: "/a.7z"), format: .sevenZ, password: "hunter2")
        for work in [JobWork.extract(extract), .create(create, thenEmail: false)] {
            let job = Job(work: work)
            var dumped = ""
            dump(job, to: &dumped)
            for text in ["\(job)", String(reflecting: job), String(describing: work), dumped] {
                XCTAssertFalse(text.contains("hunter2"), text)
            }
        }
        var dumped = ""
        dump(ArchiveRequest(path: URL(exactPath: "/a"), password: "hunter2"), to: &dumped)
        XCTAssertFalse(dumped.contains("hunter2"))
        XCTAssertEqual(extract.password, "hunter2")
    }

    func testMessages() {
        XCTAssertEqual(EngineError(code: "invalid_password", message: "incorrect password").userText,
                       "Wrong password, or the archive is damaged.\nincorrect password")
        XCTAssertEqual(EngineError(code: "damaged", message: "bad block").userText,
                       "The archive is damaged.\nbad block")
        XCTAssertEqual(EngineError(code: "something new", message: "").userText, "Something went wrong.")
        let error: Error = EngineError(code: "damaged", message: "x")
        XCTAssertEqual(error.localizedDescription, "The archive is damaged.\nx")
    }
}

/// The listing of an engine with and without the newer fields.
final class ListingFieldsTests: XCTestCase {
    private func decode(_ entryFields: String, _ listingFields: String) throws -> ArchiveListing {
        let json = """
            {"archivePath": "/tmp/a.tar", "format": "tar", "formatLabel": "TAR", "archiveSize": 150, "volumeCount": 1,
             "totalUncompressed": 5, "totalCompressed": 7, "entryCount": 1, "folderCount": 0, "hasEncryptedEntries": false,
             "entries": [{"path": "d/a", "name": "a", "parent": "d", "isDir": false, "size": 5, "compressedSize": null,
                          "ratio": null, "modified": null, "encrypted": false, "method": "TAR", "crc32": null\(entryFields)}]
             \(listingFields)}
            """
        return try JSONDecoder().decode(ArchiveListing.self, from: Data(json.utf8))
    }

    func testWithoutTheNewFields() throws {
        let listing = try decode("", "")
        XCTAssertEqual(listing.entries[0].knownSize, 5)
        XCTAssertNil(listing.entries[0].linkKind)
        XCTAssertNil(listing.entries[0].linkTarget)
        XCTAssertFalse(listing.hasUnknownSizes)
        XCTAssertEqual(listing.unsafeCount, 0)
        XCTAssertEqual(listing.unsafePaths, [])
    }

    func testWithTheNewFields() throws {
        let listing = try decode(", \"sizeUnknown\": true, \"linkKind\": \"symbolic\", \"linkTarget\": \"../b\"",
                                 ", \"sizesIncomplete\": true, \"unsafeEntries\": [\"../x\", \"/abs\"], \"unsafeEntryCount\": 1234")
        XCTAssertNil(listing.entries[0].knownSize)
        XCTAssertEqual(listing.entries[0].linkKind, .symbolic)
        XCTAssertEqual(listing.entries[0].linkTarget, "../b")
        XCTAssertTrue(listing.hasUnknownSizes)
        XCTAssertEqual(listing.unsafePaths, ["../x", "/abs"])
        XCTAssertEqual(listing.unsafeCount, 1234)
    }

    /// RAR has 2^63 - 1 for a size that it does not know, and the sum has all of them in it.
    func testPlaceholdersAreNeverUsed() throws {
        let open = UInt64(Int64.max)
        let entries = (0..<3).map { #"{"path": "\#($0)", "name": "\#($0)", "parent": "", "isDir": false, "size": \#(open), "sizeUnknown": true, "encrypted": false, "method": "RAR"}"# }
            + [#"{"path": "k", "name": "k", "parent": "", "isDir": false, "size": 7, "sizeUnknown": false, "encrypted": false, "method": "RAR"}"#]
        for sum in [open * 2, .max] {
            let json = """
                {"archivePath": "/tmp/a.rar", "format": "rar", "formatLabel": "RAR", "archiveSize": 1, "volumeCount": 1,
                 "totalUncompressed": \(sum), "totalCompressed": 7, "entryCount": 4, "folderCount": 0, "hasEncryptedEntries": false,
                 "sizesIncomplete": true, "entries": [\(entries.joined(separator: ", "))]}
                """
            let listing = try JSONDecoder().decode(ArchiveListing.self, from: Data(json.utf8))
            let tree = EntryTree(entries: listing.entries)
            XCTAssertEqual(tree.size, TotalSize(known: 7, isComplete: false))
            XCTAssertEqual(tree.sorted(by: .size, ascending: true).roots.first?.name, "k")
            XCTAssertEqual(tree.roots.filter { $0.text(for: .size).isEmpty }.count, 3)
            let need = SpaceNeed(listing, selected: [])
            XCTAssertEqual(need.bytes, 7)
            XCTAssertNil(need.warning(free: 7))
        }
        // Known sizes can be absurd too.
        var sum = TotalSize(known: .max)
        sum.add(TotalSize(known: .max))
        XCTAssertEqual(sum.known, .max)
    }

    func testOtherValues() throws {
        let listing = try decode(", \"sizeUnknown\": null, \"linkKind\": \"hard\", \"linkTarget\": null",
                                 ", \"sizesIncomplete\": null, \"unsafeEntries\": [\"../x\"], \"unsafeEntryCount\": null")
        XCTAssertEqual(listing.entries[0].linkKind, .hard)
        XCTAssertEqual(listing.entries[0].knownSize, 5)
        XCTAssertEqual(listing.unsafeCount, 1)
        // A kind that is newer than this app is still a link.
        XCTAssertEqual(try decode(", \"linkKind\": \"junction\"", "").entries[0].linkKind, .other)
        // An entry tells it, even if the listing does not.
        XCTAssertTrue(try decode(", \"sizeUnknown\": true", "").hasUnknownSizes)
    }
}
