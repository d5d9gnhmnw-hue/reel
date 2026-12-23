import XCTest
@testable import Reel

// MARK: - Timestamps that jump (audit ENGINES 1): joined and cut recordings, and the 33-bit wrap

/// Fixtures made by joining transport and program streams byte for byte, the way `cat` or a cutting tool does.
enum E1Joined {
    static let h264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac"]
    static let mpeg2 = ["-c:v", "mpeg2video", "-b:v", "1M", "-g", "15", "-c:a", "mp2", "-f", "dvd"]

    static func part(_ name: String, _ codecs: [String], offset: Double, seconds: Double = 4) throws -> URL {
        try Fixtures.make(name, codecs + ["-output_ts_offset", "\(offset)"], seconds: seconds)
    }

    static func join(_ name: String, _ parts: [URL]) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        var data = Data()
        for p in parts { data.append(try Data(contentsOf: p)) }
        try data.write(to: url)
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    static func forward(_ ext: String = "ts") throws -> URL {
        let codecs = ext == "mpg" ? mpeg2 : h264
        return try join("e1-forward.\(ext)", [try part("e1-first.\(ext)", codecs, offset: 0), try part("e1-later.\(ext)", codecs, offset: 500)])
    }

    static func backward(_ ext: String = "ts") throws -> URL {
        let codecs = ext == "mpg" ? mpeg2 : h264
        return try join("e1-backward.\(ext)", [try part("e1-later.\(ext)", codecs, offset: 500), try part("e1-first.\(ext)", codecs, offset: 0)])
    }

    /// One recording whose 33-bit clock wraps four seconds in.
    static func wrapping() throws -> URL { try part("e1-wrap.ts", h264, offset: 95438.3, seconds: 8) }
}

@MainActor
final class HuntE1JoinedPlaybackTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        var endedAt: Date?
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { endedAt = Date() }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// Plays 8 seconds of film in two parts: the clock and pictures go on over the join, and the end comes after both parts.
    private func plays(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        let name = url.lastPathComponent
        let start = Date()
        engine.play()
        spin(5.5)
        let at = engine.currentTime
        XCTAssertNil(events.endedAt, "\(name): ended after \(events.endedAt.map { $0.timeIntervalSince(start) } ?? 0) s", file: file, line: line)
        XCTAssertEqual(at, 5.5, accuracy: 1, "\(name): the clock goes on over the join", file: file, line: line)
        let frames = engine.diagnostics.videoFrames
        spin(1)
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, frames + 10, "\(name): pictures go on after the join", file: file, line: line)
        XCTAssertEqual(engine.duration, 8, accuracy: 0.6, "\(name): the length shown", file: file, line: line)
        spin(6) { events.endedAt != nil }
        let took = events.endedAt.map { $0.timeIntervalSince(start) }
        XCTAssertNotNil(took, "\(name): never ended (at \(engine.currentTime))", file: file, line: line)
        XCTAssertEqual(took ?? 0, 8, accuracy: 1.2, "\(name): the end comes after both parts", file: file, line: line)
        XCTAssertNil(events.failure, file: file, line: line)
    }

    /// Seeking into the second part, back into the first, and into the second again lands where it says.
    private func seeks(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        for target in [6.0, 2.0, 7.0, 4.5, 0.5] {
            engine.seek(to: target)
            spin(4) { engine.firstFrameSpan != nil && engine.lastSeekFirstFrameMs != nil }
            let name = url.lastPathComponent
            let span = engine.firstFrameSpan
            XCTAssertNotNil(span, "\(name): no picture for a seek to \(target)", file: file, line: line)
            XCTAssertEqual(span?.start ?? -100, target, accuracy: 0.2, "\(name): seek to \(target)", file: file, line: line)
            XCTAssertEqual(engine.currentTime, target, accuracy: 0.2, "\(name): clock after a seek to \(target)", file: file, line: line)
        }
    }

    private func needFFmpeg() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures") }

    func testAForwardJumpPlaysOn() throws { try needFFmpeg(); try plays(try E1Joined.forward()) }
    func testABackwardJumpPlaysOn() throws { try needFFmpeg(); try plays(try E1Joined.backward()) }
    func testJoinedProgramStreamsPlayOn() throws { try needFFmpeg(); try plays(try E1Joined.forward("mpg")); try plays(try E1Joined.backward("mpg")) }
    func testAClockThatWrapsPlaysFromTheStartToTheEnd() throws { try needFFmpeg(); try plays(try E1Joined.wrapping()) }
    func testSeekingInAForwardJoinLands() throws { try needFFmpeg(); try seeks(try E1Joined.forward()) }
    func testSeekingInABackwardJoinLands() throws { try needFFmpeg(); try seeks(try E1Joined.backward()) }
    func testSeekingInJoinedProgramStreamsLands() throws { try needFFmpeg(); try seeks(try E1Joined.backward("mpg")) }
    func testSeekingAcrossTheWrapLands() throws { try needFFmpeg(); try seeks(try E1Joined.wrapping()) }
}
