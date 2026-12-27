import FinderShared
import XCTest
@testable import RustyRARKit

final class ProgressSessionTests: XCTestCase {
    private func summaryJob(_ target: ExtractTarget?) -> Job {
        let archive = URL(exactPath: "/x/a.zip")
        var job = target.map { Job(work: .extract(ExtractRequest(archivePath: archive, target: $0))) }
            ?? Job(work: .create(CreateRequest(inputs: [], outputPath: archive, format: .zip), thenEmail: false))
        job.state = .done("")
        job.result = target == nil ? .created(summary(archive)) : .extracted(summary(URL(exactPath: "/x/a"))) 
        return job
    }

    func testWhatFinderShows() {
        XCTAssertEqual(summaryJob(nil).place, .item(URL(exactPath: "/x/a.zip")))
        XCTAssertEqual(summaryJob(.toFolder).place, .item(URL(exactPath: "/x/a")))
        // Selecting the folder that everything went into would show the folder above it.
        XCTAssertEqual(summaryJob(.here).place, .inside(URL(exactPath: "/x/a")))
        XCTAssertNil(job(.failed("")).place)
    }

    /// The message of a test is its only result.
    func testATestStays() {
        var tested = job(.done("fine"))
        tested.result = .tested(RustyRARKitTests.tested(URL(exactPath: "/a.zip")))
        var session = ProgressSession()
        session.update([tested, job(.running)])
        XCTAssertNil(session.ending)
        session.update([tested, job(.cancelled)])
        XCTAssertEqual(session.ending, .stay)
        XCTAssertEqual(session.tested.map(\.id), [tested.id])
        XCTAssertEqual(session.problems.count, 0)
    }

    private func job(_ state: JobQueue.State, skipped: Bool = false) -> Job {
        var job = Job(work: .test(URL(exactPath: "/a.zip")))
        job.state = state
        if skipped { job.skipped = [SkippedEntry(path: "x", reason: "y")] }
        return job
    }

    func testWhenTheWindowCloses() {
        let cases: [([Job], ProgressSession.Ending?)] = [
            ([job(.running)], nil),
            ([job(.paused)], nil),
            ([job(.done("")), job(.waiting)], nil),
            ([job(.done(""))], .closeSoon),
            ([job(.done("")), job(.cancelled)], .closeSoon),
            ([job(.cancelled)], .closeNow),
            ([job(.failed("")), job(.done(""))], .stay),
            ([job(.done(""), skipped: true), job(.cancelled)], .stay),
        ]
        for (jobs, ending) in cases {
            var session = ProgressSession()
            session.update(jobs)
            XCTAssertEqual(session.ending, ending, "\(jobs.map(\.state))")
        }
    }

    func testShowsTheJobThatRuns() {
        let jobs = [job(.done("")), job(.running), job(.waiting), job(.waiting)]
        var session = ProgressSession()
        XCTAssertTrue(session.isEmpty)
        session.update(jobs)
        XCTAssertEqual(session.current?.id, jobs[1].id)
        XCTAssertEqual(session.waiting.map(\.id), jobs[2...].map(\.id))
        XCTAssertFalse(session.isEmpty)
    }

    /// The queue forgets old jobs, but a failure that nobody has seen must still be told.
    func testProblemsAreKept() {
        let failed = job(.failed("bad")), done = job(.done("fine"))
        var session = ProgressSession()
        session.update([failed, done])
        session.update([done])
        session.update([done])
        XCTAssertEqual(session.problems.map(\.id), [failed.id])
        XCTAssertEqual(session.ending, .stay)

        // After the window was closed, only what is new counts.
        session.reset()
        session.update([done])
        XCTAssertTrue(session.isEmpty)
        session.update([done, job(.done("new"))])
        XCTAssertEqual(session.problems.count, 0)
        XCTAssertEqual(session.ending, .closeSoon)
    }

    /// Archives can come from many folders, for example from a search in Finder.
    func testOneFinderWindowForAll() {
        func item(_ path: String) -> Job.Place { .item(URL(exactPath: path)) }
        func inside(_ path: String) -> Job.Place { .inside(URL(exactPath: path)) }
        XCTAssertEqual(inOneWindow([]), [])
        XCTAssertEqual(inOneWindow([item("/x/a"), item("/x/b"), item("/x/a")]), [item("/x/a"), item("/x/b")])
        XCTAssertEqual(inOneWindow([item("/x/a"), item("/y/b"), item("/x/c")]), [item("/x/a"), item("/x/c")])
        XCTAssertEqual(inOneWindow([inside("/x"), inside("/x"), inside("/y")]), [inside("/x")])
        XCTAssertEqual(inOneWindow([item("/x/a"), inside("/y")]), [item("/x/a")])
    }

    func testVoiceOverGetsTime() {
        XCTAssertEqual(ProgressSession.Ending.closeSoon.slowly(true), .stay)
        XCTAssertEqual(ProgressSession.Ending.closeSoon.slowly(false), .closeSoon)
        // There is nothing to read.
        XCTAssertEqual(ProgressSession.Ending.closeNow.slowly(true), .closeNow)
        XCTAssertEqual(ProgressSession.Ending.stay.slowly(false), .stay)
    }
}
