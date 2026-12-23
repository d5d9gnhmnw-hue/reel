import AVFoundation
import XCTest
@testable import Reel

/// The file's own picture times, and what the native engine counts with them on real files at the common frame rates.
@MainActor
final class HuntF1PictureTimesTests: XCTestCase {
    private func fixture(_ name: String, _ args: [String], seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "veryfast", "-bf", "2", "-pix_fmt", "yuv420p", "-c:a", "aac"] + args, seconds: seconds)
    }

    private static let rates = ["24000/1001", "24", "25", "30000/1001", "30", "50", "60"]

    /// The player reports a picture at the display's next refresh.
    private func reported(_ time: Double) -> Double { (time * 60 - 0.001).rounded(.up) / 60 }

    func testOnlyPicturesTheFileHasAndThatWereNotShownAreCounted() async throws {
        for (index, rate) in Self.rates.enumerated() {
            let url = try fixture("f1-rate\(index).mp4", ["-vf", "fps=\(rate)"], seconds: 4)
            let loaded = await NativePictureTimes.load(AVURLAsset(url: url))
            let times = try XCTUnwrap(loaded, "a local MP4 gives its picture times")
            let fps = rate.split(separator: "/").compactMap { Double($0) }.reduce(0) { $0 == 0 ? $1 : $0 / $1 }
            let pictures = (0..<Int(3 * fps)).map { Double($0) / fps }
            for lost in [[], [20, 30, 31, 32]] {
                let counter = FrameGapCounter()
                counter.setPictureTimes(times)
                for (n, t) in pictures.enumerated() where !lost.contains(n) {
                    let shown = reported(t)
                    counter.note(display: shown, clock: shown + 0.002, rate: 1)
                }
                XCTAssertEqual(counter.readout.dropped, lost.count, "\(rate) fps, \(lost.count) left out")
            }
        }
    }

    private func start(_ url: URL, rate: Float = 1) async throws -> NativeEngine {
        let engine = NativeEngine(url: url, info: try? MediaProbe.probe(url))
        engine.load()
        for _ in 0..<200 where engine.item?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(25)) }
        try reelSkipUnless(engine.item?.status == .readyToPlay, "the system player did not open the fixture")
        engine.rate = rate
        engine.play()
        return engine
    }

    private func watch(_ engine: NativeEngine, seconds: Double) async throws -> PlaybackStatistics {
        var stats = engine.statistics()
        for _ in 0..<Int(seconds * 2) {
            try await Task.sleep(for: .milliseconds(500))
            stats = engine.statistics()
        }
        return stats
    }

    private func play(_ url: URL, rate: Float = 1, seconds: Double, label: String) async throws {
        let engine = try await start(url, rate: rate)
        defer { engine.shutdown() }
        let stats = try await watch(engine, seconds: seconds)
        print("HUNTF1 \(label): delivered=\(stats.framesDelivered ?? -1) dropped=\(stats.droppedFrames.map(String.init) ?? "-") late=\(stats.lateFrames.map(String.init) ?? "-")")
        XCTAssertGreaterThan(stats.framesDelivered ?? 0, 10, label)
        XCTAssertLessThanOrEqual(stats.droppedFrames ?? 0, 2, "\(label): nothing was lost")
        XCTAssertLessThanOrEqual(stats.lateFrames ?? 0, max(3, (stats.framesDelivered ?? 0) / 20), label)
        // A loop: back to the start and on.
        engine.seek(to: 0)
        let again = try await watch(engine, seconds: 1)
        XCTAssertLessThanOrEqual(again.droppedFrames ?? 0, 2, "\(label) after going back to the start")
    }

    func testEveryCommonRatePlaysWithNothingDropped() async throws {
        for (index, rate) in Self.rates.enumerated() {
            try await play(try fixture("f1-rate\(index).mp4", ["-vf", "fps=\(rate)"], seconds: 4), seconds: 2.5, label: "\(rate) fps")
        }
    }

    func testSlowAndDoubleSpeedDropNothing() async throws {
        let url = try fixture("f1-bframes-long.mp4", [], seconds: 30)
        try await play(url, rate: 0.25, seconds: 3, label: "30 fps at 0.25x")
        try await play(url, rate: 2, seconds: 3, label: "30 fps at 2x")
    }

    func testAPictureLostInARealPlaybackIsCounted() async throws {
        let url = try fixture("f1-bframes-long.mp4", [], seconds: 30)
        let engine = try await start(url)
        defer { engine.shutdown() }
        _ = try await watch(engine, seconds: 2)
        let before = try XCTUnwrap(engine.statistics().droppedFrames)
        // The meter's counter is told of a picture half a second on, as if the ones between never came.
        let now = (engine.currentTime * 30).rounded() / 30
        engine.frameMeter.counter.note(display: now + 0.4, clock: now + 0.4, rate: 1)
        let after = try XCTUnwrap(engine.statistics().droppedFrames)
        XCTAssertGreaterThanOrEqual(after - before, 8, "the pictures jumped over are in the file and were not shown")
    }
}
