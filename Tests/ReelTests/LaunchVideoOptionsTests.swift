import AVFoundation
import XCTest
@testable import Reel

/// Lane Y's five launch options (`--crop`, `--rotate`, `--deinterlace`, `--no-video`, `--no-audio`) on the project's Video menu state.
@MainActor
final class LaunchVideoOptionsTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func prefs() -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.rememberTracks = true; p.resumePlayback = false; p.autoLoadSubtitles = false; p.carrySeriesChoices = false
        return p
    }

    private func opened(_ name: String, _ p: Preferences) throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 3)
        let model = PlayerModel(preferences: p)
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        return (model, url)
    }

    func testCropShapesMapToTheMenuShapes() {
        XCTAssertEqual(PlayerModel.cropPreset(for: "off"), CropChoice.Preset.none)
        XCTAssertEqual(PlayerModel.cropPreset(for: "16:9"), .r16x9)
        XCTAssertEqual(PlayerModel.cropPreset(for: "4:3"), .r4x3)
        XCTAssertEqual(PlayerModel.cropPreset(for: "1.85:1"), .r185)
        XCTAssertEqual(PlayerModel.cropPreset(for: "239:100"), .r239)
        XCTAssertEqual(PlayerModel.cropPreset(for: "1:1"), .square)
        XCTAssertEqual(PlayerModel.cropPreset(for: "1920:1080"), .r16x9, "the same shape in other numbers")
        XCTAssertNil(PlayerModel.cropPreset(for: "5:2"), "a shape the menu does not have is not guessed")
    }

    func testCropRotateAndDeinterlaceReachTheVideoMenuStateWithoutBeingRemembered() throws {
        let p = prefs()
        let (model, _) = try opened("launch-look.mkv", p)
        var options = LaunchOptions()
        options.crop = "16:9"; options.rotate = 90; options.deinterlace = "off"
        let session = LaunchSession(options)
        session.mediaReady(model)
        XCTAssertEqual(model.look.geometry.crop.preset, .r16x9)
        XCTAssertEqual(model.look.geometry.turns, 1)
        XCTAssertEqual(model.look.deinterlace.mode, .off)
        XCTAssertTrue(session.notes.contains("crop 16:9") && session.notes.contains("rotate 90") && session.notes.contains("deinterlace off"), "\(session.notes)")
        XCTAssertFalse(session.notes.contains { $0.contains("not applied") }, "\(session.notes)")
        model.shutdown()
    }

    func testLaunchChoicesAreNotStoredForTheFile() throws {
        let p = prefs()
        let (model, url) = try opened("launch-look-mem.mkv", p)
        var options = LaunchOptions()
        options.rotate = 180; options.crop = "4:3"
        LaunchSession(options).mediaReady(model)
        spin(0.8)   // longer than the 350 ms debounce of the menu's own memory
        XCTAssertNil(p.rememberedTracks(for: url)?.video, "a launch option must not become the file's remembered look")
        model.rotate(right: true)   // an owner's own change afterward is remembered as usual
        model.rememberVideo()
        XCTAssertNotNil(p.rememberedTracks(for: url)?.video)
        model.shutdown()
    }

    func testAShapeTheMenuLacksIsSaidNotGuessed() throws {
        let (model, _) = try opened("launch-look-shape.mkv", prefs())
        var options = LaunchOptions()
        options.crop = "5:2"
        let session = LaunchSession(options)
        session.mediaReady(model)
        XCTAssertTrue(model.look.geometry.crop.isNone)
        XCTAssertTrue(session.notes.contains { $0.hasPrefix("crop not applied: 5:2 is not one of the shapes") }, "\(session.notes)")
        model.shutdown()
    }

    func testNoAudioSelectsNoSoundTrackAndNoVideoSwitchesThePictureOff() throws {
        let (model, _) = try opened("launch-tracks.mkv", prefs())
        XCTAssertNotNil(model.engine?.selectedAudioTrackID)
        var options = LaunchOptions()
        options.noAudio = true; options.noVideo = true
        let session = LaunchSession(options)
        session.mediaReady(model)
        spin(3) { model.engine?.selectedAudioTrackID == nil }
        XCTAssertNil(model.engine?.selectedAudioTrackID, "no sound track is selected")
        XCTAssertTrue(session.notes.contains("no audio") && session.notes.contains("no video"), "\(session.notes)")
        model.engine?.setVideoOff(false)   // and the picture can come back
        model.shutdown()
    }
}
