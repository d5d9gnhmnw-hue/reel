import XCTest
@testable import Reel

/// The full run of 1.0.8 caught a film from a slow server that went on for 0.6 seconds and stood again (HuntC7HeldTests, about one run in 25): the picture queue was
/// taken for full between two reads.
final class HuntM8FullQueueTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 0)
    private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func testAQueueThatLooksFullBetweenTwoReadsIsNotFull() {
        var watch = FullQueueWatch()
        XCTAssertFalse(watch.look(isFull: true, reads: 10, now: at(0)), "one look")
        XCTAssertFalse(watch.look(isFull: false, reads: 10, now: at(0.025)), "the reader waits for the file again")
        XCTAssertFalse(watch.look(isFull: true, reads: 11, now: at(0.5)), "the next piece of sound")
        // Full at every look, but the reader comes on all the time.
        for i in 1...40 { XCTAssertFalse(watch.look(isFull: true, reads: 11 + i, now: at(0.5 + Double(i) * 0.05))) }
    }

    func testAReaderThatStaysWhereItIsHasNoMoreToAsk() {
        var watch = FullQueueWatch()
        XCTAssertFalse(watch.look(isFull: true, reads: 10, now: at(0)))
        XCTAssertFalse(watch.look(isFull: true, reads: 10, now: at(0.05)))
        XCTAssertTrue(watch.look(isFull: true, reads: 10, now: at(0.11)))
        XCTAssertTrue(watch.look(isFull: true, reads: 10, now: at(3)), "and it stays so")
        XCTAssertFalse(watch.look(isFull: true, reads: 11, now: at(3.1)), "until it reads again")
    }

    func testReadsAreCountedWhenTheFileAnswers() {
        let progress = ReadProgress()
        progress.asks()
        XCTAssertEqual(progress.reads, 0)
        progress.answered()
        progress.asks()
        XCTAssertEqual(progress.reads, 1)
        progress.answered()
        XCTAssertEqual(progress.reads, 2)
    }
}
