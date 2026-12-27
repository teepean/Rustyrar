import FinderShared
import XCTest
@testable import RustyRARKit

@MainActor
final class RequestHandlerTests: XCTestCase {
    private var folder: TestFolder!
    private var engine: FakeEngine!
    private var queue: JobQueue!
    private var log: [String] = []
    private var confirmed: [FinderRequest] = []
    private var answer = true
    /// Whether each error in `log` was one of our own.
    private var trustedErrors: [Bool] = []

    override func setUp() async throws {
        folder = try TestFolder()
        engine = FakeEngine()
        queue = JobQueue(engine: engine)
        log = []
        confirmed = []
        answer = true
        trustedErrors = []
    }

    override func tearDown() async throws {
        await queue.cancelAll()
        folder = nil
    }

    private func handler(token: String = "secret", partTimeout: Duration = .seconds(60)) -> RequestHandler {
        RequestHandler(
            token: token, queue: queue, emailFolder: folder.url.appending(exactName: "email"), partTimeout: partTimeout,
            confirm: { [unowned self] command, paths in
                confirmed.append(FinderRequest(command: command, paths: paths))
                return answer
            },
            openWindow: { [unowned self] command, files in
                log.append("\(command) \(files.map(\.lastPathComponent).joined(separator: ","))")
            },
            showCompress: { [unowned self] files, thenEmail in
                log.append("compress \(files.map(\.lastPathComponent).joined(separator: ",")) \(thenEmail)")
            },
            showError: { [unowned self] in log.append($0); trustedErrors.append($1) }
        )
    }

    private func send(_ command: FinderCommand, _ files: [URL], checksum: ChecksumKind? = nil,
                      token: String? = "secret", to handler: RequestHandler? = nil) async {
        let request = FinderRequest(command: command, checksum: checksum, paths: files.map(\.exactPath), token: token)
        await (handler ?? self.handler()).handle(request.url)
    }

    func testUntrustedRequestIsConfirmed() async throws {
        let archive = try folder.file("a.zip")
        for token in [nil, "wrong", "secre", "secret2"] {
            await send(.extractHere, [archive], token: token)
        }
        // A token that was never made can't be matched.
        await send(.extractHere, [archive], token: nil, to: handler(token: ""))
        XCTAssertEqual(confirmed, Array(repeating: FinderRequest(command: .extractHere, paths: [archive.exactPath]), count: 5))
        XCTAssertEqual(queue.jobs.count, 5)

        await send(.extractHere, [archive])
        XCTAssertEqual(confirmed.count, 5)
        XCTAssertEqual(queue.jobs.count, 6)
    }

    /// Finder shows them together when the last is ready.
    func testArchivesOfOneRequestBelongTogether() async throws {
        var shown: [[Job.Place]] = []
        queue = JobQueue(engine: engine, extracted: { shown.append($0) })
        let archives = try ["a.zip", "b.zip"].map { try folder.file($0) }
        engine.onExtract = { request, _ in summary(request.archivePath.deletingPathExtension()) }
        await send(.extractToFolder, archives)
        await send(.extractHere, archives)
        await queue.waitUntilFinished()
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(shown.first?.count, 2)
    }

    func testDeclinedRequestDoesNothing() async throws {
        answer = false
        let archive = try folder.file("a.zip")
        let gone = folder.url.appending(exactName: "gone")
        let before = folder.names
        for command in FinderCommand.allCases {
            // Nothing may tell whether the path exists.
            await send(command, [archive], token: nil)
            await send(command, [gone], token: "wrong")
        }
        XCTAssertEqual(confirmed.count, FinderCommand.allCases.count * 2)
        XCTAssertEqual(log, [])
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(folder.names, before)
    }

    func testBadURLsDoNothing() async throws {
        await handler().handle(try XCTUnwrap(URL(string: "rustyrar://run?cmd=format&p=L2E")))
        await handler().handle(try XCTUnwrap(URL(string: "https://example.com")))
        XCTAssertEqual(confirmed, [])
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testEachCommand() async throws {
        let a = try folder.file("a.zip"), b = try folder.file("b.zip")
        await send(.open, [a])
        await send(.extractFiles, [a, b])
        await send(.add, [a, b])
        await send(.email, [a])
        XCTAssertEqual(log, ["open a.zip", "extractFiles a.zip,b.zip", "compress a.zip,b.zip false", "compress a.zip true"])
        XCTAssertTrue(queue.jobs.isEmpty)

        await send(.extractHere, [a, b])
        await send(.extractToFolder, [a, b])
        await send(.test, [a, b])
        await send(.checksum, [a, b], checksum: .md5)
        await send(.checksum, [a])
        XCTAssertEqual(queue.jobs.map(\.work), [
            .extract(ExtractRequest(archivePath: a, target: .here)), .extract(ExtractRequest(archivePath: b, target: .here)),
            .extract(ExtractRequest(archivePath: a, target: .toFolder)), .extract(ExtractRequest(archivePath: b, target: .toFolder)),
            .test(a), .test(b), .checksum([a, b], [.md5]), .checksum([a], ChecksumKind.allCases),
        ])
    }

    func testAdd7zUsesNextFreeName() async throws {
        let holiday = folder.folder("holiday")
        try folder.file("holiday.7z")
        await send(.add7z, [holiday])
        await send(.addZip, [holiday])
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.created.value, [
            CreateRequest(inputs: [holiday], outputPath: folder.url.appending(exactName: "holiday 2.7z"), format: .sevenZ),
            CreateRequest(inputs: [holiday], outputPath: folder.url.appending(exactName: "holiday.zip"), format: .zip),
        ])
        XCTAssertEqual(read(folder.url.appending(exactName: "holiday.7z")), "hello")
    }

    func testEmailedArchivesAreTemporary() async throws {
        let file = try folder.file("a.txt")
        await send(.email7z, [file])
        await send(.emailZip, [file])
        for (job, name) in zip(queue.jobs, ["a.7z", "a.zip"]) {
            guard case .create(let request, thenEmail: true) = job.work else { return XCTFail() }
            XCTAssertEqual(request.outputPath.lastPathComponent, name)
            XCTAssertTrue(request.outputPath.exactPath.hasPrefix(folder.url.exactPath + "/email/"))
        }
        await queue.waitUntilFinished()
        XCTAssertEqual(folder.names(in: folder.url.appending(exactName: "email")).count, 2)
    }

    func testMissingPathsGiveAClearMessage() async throws {
        let here = try folder.file("a.zip"), gone = folder.url.appending(exactName: "gone.zip")
        for command in [FinderCommand.open, .extractFiles, .add, .email, .add7z, .emailZip] {
            log = []
            await send(command, [here, gone])
            XCTAssertEqual(log, ["\"gone.zip\" no longer exists."], "\(command)")
        }
        XCTAssertTrue(queue.jobs.isEmpty)
        // One that is gone does not keep the others.
        await send(.extractHere, [gone, here])
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs[0].state, .failed("\"gone.zip\" no longer exists."))
        guard case .done = queue.jobs[1].state else { return XCTFail() }
    }

    /// From the request to the names on the disk, with the real engine: create, list, test, extract.
    func testNamesKeepTheirBytes() async throws {
        let engine = RustEngine()
        queue = JobQueue(engine: engine)
        for (number, letter) in ["\u{E4}", "a\u{308}", "\u{5BB6}"].enumerated() {
            let parent = folder.folder("\(number)")
            let file = parent.appending(exactName: "\(letter).txt")
            XCTAssertEqual(close(open(file.exactPath, O_CREAT | O_WRONLY, 0o644)), 0)
            await send(.add7z, [file])
            await queue.waitUntilFinished()
            let archive = parent.appending(exactName: "\(letter).7z")
            let entries = try await engine.list(archive, password: nil).entries
            XCTAssertEqual(entries.map { Array($0.path.utf8) }, [Array("\(letter).txt".utf8)])
            await send(.test, [archive])
            await send(.extractToFolder, [archive])
            await queue.waitUntilFinished()
            for job in queue.jobs { guard case .done = job.state else { return XCTFail("\(job.state)") } }
            XCTAssertEqual(Set(folder.names(in: parent).map { Array($0.utf8) }),
                           Set(["\(letter)", "\(letter).7z", "\(letter).txt"].map { Array($0.utf8) }))
            let inside = folder.names(in: parent.appending(exactName: letter))
            XCTAssertEqual(inside.map { Array($0.utf8) }, [Array("\(letter).txt".utf8)])
        }
    }

    /// A web page can open as many as it likes.
    func testOnlyOneQuestionForUntrustedRequests() async throws {
        let archive = try folder.file("a.zip")
        let asked = Signal(), go = Signal()
        var questions = 0
        let handler = RequestHandler(token: "secret", queue: queue, confirm: { _, _ in
            questions += 1
            asked.set()
            await go.wait()
            return true
        }, openWindow: { _, _ in }, showCompress: { _, _ in }, showError: { _, _ in })
        let url = FinderRequest(command: .test, paths: [archive.exactPath], token: "wrong").url
        let first = Task { await handler.handle(url) }
        await asked.wait()
        for _ in 1...50 { await handler.handle(url) }
        XCTAssertEqual(questions, 1)
        // Those of the Finder extension go on.
        await send(.extractHere, [archive], to: handler)
        XCTAssertEqual(queue.jobs.count, 1)
        go.set()
        await first.value
        XCTAssertEqual(queue.jobs.count, 2)
        // The next one is asked about again.
        await handler.handle(url)
        XCTAssertEqual(questions, 2)
    }

    func testTrust() {
        let handler = handler()
        XCTAssertTrue(handler.isTrusted(FinderRequest(command: .open, paths: ["/a"], token: "secret")))
        XCTAssertFalse(handler.isTrusted(FinderRequest(command: .open, paths: ["/a"], token: "other")))
        XCTAssertFalse(handler.isTrusted(FinderRequest(command: .open, paths: ["/a"])))
    }

    // ---- Requests in parts ----

    private func parts(_ files: [URL], token: String? = "secret") -> [URL] {
        let urls = FinderRequest(command: .add7z, paths: files.map(\.exactPath), token: token).urls(limit: 1)
        XCTAssertEqual(urls.count, files.count)
        return urls
    }

    func testPartsBecomeOneArchive() async throws {
        let files = try ["1", "2", "3"].map { try folder.file($0) }
        let handler = handler()
        let one = parts(files), other = parts(files.reversed())
        // In any order, twice, and with another request in between.
        for url in [one[2], other[0], one[0], one[0], other[1]] { await handler.handle(url) }
        XCTAssertTrue(handler.isWaitingForParts)
        XCTAssertTrue(queue.jobs.isEmpty)
        await handler.handle(one[1])
        await handler.handle(other[2])
        XCTAssertFalse(handler.isWaitingForParts)
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.created.value.map(\.inputs), [files, files.reversed()])
        XCTAssertEqual(confirmed, [])
    }

    func testMissingPartIsTold() async throws {
        let files = try ["1", "2"].map { try folder.file($0) }
        let told = Signal()
        let handler = RequestHandler(token: "secret", queue: queue, partTimeout: .milliseconds(1),
                                     confirm: { _, _ in true }, openWindow: { _, _ in }, showCompress: { _, _ in },
                                     showError: { [unowned self] in log.append($0); trustedErrors.append($1); told.set() })
        await handler.handle(parts(files)[0])
        await told.wait()
        XCTAssertEqual(log, ["Not all of the selected items arrived, so nothing was done. Please try again."])
        XCTAssertEqual(trustedErrors, [true])
        XCTAssertFalse(handler.isWaitingForParts)
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testPartsOfDifferentRequestsDoNotMix() async throws {
        let files = try ["1", "2"].map { try folder.file($0) }
        let handler = handler()
        let request = FinderRequest(command: .add7z, paths: files.map(\.exactPath), token: "secret")
        let urls = request.urls(limit: 1).map(\.absoluteString)
        await handler.handle(try XCTUnwrap(URL(string: urls[0])))
        // The same id, but another command or number of parts.
        for (old, new) in [("cmd=add7z", "cmd=test"), (".2.2&", ".2.3&")] {
            XCTAssertTrue(urls[1].contains(old))
            await handler.handle(try XCTUnwrap(URL(string: urls[1].replacingOccurrences(of: old, with: new))))
        }
        XCTAssertTrue(handler.isWaitingForParts)
        XCTAssertTrue(queue.jobs.isEmpty)
        await handler.handle(try XCTUnwrap(URL(string: urls[1])))
        XCTAssertEqual(queue.jobs.count, 1)
        // One that comes again does not begin a new request.
        await handler.handle(try XCTUnwrap(URL(string: urls[1])))
        XCTAssertFalse(handler.isWaitingForParts)
        XCTAssertEqual(queue.jobs.count, 1)
        XCTAssertEqual(log, [])
    }

    func testALatePartIsNotToldTwice() async throws {
        let files = try ["1", "2"].map { try folder.file($0) }
        let told = Signal()
        let handler = RequestHandler(token: "secret", queue: queue, partTimeout: .milliseconds(1),
                                     confirm: { _, _ in true }, openWindow: { _, _ in }, showCompress: { _, _ in },
                                     showError: { [unowned self] in log.append($0); trustedErrors.append($1); told.set() })
        let urls = parts(files)
        await handler.handle(urls[0])
        await told.wait()
        await handler.handle(urls[1])
        XCTAssertFalse(handler.isWaitingForParts)
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(log.count, 1)
    }

    /// The token can be made anew while the app runs.
    func testTheTokenIsReadEachTime() async throws {
        let archive = try folder.file("a.zip")
        var token = "one"
        let handler = RequestHandler(token: token, queue: queue, confirm: { [unowned self] command, paths in
            confirmed.append(FinderRequest(command: command, paths: paths))
            return false
        }, openWindow: { _, _ in }, showCompress: { _, _ in }, showError: { _, _ in })
        token = "two"
        await send(.test, [archive], token: "one", to: handler)
        XCTAssertEqual(confirmed.count, 1)
        await send(.test, [archive], token: "two", to: handler)
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertEqual(queue.jobs.count, 1)
    }

    /// Others can't make the app collect things, nor add to what the extension sends.
    func testPartsNeedTheToken() async throws {
        let files = try ["1", "2"].map { try folder.file($0) }
        let handler = handler()
        for token in [nil, "wrong"] {
            for url in parts(files, token: token) { await handler.handle(url) }
        }
        XCTAssertFalse(handler.isWaitingForParts)
        XCTAssertEqual(trustedErrors, [false, false])
        XCTAssertEqual(confirmed, [])
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    // ---- Work that quitting would lose ----

    func testRequestsCountAsWork() async throws {
        let files = try ["1", "2"].map { try folder.file($0) }
        let handler = handler()
        XCTAssertFalse(handler.isWorking)
        let urls = parts(files)
        await handler.handle(urls[0])
        XCTAssertTrue(handler.isWorking)

        // While it looks at the files.
        let request = FinderRequest(command: .addZip, paths: files.map(\.exactPath), token: "secret")
        let adding = Task { await handler.handle(request.url) }
        await handler.handle(urls[1])
        await adding.value
        XCTAssertFalse(handler.isWorking)
        XCTAssertEqual(queue.jobs.count, 2)
    }

    func testAQuestionIsNoWork() async throws {
        let archive = try folder.file("a.zip")
        let asked = Signal(), go = Signal()
        let handler = RequestHandler(token: "secret", queue: queue, confirm: { _, _ in
            asked.set()
            await go.wait()
            return true
        }, openWindow: { _, _ in }, showCompress: { _, _ in }, showError: { _, _ in })
        let url = FinderRequest(command: .test, paths: [archive.exactPath]).url
        let asking = Task { await handler.handle(url) }
        await asked.wait()
        XCTAssertFalse(handler.isWorking)
        go.set()
        await asking.value
        XCTAssertEqual(queue.jobs.count, 1)
    }

    /// When the user quits, nothing may begin afterwards.
    func testCancelAllStopsRequests() async throws {
        let files = try (0..<200).map { try folder.file("\($0)") }
        let handler = handler()
        let urls = parts(Array(files.prefix(2)))
        await handler.handle(urls[0])
        let request = FinderRequest(command: .addZip, paths: files.map(\.exactPath), token: "secret")
        let adding = Task { await handler.handle(request.url) }
        // Until it has begun, and then waits for the disk.
        while handler.acceptedRequests == 0 { await Task.yield() }
        handler.cancelAll()
        XCTAssertFalse(handler.isWorking)
        await adding.value
        // So this one must not keep the app from quitting either.
        XCTAssertFalse(handler.canUse(try XCTUnwrap(FinderRequest(url: urls[1]))))
        XCTAssertTrue(handler.canUse(request))
        await handler.handle(urls[1])
        XCTAssertFalse(handler.isWorking)
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(log, [])

        await handler.handle(request.url)
        XCTAssertEqual(queue.jobs.count, 1)
    }

    // ---- The token ----

    func testTokenIsMadeOnce() throws {
        // In a folder of our own, so that nothing is left in the preferences.
        let suite = folder.url.exactPath + "/defaults"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = finderToken(in: defaults, domain: suite)
        XCTAssertEqual(token.utf8.count, 43)
        XCTAssertEqual(defaults.string(forKey: "finderToken"), token)
        XCTAssertEqual(finderToken(in: defaults, domain: suite), token)
        for bad in ["", 5, "short"] as [Any] {
            defaults.set(bad, forKey: "finderToken")
            let new = finderToken(in: defaults, domain: suite)
            XCTAssertEqual(new.utf8.count, 43)
            XCTAssertNotEqual(new, token)
        }
        XCTAssertEqual(FinderRequest(url: FinderRequest(command: .test, paths: ["/a"], token: token).url)?.token, token)
    }

    /// Another app could start this one with a token of its choice.
    func testTokenIsNotTakenFromLaunchArguments() throws {
        let suite = folder.url.exactPath + "/defaults"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let chosen = String(repeating: "x", count: 43)
        let before = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(["finderToken": chosen], forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(before, forName: UserDefaults.argumentDomain) }
        XCTAssertEqual(defaults.string(forKey: "finderToken"), chosen)
        let token = finderToken(in: defaults, domain: suite)
        XCTAssertNotEqual(token, chosen)
        XCTAssertEqual(finderToken(in: defaults, domain: suite), token)
    }

    func testTokensMatch() {
        XCTAssertTrue(tokensMatch("abc", "abc"))
        for (stored, sent) in [("", ""), ("", nil), ("abc", nil), ("abc", ""), ("abc", "abd"), ("abc", "ab"),
                               ("abc", "abcd"), ("", "a"), ("\u{E4}", "a\u{308}")] as [(String, String?)] {
            XCTAssertFalse(tokensMatch(stored, sent), "\(stored) \(sent ?? "nil")")
        }
    }
}

final class RequestTextTests: XCTestCase {
    /// The user can only decide if the question says what will be done.
    func testEveryCommandIsNamed() {
        for command in FinderCommand.allCases { XCTAssertFalse(requestText(command).contains("use these items"), command.rawValue) }
        for command in [FinderCommand.email, .email7z, .emailZip] { XCTAssertTrue(requestText(command).contains("email")) }
        XCTAssertTrue(requestText(.checksum).contains("checksums"))
        for command in [FinderCommand.extractFiles, .extractHere, .extractToFolder] { XCTAssertTrue(requestText(command).hasPrefix("extract")) }
    }
}
