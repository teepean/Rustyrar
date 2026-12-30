import AppKit
import FinderShared
import SwiftUI
import XCTest
@testable import RustyRAR
@testable import RustyRARKit

/// The folder for pictures to look at, or else the test is skipped. Nothing gets on the screen.
func pictureFolder() throws -> URL {
    guard let folder = ProcessInfo.processInfo.environment["RUSTYRAR_PICTURES"] else { throw XCTSkip("no folder for pictures") }
    return URL(exactPath: folder)
}

/// In light and dark, each in a folder of its own. Increased contrast can't be seen this way: the system colours only
/// change with the setting of the Mac.
/// - Parameter settle: gives the window time after the change.
@MainActor func savePictures(of window: NSWindow, _ name: String, settle: () async throws -> Void = {}) async throws {
    for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        window.appearance = NSAppearance(named: appearance)
        try await settle()
        window.layoutIfNeeded()
        let view = try XCTUnwrap(window.contentView?.superview ?? window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: image)
        let folder = try pictureFolder().appending(exactName: look)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: folder.appending(exactName: name + ".png"))
    }
}

/// The progress window and all questions, which the other tests do not show.
@MainActor final class PictureTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func setUp() async throws { _ = NSApplication.shared }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
    }

    /// Checks the labels of its controls too. Without a folder for pictures, only that.
    private func save(_ view: some View, _ title: String, _ name: String) async throws {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentViewController = NSHostingController(rootView: view)
        windows.append(window)
        func settle() async throws {
            for _ in 1...4 {
                try await Task.sleep(for: .milliseconds(15))
                if let content = window.contentView { window.setContentSize(content.fittingSize) }
            }
        }
        try await settle()
        _ = try checkedControls(in: window, atLeast: 1)
        if (try? pictureFolder()) != nil { try await savePictures(of: window, name) { try await settle() } }
    }

    private func job(_ name: String, _ state: JobQueue.State, file: String = "", percent: Double = 0) -> Job {
        var job = Job(work: .extract(ExtractRequest(archivePath: URL(exactPath: "/x/" + name), target: .toFolder)))
        job.state = state
        job.progress = ProgressEvent(operation: "extract", currentFile: file, filesDone: 1, filesTotal: 9, bytesDone: 40, bytesTotal: 100, elapsedMs: 1,
                                     speedMbS: 1, percent: percent, paused: state == .paused)
        return job
    }

    private func model(_ jobs: [Job]) -> ProgressModel {
        let model = ProgressModel(queue: JobQueue(engine: RustEngine()))
        model.update(jobs)
        return model
    }

    func testProgress() async throws {
        let running = job("holiday.zip", .running, file: "Photos/2026/beach.jpg", percent: 42)
        try await save(ProgressContent(model: model([running])) {}, "Progress", "progress-running")
        let more = (1...3).map { job("more \($0).7z", .waiting) }
        try await save(ProgressContent(model: model([job("holiday.zip", .paused, percent: 42)] + more)) {}, "Progress", "progress-paused-and-waiting")
        try await save(ProgressContent(model: model([job("holiday.zip", .done("Extracted to \"holiday\"."))])) {}, "Progress", "progress-done")
        var skipped = job("photos.rar", .done("Extracted to \"photos\". 1 item was skipped or changed."))
        skipped.skipped = [SkippedEntry(path: "Photos/beach.jpg", reason: "a file with this name already exists")]
        let failed = job("a long name of an archive that has a problem.zip", .failed("Wrong password, or the archive is damaged."))
        try await save(ProgressContent(model: model([skipped, failed])) {}, "Progress", "progress-problems")
        var left = job("links.tar", .cancelled)
        left.leftFiles = [LeftFile(path: URL(exactPath: "/x/links/notes.txt"), now: URL(exactPath: "/x/links/notes 2.txt"), reason: "another file has its name")]
        var tested = Job(work: .test(URL(exactPath: "/x/windows.iso")))
        let note = SkippedEntry(path: "windows.iso", reason: UnreadPart.udf.testText)
        tested.result = .tested(TestSummary(archivePath: URL(exactPath: "/x/windows.iso"), format: .iso, filesTested: 1, bytesVerified: 1, elapsedMs: 1, ok: true, skipped: [note]))
        tested.state = .done(try XCTUnwrap(tested.result).userText)
        tested.skipped = [note]
        try await save(ProgressContent(model: model([tested])) {}, "Progress", "progress-test-in-part")
        let cancelled = model([left])
        XCTAssertEqual(cancelled.message, "Some things need your attention.")
        XCTAssertEqual(cancelled.details, ["links.tar: Cancelled.",
            "Your file \"notes.txt\" could not be put back. It is now here: /x/links/notes 2.txt (another file has its name)"])
        XCTAssertEqual(cancelled.places, [.item(URL(exactPath: "/x/links/notes 2.txt"))])
        try await save(ProgressContent(model: cancelled) {}, "Progress", "progress-left-files")
    }

    /// An archive that was replaced while its job waited.
    func testTryAgain() async throws {
        let folder = URL(exactPath: NSTemporaryDirectory()).appending(exactName: "RustyRARTests-\(UUID().uuidString)")
        XCTAssertEqual(mkdir(folder.exactPath, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(exactName: "a.txt"), other = folder.appending(exactName: "new"), archive = folder.appending(exactName: "a.zip"), engine = RustEngine()
        for file in [file, other] { XCTAssertTrue(FileManager.default.createFile(atPath: file.exactPath, contents: Data("x".utf8))) }
        _ = try await engine.create(CreateRequest(inputs: [file], outputPath: archive, format: .zip), job: EngineJob(), progress: { _ in })
        let queue = JobQueue(engine: engine), model = ProgressModel(queue: queue), call = UUID()
        XCTAssertTrue(queue.needed.mayReplace(archive, call: call))
        let id = queue.add(.test(archive))
        // Saved by another program.
        XCTAssertEqual(rename(archive.exactPath, other.exactPath), 0)
        _ = try await engine.create(CreateRequest(inputs: [file], outputPath: archive, format: .zip), job: EngineJob(), progress: { _ in })
        queue.needed.endReplacement(call: call)
        _ = await queue.end(of: id)
        model.update(queue.jobs)
        XCTAssertTrue(model.canTryAgain)
        XCTAssertEqual(model.session.ending, .stay)
        try await save(ProgressContent(model: model) {}, "Progress", "progress-try-again")
        model.tryAgain()
        XCTAssertNil(model.session.ending)
        XCTAssertFalse(model.canTryAgain)
        let end = await queue.end(of: try XCTUnwrap(queue.jobs.last).id)
        XCTAssertEqual(end, .done("No problems were found."))
        model.update(queue.jobs)
        XCTAssertEqual(model.message, "No problems were found.")
    }

    /// The list of waiting jobs is as high as its rows, and scrolls if there are many.
    func testTheHeightOfTheWaitingList() throws {
        XCTAssertEqual([1, 2, 6, 7, 5000].map(ProgressContent.waitingHeight), [20, 44, 140, 140, 140])
        func height(_ waiting: Int) -> CGFloat {
            let jobs = [job("a.zip", .running)] + (0..<waiting).map { job("\($0).7z", .waiting) }
            return NSHostingView(rootView: ProgressContent(model: model(jobs)) {}).fittingSize.height
        }
        XCTAssertEqual(height(2) - height(1), 24)
        XCTAssertEqual(height(7), height(6))
    }

    func testQuestions() async throws {
        let file = URL(exactPath: "/x/holiday/notes.txt")
        let questions: [(String, Question)] = [
            ("password", Question(title: fill(L("Enter the password for \"%@\"."), "holiday.zip"), text: refusedText(.one), asksForPassword: true,
                                  buttons: [L("OK")], cancel: L("Cancel"))),
            ("conflict", conflictQuestion(file, refusal: nil).0), ("conflict-needed", conflictQuestion(file, refusal: .needed).0),
            ("open", openQuestion("install.command")), ("open-long", openQuestion("invoice.pdf" + String(repeating: " ", count: 200) + String(repeating: "a long name ", count: 12) + ".command")),
            ("harmful", largeQuestion(.zipBomb(ratio: 1200))), ("low-space", largeQuestion(.lowSpace(needed: 9 << 30, free: 1 << 30))),
            ("unsafe", Question(title: unsafeText(3), text: L("Such an item would be written outside of the folder that you extract to."),
                                details: ["../../x", "/etc/hosts", "and 1 more"], buttons: [L("OK")])),
            ("allow", Question(title: L("Do you want to allow this?"), text: fill(L("Another app or a web page asks RustyRAR to %@."), requestText(.extractHere)),
                               details: ["/x/a.zip"], buttons: [L("Allow")], cancel: L("Cancel"), hasDefault: false, isUninvited: true)),
            ("quit", Question(title: L("RustyRAR is still working. Quit anyway?"), text: L("The work is cancelled, and unfinished files are removed."),
                              buttons: [L("Quit")], cancel: L("Don't Quit"))),
        ]
        for (name, question) in questions { try await save(QuestionView(live: LiveQuestion(question)) { _ in }, "RustyRAR", "question-" + name) }
    }
}
