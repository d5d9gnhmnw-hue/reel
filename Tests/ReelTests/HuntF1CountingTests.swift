import XCTest
@testable import Reel

/// The counting rules with injected pictures: real losses still count, unknowns are left out, and stale pictures cost nothing.
final class HuntF1CountingTests: XCTestCase {
    private func feed(_ counter: FrameGapCounter, _ times: [Double], lag: Double = 0.002, rate: Float = 1, blind: Double = 0) {
        for t in times { counter.note(display: t, clock: t + lag, rate: rate, blind: blind) }
    }

    private func counter(fps: Double) -> FrameGapCounter {
        let counter = FrameGapCounter()
        counter.setFrameRate(fps)
        counter.setPictureTimes(SteadyTimes(fps: fps))
        return counter
    }

    func testPicturesLeftOutAreCountedAtEveryCommonRate() {
        for fps in [24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60] {
            let counter = counter(fps: fps)
            let all = (0..<200).map { Double($0) / fps }
            feed(counter, all.enumerated().filter { ![40, 41, 42, 100].contains($0.offset) }.map(\.element), blind: 0.005)
            XCTAssertEqual(counter.readout.dropped, 4, "\(fps) fps")
        }
    }

    func testALongGapTheFileHasIsNothing() {
        let counter = FrameGapCounter()
        counter.setFrameRate(60)
        counter.setPictureTimes(ListedTimes(times: [0, 0.033, 0.066, 0.6, 0.617, 1.4, 1.433]))
        feed(counter, [0, 0.033, 0.066, 0.6, 0.617, 1.4, 1.433])
        XCTAssertEqual(counter.readout.dropped, 0)
        counter.reset()
        feed(counter, [0, 0.066])
        XCTAssertEqual(counter.readout.dropped, 1, "and the one the file has in between is missed")
    }

    func testWithNoPictureTimesThereIsNoDroppedFigure() {
        let counter = FrameGapCounter()
        counter.setFrameRate(30)
        feed(counter, [0, 0.033, 0.3, 0.9])
        XCTAssertNil(counter.readout.dropped)
        XCTAssertEqual(counter.readout.frames, 4)
    }

    func testAPictureThatMayHaveComeAndGoneWhileNobodyLookedIsNotCalledLost() {
        let counter = counter(fps: 30)
        feed(counter, [0, 1.0 / 30])
        counter.note(display: 3.0 / 30, clock: 3.0 / 30 + 0.002, rate: 1, blind: 0.05)
        XCTAssertEqual(counter.readout.dropped, 0)
        XCTAssertEqual(counter.readout.late, 0)
    }

    func testPicturesFromTheOldPlaceDuringASeekAreNotCompared() {
        let counter = counter(fps: 30)
        feed(counter, [10, 10 + 1.0 / 30])
        counter.beginSeek()
        feed(counter, [10 + 2.0 / 30, 10 + 3.0 / 30])
        counter.endSeek()
        feed(counter, [10.5, 10.5 + 1.0 / 30])
        XCTAssertEqual(counter.readout.dropped, 0)
        // A stale picture arriving after the seek landed: the clock is already elsewhere.
        counter.endSeek()
        counter.note(display: 10.6, clock: 11.4, rate: 1)
        counter.note(display: 11.4, clock: 11.402, rate: 1)
        XCTAssertEqual(counter.readout.dropped, 0)
    }

    func testAnOldPictureAfterASeekBackDoesNotStopLateCounting() {
        for oldClock in [100.002, 10.0] {
            let counter = FrameGapCounter()
            counter.setFrameRate(24)
            counter.reset()
            counter.note(display: 100, clock: oldClock, rate: 1)
            feed(counter, (0..<480).map { 10 + Double($0) / 24 }, lag: 0.030)
            XCTAssertGreaterThan(counter.readout.late, 450, "old picture noticed at clock \(oldClock)")
        }
    }

    func testAtHighSpeedThePollingDelayIsNotLateness() {
        let counter = FrameGapCounter()
        counter.setFrameRate(30)
        feed(counter, (0..<400).map { Double($0) / 30 }, lag: 8 * 0.008, rate: 8)
        XCTAssertEqual(counter.readout.late, 0, "8 ms of real time at 8x")
        feed(counter, (400..<500).map { Double($0) / 30 }, lag: 8 * 0.030, rate: 8)
        XCTAssertEqual(counter.readout.late, 100, "30 ms of real time is late")
    }
}

struct ListedTimes: PictureTimes {
    var times: [Double]
    func pictures(between first: Double, and second: Double) -> [Double]? { times.filter { $0 > first + 0.0005 && $0 < second - 0.0005 } }
}
