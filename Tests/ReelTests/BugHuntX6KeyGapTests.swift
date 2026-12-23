import XCTest
@testable import Reel

/// Hunt X6, area 4: the key-picture gap measure at its boundaries and for a file with two video tracks.
final class BugHuntX6KeyGapTests: XCTestCase {
    private func make(_ gops: [Int], seconds: Int = 30) throws -> URL {
        try reelSkipUnless(Fixtures.available, "no ffmpeg")
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("x6-gap-\(UUID().uuidString.prefix(8)).mkv")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        var args = ["-v", "error", "-y"]
        for _ in gops { args += ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=\(seconds)"] }
        for i in gops.indices { args += ["-map", "\(i):v"] }
        for (i, g) in gops.enumerated() { args += ["-c:v:\(i)", "libx264", "-g:v:\(i)", "\(g)", "-keyint_min:v:\(i)", "\(g)", "-sc_threshold:v:\(i)", "0"] }
        args += ["-pix_fmt", "yuv420p", url.path]
        let p = Process(); p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg); p.arguments = args; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return url
    }

    /// With two video tracks, the answer for each one is its own (the measure is cached per file, so the track has to be part of the key).
    func testEachVideoTrackGetsItsOwnMeasure() throws {
        let url = try make([50, 500])    // track 0: every 2 s; track 1: every 20 s
        let second = try XCTUnwrap(KeyPictureGap.measure(url: url, videoIndex: 1))
        let first = try XCTUnwrap(KeyPictureGap.measure(url: url, videoIndex: 0))
        XCTAssertEqual(second.longestGap, 20, accuracy: 0.3)
        XCTAssertEqual(first.longestGap, 2, accuracy: 0.3, "track 0 was given track 1's cached answer")
    }

    /// Exactly at the limit a copy is still offered; just above it is not.
    func testTheLimitIsInclusive() throws {
        let atLimit = try make([200])      // 8 s
        let over = try make([225])         // 9 s
        let a = try XCTUnwrap(KeyPictureGap.measure(url: atLimit)), b = try XCTUnwrap(KeyPictureGap.measure(url: over))
        XCTAssertEqual(a.longestGap, 8, accuracy: 0.1); XCTAssertEqual(b.longestGap, 9, accuracy: 0.1)
        let planA = StreamPlan.make(info: try Demuxer(url: atLimit).info, keyGap: a), planB = StreamPlan.make(info: try Demuxer(url: over).info, keyGap: b)
        XCTAssertEqual(planA.video, .copy)
        if case .encode = planB.video {} else { XCTFail("9 s gap must re-encode") }
    }
}
