import XCTest
@testable import Reel

/// HLS from a master playlist served on the loopback stub: which picture quality plays by default, the Quality picker, and the audio renditions.
@MainActor
final class HLSVariantTests: XCTestCase {
    private var server: StubServer!

    /// Two picture variants (320x180 and 640x360) and two sound renditions (English, German) in one master playlist.
    static func makeHLS() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let dir = Fixtures.dir.appendingPathComponent("hls-multi", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.appendingPathComponent("master.m3u8").path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
            p.currentDirectoryURL = dir
            p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                           "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-t", "6", "-map", "0:v", "-map", "0:v", "-map", "1:a", "-map", "2:a",
                           "-s:v:0", "320x180", "-b:v:0", "200k", "-s:v:1", "640x360", "-b:v:1", "600k", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-sc_threshold", "0",
                           "-c:a", "aac", "-b:a", "64k", "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", "-master_pl_name", "master.m3u8",
                           "-var_stream_map", "v:0,agroup:aud v:1,agroup:aud a:0,agroup:aud,name:english,language:eng,default:yes a:1,agroup:aud,name:german,language:deu", "v%v.m3u8"]
            p.standardError = Pipe(); p.standardOutput = Pipe()
            try p.run(); p.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: dir.appendingPathComponent("master.m3u8").path), "could not make the HLS fixture")
        return dir
    }

    override func setUpWithError() throws {
        let dir = try Self.makeHLS()
        server = try StubServer()
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            server.serve("/hls/\(name)", data: try Data(contentsOf: dir.appendingPathComponent(name)))
        }
    }

    override func tearDown() { server?.stop() }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func open() -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(server.base("/hls/master.m3u8"), autoplay: false)
        spin(40) { model.status == .ready }
        return model
    }

    func testAutomaticPlaysTheBestPictureOfAMasterPlaylistNotTheFirstOneListed() throws {
        let model = open()
        XCTAssertEqual(model.status, .ready)
        let stats = try XCTUnwrap(model.engine?.statistics())
        XCTAssertTrue(stats.videoCodec?.contains("640×360") == true, "Automatic is the highest quality offered, not the 320x180 variant that happens to be listed first: \(stats.videoCodec ?? "nil")")
        model.shutdown()
    }

    func testTheQualityPickerListsEveryVariantAndSwitchesTheRunningPicture() throws {
        let model = open()
        XCTAssertNil(model.variantUnavailableReason)
        XCTAssertEqual(model.videoVariants.map { PlayerModel.variantTitle($0) }.count, 2)
        let titles = model.videoVariants.map { PlayerModel.variantTitle($0) }
        XCTAssertTrue(titles[0].hasPrefix("320×180") && titles[0].contains("Mb/s"), titles[0])
        XCTAssertTrue(titles[1].hasPrefix("640×360"), titles[1])
        XCTAssertTrue(try XCTUnwrap(model.variantStatistics).hasSuffix("Automatic, the best of 2"), model.variantStatistics ?? "nil")
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        let low = try XCTUnwrap(model.videoVariants.first)
        model.selectVideoVariant(low.index)
        XCTAssertEqual(engine.currentVideoStreamIndex, low.index)
        spin(10) { engine.statistics().videoCodec?.contains("320×180") == true }
        XCTAssertTrue(engine.statistics().videoCodec?.contains("320×180") == true, engine.statistics().videoCodec ?? "nil")
        XCTAssertTrue(try XCTUnwrap(model.variantStatistics).contains("chosen, 2 offered"))
        model.selectVideoVariant(nil)
        XCTAssertEqual(engine.currentVideoStreamIndex, model.info?.primaryVideo?.index)
        XCTAssertTrue(engine.statistics().videoCodec?.contains("640×360") == true)
        model.shutdown()
    }

    func testChangingTheQualityKeepsThePlaceInTheStream() throws {
        let model = open()
        model.seek(to: 3.0)
        spin(10) { abs(model.currentTime - 3) < 0.6 }
        let before = model.currentTime
        let low = try XCTUnwrap(model.videoVariants.first)
        model.selectVideoVariant(low.index)
        spin(3)
        XCTAssertEqual(model.currentTime, before, accuracy: 1.0, "the picture changes, the position does not go back to the start")
        model.shutdown()
    }

    func testTheAudioRenditionsAreInTheAudioMenuAndSwitchTheSoundThatPlays() throws {
        let model = open()
        XCTAssertEqual(model.audioTracks.count, 2, "English and German")
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        let english = try XCTUnwrap(model.info?.audioStreams.first { $0.language == "eng" })
        let german = try XCTUnwrap(model.info?.audioStreams.first { $0.language == "deu" })
        XCTAssertEqual(engine.currentAudioStreamIndex, english.index, "the default rendition")
        let track = try XCTUnwrap(model.audioTracks.first { $0.id.hasSuffix(String(german.index)) })
        model.selectAudioTrack(track.id)
        XCTAssertEqual(engine.currentAudioStreamIndex, german.index)
        XCTAssertEqual(model.selectedAudioTrackID, track.id)
        model.shutdown()
    }

    func testAnOrdinaryFileHasNoQualityPicker() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertTrue(model.videoVariants.isEmpty)
        XCTAssertNotNil(model.variantUnavailableReason)
        XCTAssertNil(model.variantStatistics)
    }
}
