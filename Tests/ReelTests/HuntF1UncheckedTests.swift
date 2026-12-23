import AVFoundation
import XCTest
@testable import Reel

/// What the meter could not see is said, not counted as nothing lost.
@MainActor
final class HuntF1UncheckedTests: XCTestCase {
    private func counter() -> FrameGapCounter {
        let counter = FrameGapCounter()
        counter.setFrameRate(60)
        counter.setPictureTimes(ListedTimes(times: (0..<200).map { Double($0) / 60 }))
        for i in 0..<60 { counter.note(display: Double(i) / 60, clock: Double(i) / 60 + 0.002, rate: 1) }
        return counter
    }

    func testPicturesThatCameAndWentWhileNobodyLookedAreCountedApart() {
        let counter = counter()
        // The timer was held up for 50 ms: pictures 60 and 61 were never seen, and nobody can say whether they were shown.
        counter.note(display: 62.0 / 60, clock: 62.0 / 60 + 0.002, rate: 1, blind: 0.05)
        XCTAssertEqual(counter.readout.dropped, 0)
        XCTAssertEqual(counter.readout.unchecked, 2)
        // One missed with the timer on time is still a loss.
        counter.note(display: 64.0 / 60, clock: 64.0 / 60 + 0.002, rate: 1, blind: 0.005)
        XCTAssertEqual(counter.readout.dropped, 1)
        XCTAssertEqual(counter.readout.unchecked, 2)
    }

    func testThePanelSaysHowManyWereNotChecked() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("f1-unchecked.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let engine = NativeEngine(url: url, info: try? MediaProbe.probe(url))
        engine.load()
        defer { engine.shutdown() }
        for _ in 0..<200 where engine.item?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(25)) }
        // Paused, so the meter is not attached and only what is noted here is counted.
        let counter = engine.frameMeter.counter
        counter.setFrameRate(60)
        counter.setPictureTimes(ListedTimes(times: (0..<200).map { Double($0) / 60 }))
        counter.note(display: 0, clock: 0.002, rate: 1)
        counter.note(display: 3.0 / 60, clock: 3.0 / 60 + 0.002, rate: 1, blind: 0.05)
        let stats = engine.statistics()
        XCTAssertEqual(StatisticsOverlay.framesSummary(stats), "2 delivered · 0 dropped · 2 not checked · 0 late")
    }
}
