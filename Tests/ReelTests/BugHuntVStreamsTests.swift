import XCTest
@testable import Reel

/// Lane V bug hunt over programs, video tracks and effects in the real engines: switches during the open, a program table that changes halfway,
/// effects flipped during a seek storm and an output-device change.
@MainActor
final class BugHuntVStreamsTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func ffmpeg(_ args: [String]) throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try reelSkipUnless(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y"] + args), "ffmpeg could not build a fixture")
    }

    private func program(_ name: String, base: Int, seconds: Int, pidBase: Int = 256) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                    "-f", "lavfi", "-i", "smptebars=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000",
                    "-map", "0:v", "-map", "1:a", "-map", "2:v", "-map", "3:a", "-c:v", "mpeg2video", "-c:a", "mp2",
                    "-program", "program_num=\(base):title=Show \(base):st=0:st=1", "-program", "program_num=\(base + 1):title=Show \(base + 1):st=2:st=3",
                    "-mpegts_start_pid", "\(pidBase)", "-mpegts_service_id", "\(base)", "-t", "\(seconds)", "-f", "mpegts", url.path])
        return url
    }

    private func makePrefs() -> Preferences { let p = Preferences(defaults: MemoryDefaults()); p.engineMode = .extended; return p }

    /// A switch asked for while the file is still opening (before the engine is ready, and again right after it exists) ends in a working program.
    func testASwitchDuringTheOpenEndsInThatProgram() throws {
        let url = try program("hunt-open.ts", base: 1, seconds: 6)
        for round in 0..<3 {
            let model = PlayerModel(preferences: makePrefs())
            model.open(url, autoplay: false)
            // Ask at every stage of the open: nothing yet, an engine that is loading, a ready one.
            model.selectProgram(2)
            spin(10) { model.engine != nil }
            model.selectProgram(2)
            model.selectProgram(1)
            model.selectProgram(2)
            spin(15) { model.status == .ready }
            spin(0.5)
            XCTAssertEqual(model.status, .ready, "round \(round)")
            XCTAssertEqual(model.selectedProgram, 2, "round \(round)")
            XCTAssertEqual(model.audioTracks.map(\.id), ["s:3"], "round \(round): \(model.audioTracks.map(\.id))")
            XCTAssertEqual(model.selectedAudioTrackID, "s:3", "round \(round)")
            model.shutdown()
        }
    }

    /// The program table changes after the first part (other program numbers on other PIDs): the file still opens, plays to its end and a
    /// switch to a program that is gone is refused, not crashed on.
    func testAProgramTableThatChangesHalfwayStillPlaysAndAGoneProgramIsRefused() throws {
        let first = try program("hunt-table-a.ts", base: 1, seconds: 3)
        let second = try program("hunt-table-b.ts", base: 5, seconds: 3, pidBase: 512)
        let joined = Fixtures.dir.appendingPathComponent("hunt-table-ab.ts")
        if !FileManager.default.fileExists(atPath: joined.path) {
            try (Data(contentsOf: first) + Data(contentsOf: second)).write(to: joined)
        }
        let model = PlayerModel(preferences: makePrefs())
        model.open(joined, autoplay: true)
        spin(15) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        let numbers = model.programs.map(\.number)
        XCTAssertTrue(numbers.contains(1), "\(numbers)")
        // Play through the change.
        spin(15) { model.currentTime > 4 || !model.isPlaying }
        if case .failed(let why) = model.status { XCTFail("failed: \(why)") }
        model.selectProgram(99)
        XCTAssertNotEqual(model.selectedProgram, 99)
        model.selectProgram(2)
        spin(3)
        if case .failed(let why) = model.status { XCTFail("failed after the switch: \(why)") }
        model.shutdown()
    }

    /// Effects flipped, seeks fired and the output device changed all at once on a real extended-engine playback.
    func testEffectsFlippedDuringASeekStormAndADeviceChangeKeepPlaying() throws {
        let url = try Fixtures.make("hunt-effects.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-g", "10"], seconds: 12)
        let prefs = makePrefs()
        let model = PlayerModel(preferences: prefs)
        model.open(url, autoplay: true)
        spin(15) { model.status == .ready && model.currentTime > 0.3 }
        let all = AudioEffectsSettings(compressor: CompressorPreset.tight.settings, widener: .extraWide, crossfeed: .strong, karaoke: .full)
        for i in 0..<40 {
            prefs.audio.effects = i % 2 == 0 ? all : AudioEffectsSettings()
            if i % 5 == 0 { prefs.audio.outputDeviceUID = i % 10 == 0 ? nil : "no-such-device-\(i)" }
            model.seek(to: Double((i * 7) % 11))
            spin(0.03)
        }
        prefs.audio.effects = all
        prefs.audio.outputDeviceUID = nil
        spin(1.5)
        let before = model.currentTime
        spin(4) { model.currentTime > before + 1 }
        XCTAssertGreaterThan(model.currentTime, before + 1, "still playing after the storm")
        if case .failed(let why) = model.status { XCTFail("failed: \(why)") }
        let rows = model.audioStage.statisticsRows().map(\.label)
        XCTAssertTrue(rows.contains("Karaoke"), "\(rows)")
        model.shutdown()
    }

    /// A broadcast with a radio service: switching to the audio-only program and back keeps playing and leaves the right streams selected.
    func testSwitchingToAnAudioOnlyProgramAndBack() throws {
        let url = Fixtures.dir.appendingPathComponent("hunt-radio.ts")
        if !FileManager.default.fileExists(atPath: url.path) {
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000",
                        "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "mpeg2video", "-c:a", "mp2", "-program", "program_num=1:title=TV:st=0:st=1", "-program", "program_num=2:title=Radio:st=2",
                        "-t", "6", "-f", "mpegts", url.path])
        }
        let model = PlayerModel(preferences: makePrefs())
        model.open(url, autoplay: true)
        spin(15) { model.status == .ready && model.currentTime > 0.3 }
        model.selectProgram(2)
        spin(4)
        XCTAssertEqual(model.selectedProgram, 2)
        XCTAssertTrue(model.isAudioOnly, "the radio program has no picture")
        XCTAssertEqual(model.selectedAudioTrackID, "s:2")
        let t = model.currentTime
        spin(4) { model.currentTime > t + 0.8 }
        XCTAssertGreaterThan(model.currentTime, t + 0.8, "the radio program plays")
        model.selectProgram(1)
        spin(4)
        XCTAssertFalse(model.isAudioOnly)
        XCTAssertEqual(model.info?.primaryVideo?.index, 0)
        if case .failed(let why) = model.status { XCTFail("failed: \(why)") }
        model.shutdown()
    }
}
