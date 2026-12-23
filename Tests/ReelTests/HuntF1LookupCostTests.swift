import AVFoundation
import XCTest
@testable import Reel

/// Looking a picture up must cost the same late in a long file as at its start.
final class HuntF1LookupCostTests: XCTestCase {
    private static func longFile() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let minute = try Fixtures.make("f1-minute60.mp4", ["-vf", "fps=60", "-c:v", "libx264", "-preset", "ultrafast", "-bf", "2", "-pix_fmt", "yuv420p", "-an"], seconds: 60)
        let hour = Fixtures.dir.appendingPathComponent("f1-hour60.mp4")
        if !FileManager.default.fileExists(atPath: hour.path) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
            process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-stream_loop", "59", "-i", minute.path, "-c", "copy", hour.path]
            try process.run()
            process.waitUntilExit()
            try reelSkipUnless(process.terminationStatus == 0, "ffmpeg could not build the long file")
        }
        return hour
    }

    /// Seconds for 300 lookups in a row, one picture missed in each, starting at picture `first`.
    private func cost(_ times: NativePictureTimes, from first: Int) -> Double {
        let start = Date()
        for i in 0..<300 {
            let n = first + i * 2
            let found = times.pictures(between: Double(n) / 60, and: Double(n + 2) / 60)
            XCTAssertEqual(found?.count, 1, "picture \(n + 1)")
            XCTAssertEqual(found?.first ?? 0, Double(n + 1) / 60, accuracy: 0.001)
        }
        return Date().timeIntervalSince(start)
    }

    func testTheCostDoesNotGrowWithThePosition() async throws {
        let loaded = await NativePictureTimes.load(AVURLAsset(url: try Self.longFile()))
        let times = try XCTUnwrap(loaded)
        let early = (0..<3).map { cost(times, from: 600 + $0 * 700) }.min()!
        let late = (0..<3).map { cost(times, from: 200_000 + $0 * 700) }.min()!
        print(String(format: "HUNTF1 LOOKUP 300 lookups: at 10 s %.1f ms, at 3,333 s %.1f ms", early * 1000, late * 1000))
        XCTAssertLessThan(late, early * 3 + 0.015)
    }

    /// Jumps back and forth give what a fresh reader gives.
    func testAnyOrderOfLookupsGivesTheSameAnswers() async throws {
        let asset = AVURLAsset(url: try Self.longFile())
        let loaded = await NativePictureTimes.load(asset)
        let kept = try XCTUnwrap(loaded)
        for n in [5_000, 5_002, 5_000, 4_900, 5_050, 100_000, 100_001, 30, 0, 1, 215_990, 215_995, 700, 702, 760] {
            let other = await NativePictureTimes.load(asset)
            let fresh = try XCTUnwrap(other)
            let a = Double(n) / 60, b = Double(n + 4) / 60
            XCTAssertEqual(kept.pictures(between: a, and: b), fresh.pictures(between: a, and: b), "picture \(n)")
        }
    }
}
