import XCTest
@testable import Reel

final class FrameDropTests: XCTestCase {
    private let frame = 1.0 / 24

    func testOnTimeFrameIsNotLate() {
        XCTAssertFalse(LateFrameCounter.isLate(presentation: 11, duration: frame, clock: 10, rate: 1, runningSince: 5))
        // Slightly behind, within half a frame.
        XCTAssertFalse(LateFrameCounter.isLate(presentation: 9.99, duration: frame, clock: 10, rate: 1, runningSince: 5))
    }

    func testBehindByMoreThanHalfAFrameIsLate() {
        XCTAssertTrue(LateFrameCounter.isLate(presentation: 9.9, duration: frame, clock: 10, rate: 1, runningSince: 5))
    }

    func testPausedOrNotRunningIsNeverLate() {
        XCTAssertFalse(LateFrameCounter.isLate(presentation: 1, duration: frame, clock: 10, rate: 0, runningSince: 5))
        XCTAssertFalse(LateFrameCounter.isLate(presentation: 1, duration: frame, clock: 10, rate: 1, runningSince: nil))
    }

    func testGracePeriodAfterSeek() {
        XCTAssertFalse(LateFrameCounter.isLate(presentation: 9, duration: frame, clock: 10.1, rate: 1, runningSince: 10))
        XCTAssertTrue(LateFrameCounter.isLate(presentation: 9, duration: frame, clock: 10.3, rate: 1, runningSince: 10))
    }

    func testCounterIgnoresPausedAndGraceThenCounts() {
        let c = LateFrameCounter()
        c.note(presentation: 1, duration: frame, clock: 10, rate: 0)      // paused / prebuffering
        c.note(presentation: 1, duration: frame, clock: 10, rate: 1)      // first running frame: starts grace
        c.note(presentation: 1, duration: frame, clock: 10.1, rate: 1)    // inside grace
        XCTAssertEqual(c.late, 0)
        c.note(presentation: 10.2, duration: frame, clock: 10.3, rate: 1) // late
        c.note(presentation: 11, duration: frame, clock: 10.3, rate: 1)   // on time
        XCTAssertEqual(c.late, 1)
        XCTAssertEqual(c.considered, 2)
    }

    func testSeekKeepsCountsButRestartsGrace() {
        let c = LateFrameCounter()
        c.note(presentation: 0, duration: frame, clock: 5, rate: 1)
        c.note(presentation: 4, duration: frame, clock: 5.5, rate: 1)
        XCTAssertEqual(c.late, 1)
        c.reset()
        c.note(presentation: 30, duration: frame, clock: 60, rate: 1)     // seek target frames are far behind
        c.note(presentation: 1, duration: frame, clock: 60.1, rate: 1)
        XCTAssertEqual(c.late, 1, "counts survive, grace restarted")
    }

    func testThreadSafety() {
        let c = LateFrameCounter()
        c.note(presentation: 0, duration: frame, clock: 0, rate: 1)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<1000 { c.note(presentation: 0, duration: frame, clock: 1, rate: 1); _ = c.late }
        }
        XCTAssertEqual(c.late, 8000)
    }

    func testSummaryRowForExtendedEngine() {
        var st = PlaybackStatistics(engine: .extended)
        st.deliveryRate = 59.94; st.framesDelivered = 3412; st.droppedFrames = 0; st.lateFrames = 2
        XCTAssertEqual(StatisticsOverlay.framesSummary(st), "59.9 fps · 3,412 delivered · 0 dropped · 2 late")
        var native = PlaybackStatistics(engine: .native)
        native.framesDelivered = 3412; native.droppedFrames = 1
        XCTAssertEqual(StatisticsOverlay.framesSummary(native), "3412 delivered · 1 dropped")
    }
}
