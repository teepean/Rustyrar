import FinderShared
import XCTest

final class L10nTests: XCTestCase {
    func testMissingTextFallsBackToTheKey() {
        XCTAssertEqual(L("Extract Here"), "Extract Here")
    }

    func testTranslationComesFromTheBundle() throws {
        // A new folder of our own, removed again by its full path.
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("L10nTests-\(UUID().uuidString).bundle")
        let lproj = folder.appendingPathComponent("en.lproj")
        try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "\"Extract Here\" = \"Pura tähän\";".write(
            to: lproj.appendingPathComponent("Localizable.strings"), atomically: true, encoding: .utf8)
        let bundle = try XCTUnwrap(Bundle(url: folder))
        XCTAssertEqual(L("Extract Here", bundle: bundle), "Pura tähän")
        XCTAssertEqual(L("Test Archive", bundle: bundle), "Test Archive")
    }

    // ---- The files in Resources ----

    private let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The keys in a source, and what is wrong with it. Each key must be one plain text, as nothing else can be found and translated.
    private func scan(_ source: String) -> (keys: Set<String>, problems: [String]) {
        let text = source as NSString, all = NSRange(location: 0, length: text.length)
        func matches(_ pattern: String) -> [NSTextCheckingResult] { try! NSRegularExpression(pattern: pattern).matches(in: source, range: all) }
        func line(_ match: NSTextCheckingResult) -> String { text.substring(with: text.lineRange(for: match.range)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let plain = matches(#"\bL\("((?:[^"\\]|\\["\\nt])+)"(?=[,)])"#)
        let known = Set(plain.map(\.range.location))
        // `func L(` is the function itself. The second one hands it on, as in `map(L)`.
        let others = matches(#"(?<!func )\bL\("#).filter { !known.contains($0.range.location) } + matches(#"[(:,=]\s*L\s*[,)\n]"#)
        let keys = plain.map { match in
            text.substring(with: match.range(at: 1)).replacingOccurrences(of: #"\""#, with: "\"").replacingOccurrences(of: #"\n"#, with: "\n")
        }
        return (Set(keys), others.map(line))
    }

    private func keysOfTheSources() throws -> Set<String> {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: macos.appendingPathComponent("Sources"), includingPropertiesForKeys: nil))
        var keys: Set<String> = [], count = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let (found, problems) = scan(try String(contentsOf: file, encoding: .utf8))
            XCTAssertEqual(problems, [], file.lastPathComponent)
            keys.formUnion(found)
            count += 1
        }
        XCTAssertGreaterThan(count, 40)
        return keys
    }

    private func strings(_ language: String) throws -> [String: String] {
        let file = macos.appendingPathComponent("Resources/\(language)/Localizable.strings")
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: String])
    }

    /// `scripts/export-strings.py` writes the file.
    func testEveryKeyHasEnglish() throws {
        let keys = try keysOfTheSources(), english = try strings("en.lproj")
        XCTAssertGreaterThan(keys.count, 300)
        XCTAssertEqual(keys.subtracting(english.keys).sorted(), [], "run scripts/export-strings.py")
        XCTAssertEqual(Set(english.keys).subtracting(keys).sorted(), [], "not used any more")
        for (key, text) in english { XCTAssertEqual(key, text) }
    }

    func testKeysFromPartsAreFound() {
        XCTAssertEqual(scan(#"a(L("One"), L("Say \"%@\"", bundle: b))"#).keys, ["One", "Say \"%@\""])
        for bad in [#"L("One" + two)"#, #"L("One \(two)")"#, "L(name)", #"L(isOne ? "One" : "Two")"#, "L(\"\"\"\nOne\n\"\"\")", "names.map(L)", #"L("")"#] {
            XCTAssertEqual(scan(bad).problems.count, 1, bad)
        }
        XCTAssertEqual(scan("public func L(_ key: String) {}\nURL(x)").problems, [])
    }

    /// The values come in the order of the English text, so a translation needs as many places for them.
    func testTranslationsFit() throws {
        let english = try strings("en.lproj")
        for language in try FileManager.default.contentsOfDirectory(atPath: macos.appendingPathComponent("Resources").path) where language.hasSuffix(".lproj") {
            for (key, text) in try strings(language) {
                XCTAssertNotNil(english[key], "\(language): \(key)")
                XCTAssertEqual(text.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count, "\(language): \(key)")
            }
        }
    }

    /// "1 items" would be wrong. Each text for a number of things has one of its own for a single one.
    func testSingularTexts() throws {
        let english = try strings("en.lproj")
        for (one, many) in [("1 item", "%@ items"), ("1 file", "%@ files"), ("1 Selected Item", "%@ Selected Items"),
                            ("1 item was skipped or changed.", "%@ items were skipped or changed."), ("Probably 1 file.", "Up to about %@ files."),
                            ("About 1 hour left", "About %@ hours left"), ("About 1 minute left", "About %@ minutes left")] {
            XCTAssertNotNil(english[one], one)
            XCTAssertNotNil(english[many], many)
        }
    }
}
