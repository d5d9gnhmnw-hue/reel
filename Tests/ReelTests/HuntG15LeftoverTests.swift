import AVFoundation
import XCTest
@testable import Reel

/// What the check of 1.0.14 found.
@MainActor
final class HuntG15SubtitleTests: HuntO6Case {
    private func film(_ name: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = drive.folder.deletingLastPathComponent().appendingPathComponent("g15-\(UUID().uuidString.prefix(6))/film.mp4")
        try FileManager.default.createDirectory(at: film.deletingLastPathComponent(), withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(film.deletingLastPathComponent())
        let clip = try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        try FileManager.default.copyItem(at: clip, to: film)
        return film
    }

    private func srt(_ text: String, at url: URL) throws { try "1\n00:00:00,000 --> 00:00:15,000\n\(text)\n".write(to: url, atomically: true, encoding: .utf8) }

    private func open(_ film: URL, unreadableFirst: Bool) async throws -> (PlayerModel, String) {
        let stem = film.deletingPathExtension()
        let german = stem.appendingPathExtension("de.srt"), english = stem.appendingPathExtension("en.srt")
        try srt("deutsch", at: german)
        try srt("english", at: english)
        // An empty file cannot be read as subtitles: the next one beside the film takes its place.
        if unreadableFirst { try Data().write(to: german) }
        let model = model { $0.rememberTracks = true; $0.resumePlayback = false; $0.autoLoadSubtitles = true; $0.preferredSubtitleLanguage = unreadableFirst ? "de" : "en" }
        let gone = drive.folder.appendingPathComponent("gone.srt")
        model.preferences.updateRememberedTracks(for: film) { $0.subtitle = TrackChoice(kind: .external, id: gone.absoluteString, language: nil, title: nil) }
        model.open(film, autoplay: false)
        await wait(4) { model.status == .ready && !model.externalSubtitles.isEmpty }
        await wait(1)
        drive.wake()
        await wait(3) { model.activeExternalSubtitleID != nil }
        return (model, "en.srt")
    }

    func testTheSubtitleBesideTheFilmIsThePreferredLanguage() async throws {
        let (model, wanted) = try await open(try film("g15-lang.mp4"), unreadableFirst: false)
        defer { model.shutdown() }
        XCTAssertTrue(model.activeExternalSubtitleID?.hasSuffix(wanted) == true, model.activeExternalSubtitleID ?? "none")
    }

    func testAnUnreadableSubtitleBesideTheFilmGivesWayToTheNext() async throws {
        let (model, wanted) = try await open(try film("g15-next.mp4"), unreadableFirst: true)
        defer { model.shutdown() }
        XCTAssertTrue(model.activeExternalSubtitleID?.hasSuffix(wanted) == true, model.activeExternalSubtitleID ?? "none")
    }
}

/// The system player may have come by the carried track on its own while a subtitle file shows.
@MainActor
final class HuntG15TwoSubtitlesTests: HuntO6Case {
    private func prepared() async throws -> (PlayerModel, TrackOption) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let srt = drive.folder.appendingPathComponent("inside.srt")
        try "1\n00:00:00,000 --> 00:00:15,000\ninside\n".write(to: srt, atomically: true, encoding: .utf8)
        drive.wake()
        let film = try Fixtures.make("g15-two.mp4", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "mov_text", "-metadata:s:s:0", "language=eng"], seconds: 20)
        let file = drive.folder.appendingPathComponent("beside.srt")
        try "1\n00:00:00,000 --> 00:00:15,000\nbeside\n".write(to: file, atomically: true, encoding: .utf8)
        let model = model { $0.rememberTracks = false; $0.resumePlayback = false; $0.autoLoadSubtitles = false; $0.engineMode = .native }
        model.open(film, autoplay: false)
        await wait(10) { model.status == .ready && !model.embeddedSubtitleTracks.isEmpty }
        await wait(0.8)
        let track = try XCTUnwrap(model.embeddedSubtitleTracks.first)
        model.selectSubtitleTrack(track.id)
        model.loadSubtitleFile(file, source: .user)
        await wait(5) { model.activeExternalSubtitleID != nil }
        await wait(0.5)
        // The system chooses the track by itself.
        model.engine?.selectSubtitleTrack(track.id)
        await wait(0.3)
        return (model, track)
    }

    func testTheCarriedTrackReplacesTheFile() async throws {
        let (model, track) = try await prepared()
        defer { model.shutdown() }
        XCTAssertEqual(model.selectedEmbeddedSubtitleID, track.id, "the state the check describes")
        XCTAssertNotNil(model.activeExternalSubtitleID)
        XCTAssertTrue(model.applySeriesSubtitleChoice(SeriesSubtitleChoice(kind: .track, language: "en", isForced: false, isHearingImpaired: false)))
        XCTAssertNil(model.activeExternalSubtitleID, "two subtitles at once")
        await wait(0.3)
        XCTAssertEqual(model.engine?.selectedSubtitleTrackID, track.id)
    }
}

/// Which failures of a live source end its stream, and Start on a window that has failed.
@MainActor
final class HuntG15LiveStreamTests: XCTestCase {
    private func wait(_ seconds: Double, until: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func streaming(_ kind: LiveSourceKind) async -> (PlayerModel, StreamWindowState) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: false, title: "Test", kind: kind), request: LiveRequest(kind: kind, title: "Test"))
        await wait(5) { model.status == .ready && model.isPlaying }
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        return (model, state)
    }

    func testAStreamGoesOnWhenOnlyThisWindowsPictureFails() async throws {
        let (model, state) = await streaming(.camera)
        defer { state.stopSession(); model.close() }
        await state.start(model: model)
        XCTAssertEqual(state.phase, .active)
        try XCTUnwrap(model.engine as? LiveEngine).backend(didFail: LiveError.partLost("The picture cannot be shown."))
        await wait(3) { if case .failed = model.status { true } else { false } }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(state.phase, .active)
    }

    /// The stream has announced sound: a player stands still where the sound ended, so going on without it helps nobody.
    func testACameraStreamEndsWithTheReasonWhenItsMicrophoneGoes() async throws {
        let (model, state) = await streaming(.camera)
        defer { state.stopSession(); model.close() }
        await state.start(model: model)
        XCTAssertEqual(state.phase, .active)
        try XCTUnwrap(model.engine as? LiveEngine).backend(didFail: LiveError.disconnected(soundOnly: true))
        await wait(3) { state.phase == .off }
        XCTAssertEqual(state.phase, .off)
        XCTAssertEqual(state.failure, "The microphone is not connected any more.")
    }

    func testAnUnpluggedCameraEndsItsStream() async throws {
        let (model, state) = await streaming(.camera)
        defer { state.stopSession(); model.close() }
        await state.start(model: model)
        XCTAssertEqual(state.phase, .active)
        try XCTUnwrap(model.engine as? LiveEngine).backend(didFail: LiveError.disconnected(soundOnly: false))
        await wait(3) { state.phase == .off }
        XCTAssertEqual(state.phase, .off)
        XCTAssertEqual(state.failure, LiveError.noDevice.errorDescription)
    }

    func testAnOpenCanceledWhileAccessIsAskedOpensNothing() async {
        let sheet = CaptureSheetState(catalog: FakeDeviceCatalog.sample)
        sheet.refresh()
        XCTAssertTrue(sheet.canOpen)
        sheet.cancel()
        var windows = 0
        let opened = await sheet.open(in: { windows += 1; return PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }())
        XCTAssertFalse(opened)
        XCTAssertEqual(windows, 0)
    }

    func testStartAfterSharingHasEndedIsRefused() async throws {
        let (model, state) = await streaming(.screen)
        defer { state.stopSession(); model.close() }
        try XCTUnwrap(model.engine as? LiveEngine).backend(didFail: LiveError.failed("The sharing was stopped."))
        await wait(3) { if case .failed = model.status { true } else { false } }
        await state.start(model: model)
        XCTAssertEqual(state.phase, .off)
        XCTAssertEqual(state.failure, "The sharing was stopped.")
        XCTAssertNil(state.session)
    }
}
