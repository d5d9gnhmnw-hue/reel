import AppKit
import XCTest
@testable import Reel

/// The options of a command line stay with the film they were given for.
@MainActor
final class HuntW14LaunchTests: HuntO6Case {
    private func clip(_ name: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
    }

    private func launch(_ urls: [URL], _ change: (inout LaunchOptions) -> Void) async -> (WindowManager, PlayerModel) {
        var options = LaunchOptions()
        change(&options)
        let manager = WindowManager(), model = model()
        manager.performLaunch(LaunchPlan(options: options, expanded: urls), into: model)
        await wait(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        return (manager, model)
    }

    /// The first touch of a picture slider hands the film to the other engine.
    private func changeEngine(_ model: PlayerModel) async {
        var picture = PictureAdjustments()
        picture.contrast = 1.25
        model.setPicture(picture)
        await wait(20) { model.engineKind == .extended && model.status == .ready }
        XCTAssertEqual(model.engineKind, .extended)
        await wait(0.5)
    }

    func testAnEngineChangeDoesNotJumpBackToTheStartTime() async throws {
        let (_, model) = await launch([try clip("w14-start.mp4")]) { $0.startTime = 2; $0.paused = true }
        defer { model.shutdown() }
        XCTAssertEqual(model.engineKind, .native)
        model.seek(to: 12)
        await wait(1)
        await changeEngine(model)
        XCTAssertEqual(model.currentTime, 12, accuracy: 1)
    }

    func testAnEngineChangeDoesNotMuteAgain() async throws {
        let (_, model) = await launch([try clip("w14-mute.mp4")]) { $0.muted = true; $0.paused = true }
        defer { model.shutdown() }
        model.isMuted = false
        await changeEngine(model)
        XCTAssertFalse(model.isMuted)
        model.isMuted = true
    }

    func testNoAudioAndNoVideoHoldForTheNewEngine() async throws {
        let (_, model) = await launch([try clip("w14-off.mp4")]) { $0.noAudio = true; $0.noVideo = true; $0.paused = true }
        defer { model.shutdown() }
        await changeEngine(model)
        XCTAssertNil(model.selectedAudioTrackID)
        XCTAssertEqual((model.engine as? HybridEngine)?.videoOff, true)
    }

    /// The system player chooses its sound late on a busy Mac: after Reel was told to leave it off. It stays off, and the next engine hears of it too.
    func testNoAudioHoldsWhenTheSystemPlayerChoosesItsSoundLate() async throws {
        let (_, model) = await launch([try clip("w14-off.mp4")]) { $0.noAudio = true; $0.paused = true }
        defer { model.shutdown() }
        let engine = try XCTUnwrap(model.engine as? NativeEngine), item = try XCTUnwrap(engine.item)
        let loaded = try await item.asset.loadMediaSelectionGroup(for: .audible), group = try XCTUnwrap(loaded)
        item.selectMediaOptionAutomatically(in: group)
        await wait(1)
        XCTAssertNil(engine.selectedAudioTrackID, "the sound is on")
        XCTAssertNil(model.selectedAudioTrackID)
        await changeEngine(model)
        XCTAssertNil(model.selectedAudioTrackID)
    }

    /// The film is ready before its list of sound tracks is there: what was switched off by then is off when the list comes.
    func testSoundSwitchedOffBeforeTheTracksAreKnown() async throws {
        let engine = NativeEngine(url: try clip("w14-off.mp4"), info: nil)
        defer { engine.shutdown() }
        engine.load()
        engine.selectAudioTrack(nil)
        await wait(10) { !engine.audioTracks.isEmpty }
        XCTAssertFalse(engine.audioTracks.isEmpty)
        await wait(1)
        XCTAssertNil(engine.selectedAudioTrackID, "the sound is on")
        engine.selectAudioTrack(engine.audioTracks.first?.id)
        await wait(0.5)
        XCTAssertNotNil(engine.selectedAudioTrackID)
    }

    func testTheStartTimeHoldsForTheNextFileOfTheLaunch() async throws {
        let first = try clip("w14-list-a.mp4"), second = try clip("w14-list-b.mp4")
        let (_, model) = await launch([first, second]) { $0.startTime = 2; $0.paused = true }
        defer { model.shutdown() }
        model.openNext(autoplay: false)
        await wait(20) { model.url == second && model.status == .ready }
        await wait(0.5)
        XCTAssertEqual(model.currentTime, 2, accuracy: 1)
    }

    func testADroppedFilmResumesAndDoesNotTakeTheOptions() async throws {
        let first = try clip("w14-drop-a.mp4"), other = try clip("w14-drop-b.mp4")
        let (manager, model) = await launch([first]) { $0.startTime = 2; $0.playAndExit = true; $0.paused = true }
        defer { model.shutdown() }
        model.preferences.savePosition(8, for: other, duration: 20)
        XCTAssertTrue(manager.drop([other], on: model))
        await wait(20) { model.url == other && model.status == .ready }
        await wait(0.5)
        XCTAssertNil(model.launchSession)
        XCTAssertEqual(model.currentTime, 8, accuracy: 1)
    }

    func testADroppedSubtitleFileKeepsTheOptions() async throws {
        let (manager, model) = await launch([try clip("w14-subs.mp4")]) { $0.startTime = 2; $0.paused = true }
        defer { model.shutdown() }
        let words = drive.folder.appendingPathComponent("w14.srt")
        try "1\n00:00:00,000 --> 00:00:05,000\nwords\n".write(to: words, atomically: true, encoding: .utf8)
        XCTAssertTrue(manager.drop([words], on: model))
        XCTAssertNotNil(model.launchSession)
    }

    func testAClosedWindowForgetsTheOptions() async throws {
        let (_, model) = await launch([try clip("w14-close.mp4")]) { $0.startTime = 2; $0.paused = true }
        defer { model.shutdown() }
        model.close()
        XCTAssertNil(model.launchSession)
    }

    func testAReusedWindowForgetsTheOptions() async {
        let manager = WindowManager(), model = model()
        model.launchSession = LaunchSession(LaunchOptions())
        model.open(URL(fileURLWithPath: "/nonexistent-w14.mkv"))
        await wait(10) { if case .failed = model.status { return true }; return false }
        defer { model.shutdown() }
        manager.current = model
        XCTAssertTrue(manager.windowForOpening() === model)
        XCTAssertNil(model.launchSession)
    }

    private func twoTracks(_ name: String, tagged: Bool) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg")
        let words = Fixtures.dir.appendingPathComponent("w14-two.srt")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try "1\n00:00:00,000 --> 00:00:19,000\nwords\n".write(to: words, atomically: true, encoding: .utf8)
        var args = ["-i", words.path, "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:s", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "mov_text"]
        if tagged { args += ["-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=eng", "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=eng"] }
        return try Fixtures.make(name, args, seconds: 20)
    }

    private func tracks(tagged: Bool, _ name: String) async throws {
        let (_, model) = await launch([try twoTracks(name, tagged: tagged)]) { $0.audioTrack = .number(2); $0.subtitleTrack = .number(2); $0.paused = true }
        defer { model.shutdown() }
        XCTAssertEqual(model.engineKind, .native)
        await wait(0.5)
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.last?.id, "native audio")
        await changeEngine(model)
        XCTAssertEqual(model.audioTracks.count, 2)
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.last?.id, "extended audio")
        XCTAssertEqual(model.selectedSubtitleTrackID, model.subtitleTracks.last?.id, "extended subtitle")
    }

    func testLaunchTracksOfTheSameLanguageSurviveTheEngineChange() async throws { try await tracks(tagged: true, "w14c-eng.mp4") }

    func testLaunchTracksWithoutLanguageSurviveTheEngineChange() async throws { try await tracks(tagged: false, "w14c-und.mp4") }

    func testPlayedOnPastTheStopTime() async throws {
        let (_, model) = await launch([try clip("w14c-stop.mp4")]) { $0.stopTime = 2 }
        defer { model.shutdown() }
        await wait(8) { !model.isPlaying && model.currentTime > 1.5 }
        XCTAssertFalse(model.isPlaying)
        model.seek(to: 6)
        model.play()
        await wait(3) { model.currentTime > 7 }
        XCTAssertGreaterThan(model.currentTime, 6.5)
        XCTAssertTrue(model.isPlaying, "stopped before the change")
        await changeEngine(model)
        await wait(1)
        XCTAssertTrue(model.isPlaying, "stopped again at \(model.currentTime)")
        XCTAssertGreaterThan(model.currentTime, 7)
    }

    func testAMissingSubtitleFileOnASlowDriveLeavesTheOneBesideTheFilm() async throws {
        let film = drive.folder.deletingLastPathComponent().appendingPathComponent("w14c-side-\(UUID().uuidString.prefix(6))/film.mp4")
        try FileManager.default.createDirectory(at: film.deletingLastPathComponent(), withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(film.deletingLastPathComponent())
        try FileManager.default.copyItem(at: try clip("w14c-side.mp4"), to: film)
        try "1\n00:00:00,000 --> 00:00:05,000\nside\n".write(to: film.deletingPathExtension().appendingPathExtension("srt"), atomically: true, encoding: .utf8)
        let model = model { $0.rememberTracks = true; $0.resumePlayback = false; $0.autoLoadSubtitles = true }
        defer { model.shutdown() }
        let gone = drive.folder.appendingPathComponent("gone.srt")
        model.preferences.updateRememberedTracks(for: film) { $0.subtitle = TrackChoice(kind: .external, id: gone.absoluteString, language: nil, title: nil) }
        model.open(film, autoplay: false)
        await wait(4) { model.status == .ready && !model.externalSubtitles.isEmpty }
        await wait(1)
        drive.wake()
        await wait(2)
        XCTAssertNotNil(model.activeExternalSubtitleID, "the subtitle file beside the film is not shown")
    }

    func testSoundTurnedOnAgainAfterNoAudioStaysOn() async throws {
        let (_, model) = await launch([try clip("w14c-noaudio.mp4")]) { $0.noAudio = true; $0.paused = true }
        defer { model.shutdown() }
        XCTAssertNil(model.selectedAudioTrackID)
        model.selectAudioTrack(model.audioTracks.first?.id)
        await wait(0.5)
        XCTAssertNotNil(model.selectedAudioTrackID)
        await changeEngine(model)
        XCTAssertNotNil(model.selectedAudioTrackID, "the sound the viewer turned on is off again")
    }

    func testTheSecondSubtitleOnASleepingDrive() async throws {
        let film = try clip("w14c-second.mp4"), words = drive.folder.appendingPathComponent("second.srt")
        try "1\n00:00:00,000 --> 00:00:15,000\nwords\n".write(to: words, atomically: true, encoding: .utf8)
        let model = model { $0.rememberTracks = true; $0.resumePlayback = false }
        defer { model.shutdown() }
        model.preferences.updateRememberedTracks(for: film) { $0.secondSubtitle = TrackChoice(kind: .external, id: words.absoluteString, language: nil, title: nil) }
        model.open(film, autoplay: false)
        let longest = await longestStop(for: 2)
        XCTAssertLessThan(longest, quick)
        XCTAssertEqual(model.status, .ready)
        XCTAssertNil(model.second.menuID)
        drive.wake()
        await wait(5) { model.second.menuID != nil }
        XCTAssertEqual(model.second.menuID, "ext:" + words.absoluteString)
        XCTAssertNil(model.activeExternalSubtitleID)
    }

    func testPicksSinceTheLaunchStay() async throws {
        let film = try Fixtures.make("w14c-lang.mp4", ["-map", "0:v", "-map", "1:a", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger"], seconds: 20)
        let (_, model) = await launch([film]) { $0.audioTrack = .number(2); $0.paused = true }
        defer { model.shutdown() }
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.last?.id)
        model.selectAudioTrack(model.audioTracks.first?.id)
        await wait(0.5)
        await changeEngine(model)
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.first?.id)
    }

    func testSubtitlesTurnedOffSinceTheLaunchStayOff() async throws {
        let (_, model) = await launch([try twoTracks("w14c-off.mp4", tagged: true)]) { $0.subtitleTrack = .number(2); $0.paused = true }
        defer { model.shutdown() }
        model.selectSubtitleTrack(nil)
        await wait(0.5)
        await changeEngine(model)
        XCTAssertNil(model.selectedSubtitleTrackID)
    }

    func testARecentFilmBehindTheCardOfAFailedAddressDoesNotTakeTheOptions() async throws {
        let film = try clip("w14c-recent.mp4")
        var options = LaunchOptions()
        options.startTime = 9
        options.paused = true
        let manager = WindowManager(), model = model()
        defer { model.shutdown() }
        manager.performLaunch(LaunchPlan(options: options, expanded: [URL(fileURLWithPath: "/nonexistent-w14c.mkv")]), into: model)
        await wait(10) { if case .failed = model.status { return true }; return false }
        model.openFromStartScreen(film)
        await wait(20) { model.url == film && model.status == .ready }
        await wait(0.5)
        XCTAssertLessThan(model.currentTime, 1)
    }
}
