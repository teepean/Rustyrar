import XCTest
@testable import RustyRARKit

final class ProgressRateTests: XCTestCase {
    private func event(_ percent: Double, bytes: UInt64 = 0, phase: ProgressEvent.Phase? = nil) -> ProgressEvent {
        ProgressEvent(operation: "extract", currentFile: "", filesDone: 0, filesTotal: 1, bytesDone: bytes, bytesTotal: 0,
                      elapsedMs: 0, etaMs: nil, speedMbS: 0, percent: percent, paused: false, phase: phase)
    }

    /// 1% and 1 MB each second, told 10 times a second.
    private func run(_ rate: inout ProgressRate, from start: Double, to end: Double, percent: (Double) -> Double = { $0 }) {
        for step in Int(start * 10)...Int(end * 10) {
            let time = Double(step) / 10
            rate.update(event(percent(time), bytes: UInt64(percent(time) * 1_000_000)), isWorking: true, at: time)
        }
    }

    func testUnknownAtFirst() {
        var rate = ProgressRate()
        XCTAssertNil(rate.bytesPerSecond)
        run(&rate, from: 0, to: 0.9)
        XCTAssertNil(rate.bytesPerSecond)
        XCTAssertNil(rate.secondsLeft)
        run(&rate, from: 1, to: 5)
        XCTAssertEqual(rate.bytesPerSecond ?? 0, 1_000_000, accuracy: 20_000)
        XCTAssertEqual(rate.secondsLeft ?? 0, 95, accuracy: 3)
    }

    /// The engine tells in bursts, for example when it writes a big block.
    func testSteadyDuringBursts() {
        var rate = ProgressRate()
        var seen: [Double] = []
        for step in 0...400 {
            let time = Double(step) / 10
            let percent = (time / 2).rounded(.down) * 2
            rate.update(event(percent, bytes: UInt64(percent * 1_000_000)), isWorking: true, at: time)
            if time > 12, let speed = rate.bytesPerSecond, seen.last != speed { seen.append(speed) }
        }
        XCTAssertFalse(seen.isEmpty)
        // At most once a second, and never far off.
        XCTAssertLessThanOrEqual(seen.count, 29)
        for speed in seen { XCTAssertEqual(speed, 1_000_000, accuracy: 250_000) }
    }

    /// Time that the user takes does not count.
    func testPausesDoNotCount() {
        var rate = ProgressRate()
        run(&rate, from: 0, to: 10)
        rate.update(event(10, bytes: 10_000_000), isWorking: false, at: 10.1)
        rate.update(event(10, bytes: 10_000_000), isWorking: false, at: 500)
        XCTAssertNil(rate.secondsLeft)
        XCTAssertNil(rate.bytesPerSecond)
        run(&rate, from: 501, to: 503, percent: { $0 - 491 })
        XCTAssertEqual(rate.bytesPerSecond ?? 0, 1_000_000, accuracy: 100_000)
    }

    func testStartsAgainAfterThePasswordCheckAndForASecondTry() {
        var rate = ProgressRate()
        run(&rate, from: 0, to: 10)
        rate.update(event(0, phase: .checkingPassword), isWorking: true, at: 11)
        XCTAssertNil(rate.secondsLeft)
        run(&rate, from: 12, to: 20)
        XCTAssertNotNil(rate.secondsLeft)
        rate.update(event(0), isWorking: true, at: 21)
        XCTAssertNil(rate.secondsLeft)
    }

    func testStandingStillIsUnknown() {
        var rate = ProgressRate()
        run(&rate, from: 0, to: 60, percent: { _ in 5 })
        XCTAssertNil(rate.secondsLeft)
        XCTAssertNil(rate.bytesPerSecond)
    }

    func testTexts() {
        let texts: [(Double, String)] = [
            (0.2, "About 5 seconds left"), (5, "About 5 seconds left"), (21, "About 25 seconds left"),
            (55.1, "About 1 minute left"), (61, "About 2 minutes left"), (3500, "About 59 minutes left"),
            (3601, "About 2 hours left"), (3600, "About 1 hour left"), (1e9, "More than a day left"),
        ]
        for (seconds, text) in texts { XCTAssertEqual(timeLeftText(seconds), text) }
        XCTAssertEqual(speedText(1_500_000).suffix(2), "/s")
    }
}
