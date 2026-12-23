import AppKit
import CFFmpeg
import XCTest
@testable import Reel

/// The presentation times of copied pictures: nothing waits past a restart of the clock.
final class HuntC5TimesTests: XCTestCase {
    private func packets(_ list: [(dts: Int64, pts: Int64?)]) -> [Packet] {
        list.enumerated().compactMap { n, t in
            guard let p = Packet() else { return nil }
            p.pointer.pointee.stream_index = 0
            p.pointer.pointee.dts = t.dts
            p.pointer.pointee.pts = t.pts ?? REEL_AV_NOPTS_VALUE
            p.pointer.pointee.duration = 3600
            p.pointer.pointee.pos = Int64(n)
            if n == 0 { p.pointer.pointee.flags |= AV_PKT_FLAG_KEY }
            return p
        }
    }

    /// Runs the packets through; returns each one's time and how many had been read when it came out.
    private func run(_ list: [(dts: Int64, pts: Int64?)], reorders: Bool = false) -> (pts: [Int64], readWhenOut: [Int]) {
        var source = packets(list)[...]
        var read = 0
        let times = PresentationTimes { _ in (AVRational(num: 1, den: 90_000), reorders) }
        var pts: [Int64] = [], readWhenOut: [Int] = []
        while let (packet, code) = times.next({
            if let p = source.popFirst() { read += 1; return (p, 0) }
            return Packet().map { ($0, REEL_AVERROR_EOF) }
        }) {
            if code != 0 { break }
            pts.append(packet.pts); readWhenOut.append(read)
        }
        return (pts, readWhenOut)
    }

    /// I B B P, where only the B-pictures are shown when they are decoded, then the clock starts again.
    func testAWaitingPictureEndsAtARestartOfTheClockBothWays() {
        for next: Int64 in [100, 90_000_000] {
            let list: [(Int64, Int64?)] = [(900_000, nil), (903_600, 903_600), (907_200, 907_200), (910_800, nil), (next, nil), (next + 3600, next + 3600), (next + 7200, nil), (next + 10_800, nil)]
            let out = run(list)
            XCTAssertEqual(out.pts[0], 910_800)
            XCTAssertEqual(out.pts[3], 914_400, "the last picture of the old clock was given the new one's time (next \(next))")
            XCTAssertEqual(out.readWhenOut[3], 5, "it waited for the next part's clock to pass it (next \(next))")
            XCTAssertEqual(out.pts[4], next + 7200)
            XCTAssertEqual(out.pts.count, list.count)
        }
    }

    func testH264WithoutATimeOnItsFirstPictureIsLeftForTheWriterToRefuse() {
        let out = run([(0, nil), (3600, nil), (7200, nil)], reorders: true)
        XCTAssertEqual(out.pts, [REEL_AV_NOPTS_VALUE, REEL_AV_NOPTS_VALUE, REEL_AV_NOPTS_VALUE])
    }
}

/// The look at a source that does not answer (stubbed): no encoder is blamed, and a canceled job that comes back reads canceled.
@MainActor
final class HuntC5ProbeStuckTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testALookThatNeverAnswersIsNotBlamedOnTheEncoder() throws {
        _ = NSApplication.shared
        let scratch = try X5.scratch("c5probe")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); try? FileManager.default.removeItem(at: scratch) }
        let q = ConversionQueue()
        q.stuckAfter = 0.5
        q.prober = { _, _ in _ = gate.wait(timeout: .now() + 30); throw ConvertError.cancelled }
        var r = ConvertRequest(source: scratch.appendingPathComponent("a.mp4"), destination: scratch.appendingPathComponent("b.mp4"), preset: .appleHEVC)
        r.container = .mp4
        let job = q.enqueue(r)
        spin(0.3)
        q.cancel(job)
        spin(8) { job.state.isFinal }
        XCTAssertEqual(job.state, .failed(ConversionQueue.readStuckMessage))
        XCTAssertFalse(q.encoderNotAnswering)
        gate.signal()
        spin(5) { job.state == .cancelled }
        XCTAssertEqual(job.state, .cancelled, "it came back as canceled")
    }
}
