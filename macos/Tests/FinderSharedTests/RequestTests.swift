import FinderShared
import XCTest

private func b64(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func parse(_ string: String) -> FinderRequest? {
    URL(string: string).flatMap(FinderRequest.init(url:))
}

private func assertRoundTrip(_ request: FinderRequest, file: StaticString = #filePath, line: UInt = #line) {
    let parsed = FinderRequest(url: request.url)
    XCTAssertEqual(parsed, request, file: file, line: line)
    // `==` on strings ignores Unicode normalisation; the bytes must not change.
    XCTAssertEqual(parsed?.paths.map { Array($0.utf8) }, request.paths.map { Array($0.utf8) }, file: file, line: line)
}

final class RequestTests: XCTestCase {
    func testRequestRoundTrip() {
        let paths = [
            "/a/C++ & 100% #1.zip", "/a/päivä 🎉.7z", "/a/a\nb.zip", "/a/x?y=z;w.zip",
            "/a/nfc-\u{E4}", "/a/nfd-a\u{308}", "/\u{301}", "/a/trailing space ",
        ]
        assertRoundTrip(FinderRequest(command: .extractHere, paths: paths, token: "t+/=& %#"))
        for command in FinderCommand.allCases {
            assertRoundTrip(FinderRequest(command: command, paths: ["/a"]))
        }
        for kind in ChecksumKind.allCases {
            assertRoundTrip(FinderRequest(command: .checksum, checksum: kind, paths: ["/a"], token: "abc"))
        }
    }

    func testFiveThousandLongPaths() {
        let paths = (0..<5000).map { "/Users/someone/Documents/" + String(repeating: "p", count: 200) + " \($0).txt" }
        let request = FinderRequest(command: .add7z, paths: paths, token: String(repeating: "k", count: 43))
        assertRoundTrip(request)
        print("5000 paths of \(paths[0].utf8.count) bytes: URL of \(request.url.absoluteString.utf8.count) bytes")
    }

    func testLargeRequestsAreSentInParts() throws {
        let paths = (0..<5000).map { "/Users/someone/" + String(repeating: "\u{E4}", count: 100) + " \($0)" }
        let request = FinderRequest(command: .addZip, paths: paths, token: "abc")
        let urls = request.urls()
        XCTAssertGreaterThan(urls.count, 1)
        XCTAssertTrue(urls.allSatisfy { $0.absoluteString.utf8.count <= FinderRequest.partLimit + 200 })
        let parsed = try urls.map { try XCTUnwrap(FinderRequest(url: $0)) }
        XCTAssertEqual(parsed.flatMap(\.paths).map { Array($0.utf8) }, paths.map { Array($0.utf8) })
        XCTAssertEqual(parsed.map(\.part?.number), Array(1...urls.count))
        XCTAssertEqual(Set(parsed.map(\.part?.count)), [urls.count])
        XCTAssertEqual(Set(parsed.map(\.part?.id)).count, 1)
        XCTAssertNotEqual(FinderRequest(url: request.urls()[0])?.part?.id, parsed[0].part?.id)

        let small = FinderRequest(command: .addZip, paths: ["/a", "/b"])
        XCTAssertEqual(small.urls(), [small.url])
    }

    /// Anyone may open it, so it must not be a request.
    func testPrepareURLIsNoRequest() throws {
        XCTAssertNil(FinderRequest(url: FinderRequest.prepareURL))
        XCTAssertTrue(FinderRequest.isPrepareURL(FinderRequest.prepareURL))
        XCTAssertFalse(FinderRequest.isPrepareURL(FinderRequest(command: .test, paths: ["/a"]).url))
        XCTAssertFalse(FinderRequest.isPrepareURL(try XCTUnwrap(URL(string: "rustyrar://prepare?token=a"))))
    }

    /// For when another app could get the URL.
    func testWithoutToken() {
        let request = FinderRequest(command: .add7z, paths: ["/a", "/b"], token: "abc")
        for url in request.urls(limit: 1) + [request.url] {
            let stripped = FinderRequest.withoutToken(url)
            XCTAssertFalse(stripped.absoluteString.contains("abc"))
            var expected = FinderRequest(url: url)
            expected?.token = nil
            XCTAssertEqual(FinderRequest(url: stripped), expected)
        }
        XCTAssertEqual(FinderRequest.withoutToken(FinderRequest.prepareURL), FinderRequest.prepareURL)
    }

    @MainActor func testWaitingForTheToken() async {
        var reads = 0
        let token = await firstToken(limit: .seconds(60), every: .milliseconds(1)) {
            reads += 1
            return reads < 3 ? nil : "tok"
        }
        XCTAssertEqual(token, "tok")
        XCTAssertEqual(reads, 3)
        let none = await firstToken(limit: .milliseconds(5), every: .milliseconds(1)) { nil }
        XCTAssertNil(none)
    }

    func testUrlForm() {
        let request = FinderRequest(command: .checksum, checksum: .md5, paths: ["/a", "/b?"], token: "tok")
        XCTAssertEqual(request.url.absoluteString, "rustyrar://run?cmd=checksum&kind=md5&token=tok&p=L2E&p=L2I_")
    }

    func testBadRequestsAreRefused() {
        let p = "p=" + b64(Array("/a".utf8))
        XCTAssertNotNil(parse("rustyrar://run?cmd=open&\(p)"))
        XCTAssertNotNil(parse("rustyrar://run?cmd=open&part=A.1.2&\(p)"))
        let bad = [
            "https://run?cmd=open&\(p)",
            "file:///run?cmd=open&\(p)",
            "rustyrar://other?cmd=open&\(p)",
            "rustyrar:run?cmd=open&\(p)",
            "rustyrar://run/more?cmd=open&\(p)",
            "rustyrar://run?cmd=open&\(p)#part",
            "rustyrar://user@run?cmd=open&\(p)",
            "rustyrar://run:80?cmd=open&\(p)",
            "rustyrar://run",
            "rustyrar://run?\(p)",
            "rustyrar://run?cmd=format&\(p)",
            "rustyrar://run?cmd=open&cmd=open&\(p)",
            "rustyrar://run?cmd=open&token=a&token=a&\(p)",
            "rustyrar://run?cmd=open&token&\(p)",
            "rustyrar://run?cmd=open&token=&\(p)",
            "rustyrar://run?cmd=checksum&kind=md5&kind=md5&\(p)",
            "rustyrar://run?cmd=checksum&kind=crc64&\(p)",
            "rustyrar://run?cmd=open&kind=md5&\(p)",
            "rustyrar://run?cmd=open&extra=1&\(p)",
            "rustyrar://run?cmd=open&part=1.2&\(p)",
            "rustyrar://run?cmd=open&part=A.0.2&\(p)",
            "rustyrar://run?cmd=open&part=A.3.2&\(p)",
            "rustyrar://run?cmd=open&part=A.1.1&\(p)",
            "rustyrar://run?cmd=open&part=A.1.10001&\(p)",
            "rustyrar://run?cmd=open&part=.1.2&\(p)",
            "rustyrar://run?cmd=open&part=A.1.2&part=A.1.2&\(p)",
            "rustyrar://run?cmd=open",
            "rustyrar://run?cmd=open&p=",
            "rustyrar://run?cmd=open&p",
            "rustyrar://run?cmd=open&p=L2E*",
            "rustyrar://run?cmd=open&p=L2E%3D",
            "rustyrar://run?cmd=open&p=L2I/",
            "rustyrar://run?cmd=open&p=L2FhY",
            "rustyrar://run?cmd=open&p=" + b64([0x2F, 0xFF]),
            "rustyrar://run?cmd=open&p=" + b64([0x2F, 0xC0, 0xAF]),
            "rustyrar://run?cmd=open&p=" + b64([0x2F, 0x61, 0x00, 0x62]),
            "rustyrar://run?cmd=open&p=" + b64(Array("relative/a".utf8)),
            "rustyrar://run?cmd=open&p=" + b64(Array("~/a".utf8)),
            "rustyrar://run?cmd=open&\(p)&p=" + b64(Array("b".utf8)),
        ]
        for string in bad {
            XCTAssertNil(parse(string), string)
        }
    }
}
