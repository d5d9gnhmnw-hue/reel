import XCTest
@testable import Reel

/// MPEG-TS programs (Video ▸ Program) and several video streams (Video ▸ Video Track): the probe, the narrowing of the stream list, switching in
/// the extended engine, remembered choices, and hostile files (a program table that changes halfway, a switch during the open).
@MainActor
final class ProgramAndVideoTrackTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func ffmpeg(_ args: [String]) throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try reelSkipUnless(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y"] + args), "ffmpeg could not build a fixture")
    }

    private func out(_ name: String) -> URL { Fixtures.dir.appendingPathComponent(name) }

    /// A transport stream with two programs, "Channel One" (picture + 440 Hz) and "Channel Two" (bars + 880 Hz); `base` numbers the programs.
    func twoProgramTS(_ name: String = "two-programs.ts", base: Int = 1, seconds: Int = 4, names: (String, String) = ("Channel One", "Channel Two")) throws -> URL {
        let url = out(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                    "-f", "lavfi", "-i", "smptebars=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000",
                    "-map", "0:v", "-map", "1:a", "-map", "2:v", "-map", "3:a", "-c:v", "mpeg2video", "-c:a", "mp2",
                    "-program", "program_num=\(base):title=\(names.0):st=0:st=1", "-program", "program_num=\(base + 1):title=\(names.1):st=2:st=3",
                    "-t", "\(seconds)", "-f", "mpegts", url.path])
        return url
    }

    private func open(_ url: URL, remembered: RememberedTracks? = nil) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = .extended
        if let remembered { prefs.updateRememberedTracks(for: url) { $0 = remembered } }
        return open(url, prefs: prefs)
    }

    private func open(_ url: URL, prefs: Preferences) -> PlayerModel {
        let model = PlayerModel(preferences: prefs)
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready && !model.audioTracks.isEmpty }
        spin(0.4)
        return model
    }

    // MARK: Probe

    func testTheProbeListsBothProgramsWithTheirNamesAndStreams() throws {
        let info = try MediaProbe.probe(try twoProgramTS())
        XCTAssertEqual(info.programs.map(\.number), [1, 2])
        XCTAssertEqual(info.programs.map(\.title), ["Channel One", "Channel Two"])
        XCTAssertEqual(info.programs.map(\.streamIndexes), [[0, 1], [2, 3]])
        XCTAssertEqual(info.startingProgram?.number, 1)
        let second = info.restricted(toProgram: 2)
        XCTAssertEqual(second.streams.map(\.index), [2, 3])
        XCTAssertEqual(second.primaryVideo?.index, 2)
        XCTAssertEqual(second.selectedProgram, 2)
        XCTAssertEqual(second.programs.count, 2, "the list stays whole")
        XCTAssertEqual(info.restricted(toProgram: 99), info, "an unknown number changes nothing")
    }

    func testAProgramWithoutAServiceNameIsCalledByItsNumber() throws {
        let url = out("unnamed-programs.ts")
        if !FileManager.default.fileExists(atPath: url.path) {
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-f", "lavfi", "-i", "smptebars=size=160x90:rate=25",
                        "-map", "0:v", "-map", "1:a", "-map", "2:v", "-c:v", "mpeg2video", "-c:a", "mp2", "-program", "program_num=7:st=0:st=1", "-program", "program_num=9:st=2",
                        "-t", "2", "-f", "mpegts", url.path])
        }
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.programs.map(\.number), [7, 9])
        XCTAssertTrue(info.programs.allSatisfy { $0.name == nil || $0.name == "Service01" || !($0.name ?? "").isEmpty })
        XCTAssertEqual(ProgramInfo(number: 9, name: nil, provider: nil, streamIndexes: [2]).title, "Program 9")
        XCTAssertEqual(ProgramInfo(number: 9, name: "", provider: nil, streamIndexes: [2]).title, "Program 9")
    }

    func testAFileWithOneProgramOrAnotherContainerShowsNoChoice() throws {
        let one = out("one-program.ts")
        if !FileManager.default.fileExists(atPath: one.path) {
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-c:v", "mpeg2video", "-c:a", "mp2", "-t", "2", "-f", "mpegts", one.path])
        }
        XCTAssertNil(try MediaProbe.probe(one).startingProgram)
        let mkv = try Fixtures.make("no-programs.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"])
        XCTAssertTrue(try MediaProbe.probe(mkv).programs.isEmpty)
    }

    // MARK: Engine and model

    func testTheWindowStartsInTheFirstProgramAndSwitchesToTheSecond() throws {
        let model = open(try twoProgramTS())
        XCTAssertEqual(model.programs.map(\.title), ["Channel One", "Channel Two"])
        XCTAssertEqual(model.selectedProgram, 1)
        XCTAssertEqual(model.audioTracks.map(\.id), ["s:1"], "only the first program's sound is listed")
        XCTAssertNil(model.programUnavailableReason)
        model.selectProgram(2)
        spin(3) { model.selectedAudioTrackID == "s:3" }
        XCTAssertEqual(model.selectedProgram, 2)
        XCTAssertEqual(model.audioTracks.map(\.id), ["s:3"])
        XCTAssertEqual(model.selectedAudioTrackID, "s:3")
        XCTAssertEqual(model.info?.primaryVideo?.index, 2)
        XCTAssertEqual(model.streamChoiceStatisticsRows.first?.label, "Program")
        XCTAssertEqual(model.streamChoiceStatisticsRows.first?.value, "Channel Two (2 of 2)")
        model.shutdown()
    }

    func testPlayingContinuesAfterTheSwitchAndFramesComeFromTheNewProgram() throws {
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.engineMode = .extended
        let model = open(try twoProgramTS("two-programs-long.ts", seconds: 8), prefs: prefs)
        model.togglePlayPause()
        spin(5) { model.currentTime > 0.5 }
        model.selectProgram(2)
        let before = model.currentTime
        spin(6) { model.currentTime > before + 1.0 }
        XCTAssertGreaterThan(model.currentTime, before + 1.0, "playback runs on after the switch")
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertEqual(engine.videoStreamIndex, 2)
        XCTAssertEqual(engine.audioStreamIndex, 3)
        if case .failed(let why) = model.status { XCTFail("failed: \(why)") }
        model.shutdown()
    }

    func testTheProgramIsRememberedForTheFile() throws {
        let url = try twoProgramTS()
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.engineMode = .extended
        let first = open(url, prefs: prefs)
        first.selectProgram(2)
        XCTAssertEqual(prefs.rememberedTracks(for: url)?.program, 2)
        first.shutdown()
        let again = open(url, prefs: prefs)
        XCTAssertEqual(again.selectedProgram, 2, "reopened in the remembered program")
        XCTAssertEqual(again.audioTracks.map(\.id), ["s:3"])
        again.shutdown()
        // A remembered number the file does not have is ignored.
        let stale = open(url, remembered: RememberedTracks(program: 42))
        XCTAssertEqual(stale.selectedProgram, 1)
        stale.shutdown()
    }

    func testTheNativeEngineSaysWhyItCannotSwitch() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(model.programUnavailableReason, MenuReasons.noVideo)
        XCTAssertEqual(model.videoTrackUnavailableReason, MenuReasons.noVideo)
    }

    func testMediaInfoShowsEveryProgramAndTheOneInUse() throws {
        let model = open(try twoProgramTS())
        model.selectProgram(2)
        spin(2)
        let info = try XCTUnwrap(model.info)
        XCTAssertEqual(info.programs.count, 2)
        XCTAssertEqual(info.selectedProgram, 2)
        model.shutdown()
    }

    // MARK: Video tracks

    /// Two pictures (different sizes), cover art, and a still-image track that must not be offered.
    func twoPictureMKV() throws -> URL {
        let url = out("two-pictures.mkv")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "smptebars=size=160x90:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                    "-map", "0:v", "-map", "1:v", "-map", "2:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac",
                    "-metadata:s:v:0", "title=Main", "-metadata:s:v:1", "title=Small", "-disposition:v:1", "0", "-t", "3", url.path])
        return url
    }

    func testTwoPicturesAreOfferedAndTheSecondOneCanBeChosenAndRemembered() throws {
        let url = try twoPictureMKV()
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.videoStreams.count, 2)
        XCTAssertEqual(EngineSelector.choose(for: info, mode: .automatic), .extended, "the automatic choice takes the engine that can switch")
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.engineMode = .extended
        let model = open(url, prefs: prefs)
        XCTAssertTrue(model.hasSeveralVideoTracks)
        XCTAssertEqual(model.videoTracks.count, 2)
        XCTAssertEqual(model.selectedVideoTrackID, "s:0")
        XCTAssertTrue(model.videoTracks[0].title.hasPrefix("Main"), model.videoTracks[0].title)
        model.selectVideoTrack("s:1")
        spin(2)
        XCTAssertEqual(model.selectedVideoTrackID, "s:1")
        XCTAssertEqual(model.info?.primaryVideo?.width, 160)
        XCTAssertEqual(model.streamChoiceStatisticsRows.first { $0.label == "Video track" }?.value.hasPrefix("Small"), true)
        XCTAssertEqual(prefs.rememberedTracks(for: url)?.videoTrack?.id, "s:1")
        model.shutdown()
        let again = open(url, prefs: prefs)
        XCTAssertEqual(again.selectedVideoTrackID, "s:1", "remembered for the file")
        again.shutdown()
    }

    func testCoverArtAndDependentStreamsAreNotVideoTracks() throws {
        let url = out("pictures-and-art.mp4")
        if !FileManager.default.fileExists(atPath: url.path) {
            let cover = out("cover.jpg")
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=1", "-frames:v", "1", cover.path])
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "smptebars=size=160x90:rate=25", "-i", cover.path,
                        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-map", "0:v", "-map", "1:v", "-map", "2:v", "-map", "3:a", "-c:v:0", "libx264", "-c:v:1", "libx264",
                        "-c:v:2", "copy", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-disposition:v:2", "attached_pic", "-t", "2", url.path])
        }
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.streams.filter { $0.kind == .video }.count, 3)
        XCTAssertEqual(info.videoStreams.count, 2, "cover art is not a picture to choose")
        XCTAssertFalse(info.videoStreams.contains { $0.isAttachedPicture })
        // The flags of an enhancement layer, a still image or a thumbnail track (no container here can be made to carry them): taken out as well.
        var layered = info
        layered.streams[1].isDependent = true
        XCTAssertEqual(layered.videoStreams.count, 1)
        XCTAssertEqual(layered.primaryVideo?.index, 0)
    }

    func testARememberedVideoTrackThatIsGoneIsIgnoredAndMatchingFollowsTheTitle() {
        let tracks = [TrackOption(id: "s:0", title: "Main · H.264 · 320×180 · 25 fps"), TrackOption(id: "s:2", title: "Small · H.264 · 160×90 · 25 fps")]
        XCTAssertEqual(RememberedVideoTrack.match(TrackChoice(kind: .track, id: "s:1", language: nil, title: "Small · H.264 · 160×90 · 25 fps"), in: tracks), "s:2", "re-muxed with another index")
        XCTAssertNil(RememberedVideoTrack.match(TrackChoice(kind: .track, id: "s:5", language: nil, title: "Gone"), in: tracks))
        XCTAssertNil(RememberedVideoTrack.match(TrackChoice(kind: .off), in: tracks))
    }
}
