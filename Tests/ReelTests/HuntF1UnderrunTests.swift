import XCTest
@testable import Reel

/// "Audio underruns" on real files: silence that is in the file is not one.
@MainActor
final class HuntF1UnderrunTests: XCTestCase {
    private func play(_ url: URL, until time: Double) throws -> (HybridEngine, PlaybackStatistics) {
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.load()
        engine.play()
        let end = Date().addingTimeInterval(time + 12)
        while Date() < end, engine.currentTime < time { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        return (engine, engine.statistics())
    }

    private func build(_ name: String, audioFilter: String?, shortSound: Double? = nil, seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        var filter = audioFilter
        if let shortSound { filter = "atrim=end=\(shortSound)" }
        var args = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"]
        if let filter { args += ["-af", filter] }
        return try Fixtures.make(name, args, seconds: seconds)
    }

    private func check(_ url: URL, until time: Double, label: String) throws {
        let (engine, stats) = try play(url, until: time)
        defer { engine.shutdown() }
        print("HUNTF1 underrun \(label): at \(engine.currentTime) \(stats.audioUnderrunText ?? "-")")
        XCTAssertGreaterThanOrEqual(engine.currentTime, time - 0.5, "it played that far")
        XCTAssertEqual(stats.audioUnderruns, 0, "\(label): silence that is in the file is not an underrun")
    }

    func testSoundThatEndsBeforeThePictureIsNotAnUnderrun() throws {
        try check(try build("f1-short-sound.mkv", audioFilter: nil, shortSound: 3, seconds: 12), until: 9.5, label: "ends at 3 s")
    }

    func testAHoleInTheSoundTrackIsNotAnUnderrun() throws {
        try check(try build("f1-hole-sound.mkv", audioFilter: "aselect='lt(t\\,3)+gt(t\\,8)'", seconds: 12), until: 10.5, label: "hole 3 to 8 s")
    }

    func testAHoleInTheSoundTrackOfAnMP4IsNotAnUnderrun() throws {
        try check(try build("f1-hole-sound.mp4", audioFilter: "aselect='lt(t\\,3)+gt(t\\,8)'", seconds: 12), until: 10.5, label: "hole 3 to 8 s, mp4")
    }

    func testSoundThatStartsLateIsNotAnUnderrun() throws {
        try check(try build("f1-late-sound.mkv", audioFilter: "aselect='gt(t\\,6)'", seconds: 12), until: 9.5, label: "starts at 6 s")
    }
}

/// And a shortage that is real still counts.
@MainActor
final class HuntF1ShortageTests: XCTestCase {
    override func tearDown() { HybridEngine.audioDecodeStall = nil }

    func testADecoderThatStopsIsStillAnUnderrun() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("f1-shortage.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: 20)
        HybridEngine.audioDecodeStall = (at: 3, seconds: 6)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        engine.load()
        engine.play()
        let end = Date().addingTimeInterval(25)
        while Date() < end, engine.currentTime < 8 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        let stats = engine.statistics()
        print("HUNTF1 shortage: at \(engine.currentTime) \(stats.audioUnderrunText ?? "-")")
        XCTAssertGreaterThanOrEqual(stats.audioUnderruns ?? 0, 1, "the file has sound here and none arrived")
        XCTAssertGreaterThan(stats.audioUnderrunSeconds ?? 0, 0.5)
    }
}
