import XCTest
@testable import Reel

/// Lane R's bug hunt over lane K (360 and 3D), lane J (music) and this round's spatial video, frame packing and chained Ogg code.
/// Each test is an attempt to break something; several of them found a bug.
@MainActor
final class BugHuntRTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = true
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        return model
    }

    // MARK: Spatial video lifecycle

    /// Choosing the right eye of a spatial video, then opening a flat file in the same window, then the spatial file again: nothing of the
    /// first stays on the flat file, and the choice comes back with the second view decoded again.
    func testTheRightEyeDoesNotLeakIntoTheNextFileAndComesBackWithTheVideo() throws {
        let spatial = try ProjectionDetectionTests.fixture("spatial-mvhevc.mov")
        let flat = try ProjectionDetectionTests.fixture("bands-sdr.mp4")
        for engine in [EngineSelector.Mode.automatic, .extended] {
            let prefs = Preferences(defaults: MemoryDefaults())
            prefs.resumePlayback = false; prefs.rememberTracks = true; prefs.engineMode = engine
            let model = PlayerModel(preferences: prefs); model.volume = 0
            defer { model.shutdown() }
            model.open(spatial, autoplay: false)
            spin(15) { model.status == .ready && model.projection.hasTwoViews }
            try reelSkipUnless(model.status == .ready, "the spatial fixture did not open")
            model.projection.choose(view: .rightEye)
            spin(1.0)
            XCTAssertTrue(model.projection.isActive, "\(engine): the right eye is on")
            model.open(flat, autoplay: false)
            spin(15) { model.status == .ready && model.url == flat }
            XCTAssertFalse(model.projection.isActive, "\(engine): a flat file after a spatial one is flat")
            XCTAssertFalse(model.projection.hasTwoViews)
            model.open(spatial, autoplay: false)
            spin(15) { model.status == .ready && model.url == spatial && model.projection.hasTwoViews }
            XCTAssertTrue(model.projection.isActive, "\(engine): the choice is remembered with the video")
            XCTAssertEqual(model.projection.setup.view, .rightEye)
            var pair: ProjectionFrame?
            spin(8) { pair = model.engine?.projectionSource?.projectionFrame(); return pair?.second != nil }
            XCTAssertNotNil(pair?.second, "\(engine): the second view is decoded again after the reopen")
        }
    }

    // MARK: Garbage in

    func testTheFramePackingParserSurvivesRandomBytes() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            let n = Int.random(in: 0..<200, using: &rng)
            var bytes = (0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) }
            if n > 4, Bool.random() { bytes[0] = Bool.random() ? 0x06 : 0x4E; if Bool.random() { bytes[1] = 45 } }
            for hevc in [false, true] { _ = FramePackingSEI.arrangement(inNAL: ArraySlice(bytes), hevc: hevc) }
            for size in 1...4 { _ = FramePackingSEI.nalUnits(in: bytes, lengthSize: size) }
            _ = FramePackingSEI.parse(bytes)
        }
    }

    func testTheChainDetectorSurvivesDamagedFiles() throws {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let dir = Fixtures.dir
        var rng = SystemRandomNumberGenerator()
        // Random bytes, an Ogg header cut anywhere, a page whose segment count points past the end, and pages of nonsense size.
        let header: [UInt8] = Array("OggS".utf8) + [0, 0x02] + [UInt8](repeating: 0, count: 20) + [255] + [UInt8](repeating: 255, count: 255)
        var cases: [Data] = [Data(), Data(header), Data(header + header), Data(Array(header.prefix(26)))]
        for _ in 0..<200 { cases.append(Data((0..<Int.random(in: 0..<3000, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })) }
        for cut in 0..<header.count { cases.append(Data(header.prefix(cut))) }
        for (i, data) in cases.enumerated() {
            let url = dir.appendingPathComponent("damaged-\(i % 7).ogg")
            try data.write(to: url)
            _ = OggPages.isChained(url)
        }
        XCTAssertFalse(OggPages.isChained(dir.appendingPathComponent("does-not-exist.ogg")))
    }

    func testLyricsParsingStaysFastOnHostileText() {
        let hostile = [String(repeating: "[", count: 100_000), String(repeating: "[00:", count: 50_000), String(repeating: "[00:01.00]", count: 20_000) + "x",
                       String(repeating: "<00:01>", count: 40_000), String(repeating: "[offset:+5]\n", count: 10_000), String(repeating: "[99:99.999]a\n", count: 10_000)]
        for text in hostile {
            let start = Date()
            let lyrics = Lyrics.parse(text)
            _ = lyrics.currentLine(at: 5)
            _ = lyrics.cues()
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "a \(text.count)-character hostile text must not stall the lyrics page")
        }
    }
}
