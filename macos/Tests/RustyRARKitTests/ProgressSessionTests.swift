import FinderShared
import XCTest
@testable import RustyRARKit

final class ProgressSessionTests: XCTestCase {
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
        XCTAssertEqual(session.waiting, 2)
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
}
