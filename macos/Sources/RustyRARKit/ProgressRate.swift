import FinderShared
import Foundation

/// The speed and the time left, made steady enough to read. Those of the engine jump, because it
/// starts to measure again every second.
public struct ProgressRate {
    /// Nil while not known. Changes at most once a second.
    public private(set) var bytesPerSecond: Double?
    public private(set) var secondsLeft: Double?

    private struct Sample {
        var time: TimeInterval
        var percent: Double
        var bytes: UInt64
    }

    /// The speed is that of these last seconds.
    private static let window: TimeInterval = 10
    private var samples: [Sample] = []

    public init() {}

    /// - Parameters:
    ///   - isWorking: false while the job is paused or a question is open.
    ///   - time: seconds on a clock that never goes back.
    public mutating func update(_ event: ProgressEvent, isWorking: Bool, at time: TimeInterval) {
        guard isWorking, event.phase == nil else {
            // The time that passes now says nothing about the speed.
            self = ProgressRate()
            return
        }
        if let last = samples.last {
            // Begun again, for example with another password.
            if event.percent < last.percent || event.bytesDone < last.bytes { self = ProgressRate() }
        }
        if let last = samples.last, time - last.time < 0.999 { return }
        samples.append(Sample(time: time, percent: event.percent, bytes: event.bytesDone))
        while samples.count > 2, time - samples[1].time >= Self.window { samples.removeFirst() }

        let first = samples[0]
        let elapsed = time - first.time
        // The first second is often not like the others.
        guard elapsed > 0.9 else { return }
        let bytes = Double(event.bytesDone - first.bytes)
        bytesPerSecond = bytes > 0 ? bytes / elapsed : nil
        let percent = event.percent - first.percent
        secondsLeft = percent > 0 && elapsed > 2.5 ? max(100 - event.percent, 0) / percent * elapsed : nil
    }
}

/// Rounded up, so that it does not change all the time and seldom promises too much.
public func timeLeftText(_ seconds: Double) -> String {
    let fives = (max(seconds, 1) / 5).rounded(.up) * 5
    if fives < 60 { return fill(L("About %@ seconds left"), "\(Int(fives))") }
    let minutes = (seconds / 60).rounded(.up)
    if minutes <= 1 { return L("About 1 minute left") }
    if minutes < 60 { return fill(L("About %@ minutes left"), "\(Int(minutes))") }
    let hours = (seconds / 3600).rounded(.up)
    if hours <= 1 { return L("About 1 hour left") }
    return hours <= 24 ? fill(L("About %@ hours left"), "\(Int(hours))") : L("More than a day left")
}

public func speedText(_ bytesPerSecond: Double) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    // "Zero KB" would be a word.
    formatter.allowsNonnumericFormatting = false
    return fill(L("%@/s"), formatter.string(fromByteCount: Int64(min(max(bytesPerSecond, 0), 1e18))))
}
