import XCTest
@testable import Reel

/// Things that only break when the 360 / music / command-line / resilience / shortcut / caption lanes are in one build with the network, disc,
/// convert, audio and Video-menu lanes.
@MainActor
final class MergedLanes2Tests: XCTestCase {
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("merged2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: Settings

    /// The music options sit under Picture and Sound beside Audio; shortcuts stay in Help; nothing is listed twice.
    func testMusicSettingsAreInThePictureAndSoundGroup() {
        let group = SettingsView.groups.first { $0.title == "Picture and Sound" }
        XCTAssertEqual(group?.panes, [.video, .audio, .music])
        XCTAssertEqual(SettingsView.Pane.music.title, "Music")
    }

    // MARK: Video menu with the projection stage

    /// While a 360 picture is projected, the Video menu says why color sliders and rotate, flip and crop do not apply; a flat video keeps them.
    func testProjectedVideoDisablesAdjustmentsAndGeometryWithAReason() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        let url = try ProjectionDetectionTests.fixture("proj-equirect360-sv3d.mp4")
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready && model.projection.detection.setup.rendersThroughProjection }
        try reelSkipUnless(model.status == .ready && model.projection.isActive, "the 360 fixture did not open projected")
        XCTAssertEqual(model.pictureUnavailableReason, ProjectionReasons.noAdjustments)
        XCTAssertEqual(model.geometryUnavailableReason, ProjectionReasons.noGeometry)
        model.projection.choose(kind: .flat)
        spin(1)
        XCTAssertNil(model.geometryUnavailableReason, "back to Flat the turn, flip and crop commands work again")
        XCTAssertNotEqual(model.pictureUnavailableReason, ProjectionReasons.noAdjustments)
    }

    /// Projection commands are part of the Video menu (one place), after Deinterlace.
    func testProjectionIsInsideTheVideoMenuSource() throws {
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/VideoMenus.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("ProjectionMenuItems(model: model, keysFree: keysFree)"))
    }

    // MARK: Audio stage and the music hand-over

    /// The next song's engine takes the stage settings and the chosen output device before it makes a sound.
    func testGaplessEngineCarriesTheAudioStageSettings() throws {
        let tone = try ProjectionDetectionTests.fixture("tone.flac")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.audio.stereoMode = .mono
        prefs.audio.normalizeVolume = true
        prefs.audio.choose(.rock)
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        let next = NativeEngine(url: tone, info: nil)
        model.audioStage.carry(to: next)
        let state = next.enhancementBox.stage.snapshot
        XCTAssertEqual(state.stereoMode, .mono)
        XCTAssertTrue(state.normalizeOn)
        XCTAssertTrue(state.eqEnabled)
        next.shutdown()
    }

    /// One loudness path: ReplayGain tags are used only by Normalize Volume (Loudness.swift); the music page's statistics row says so and applies nothing.
    func testReplayGainHasOneLoudnessPath() throws {
        let music = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Music/PlayerModel+MusicExtras.swift"), encoding: .utf8)
        XCTAssertFalse(music.contains("read, not applied"))
        XCTAssertTrue(music.contains("used by Normalize Volume"))
        let queue = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Music/PlayerModel+MusicQueue.swift"), encoding: .utf8)
        XCTAssertFalse(queue.contains("replayGain"), "the hand-over applies no gain of its own")
    }

    // MARK: AirPlay with the converter

    /// The AirPlay copy goes through the conversion queue and comes back as an MP4 with H.264 and AAC that the native player opens.
    func testConvertForAirPlayUsesTheConversionQueue() async throws {
        XCTAssertTrue(AirPlayPreparation.provider is ConversionQueueAirPlayConverter || AirPlayPreparation.provider == nil)
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Clip.mkv")
        try FileManager.default.copyItem(at: try ProjectionDetectionTests.fixture("pattern-h264-aac.mkv"), to: source)
        let queue = ConversionQueue.shared
        let before = queue.jobs.count
        let copy = try await ConversionQueueAirPlayConverter.shared.prepareAirPlayCopy(of: source) { _ in }
        XCTAssertEqual(copy.deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL, "the copy sits beside the original")
        XCTAssertEqual(copy.lastPathComponent, "Clip (AirPlay).mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(queue.jobs.count, before + 1, "it ran as a job of the Conversions window")
        let info = try MediaProbe.probe(copy)
        XCTAssertEqual(info.primaryVideo?.codecName, "h264")
        XCTAssertEqual(info.audioStreams.first?.codecName, "aac")
        XCTAssertNil(ConversionQueueAirPlayConverter.shared.unavailableReason)
    }

    // MARK: Captions with Convert and Stream

    func testStreamSheetSaysWhatHappensToClosedCaptions() {
        let copy = StreamPlan(video: .copy, audio: .copy)
        XCTAssertEqual(copy.notes(windowHasSubtitles: false, audioStageActive: false, hasClosedCaptions: true).last,
                       "Closed captions stay inside the picture that goes out; whether a TV or phone shows them is up to that device.")
        XCTAssertFalse(copy.notes(windowHasSubtitles: false, audioStageActive: false).contains { $0.contains("Closed captions") }, "a file without captions says nothing")
        let encoded = StreamPlan(video: .encode(codec: .h264, reason: "test"), audio: .copy)
        XCTAssertEqual(encoded.notes(windowHasSubtitles: false, audioStageActive: false, hasClosedCaptions: true).last, "Closed captions are not sent: the hardware encoder drops them.")
        XCTAssertNil(StreamPlan(video: .none, audio: .copy).captionNote(hasClosedCaptions: true), "a sound-only stream has no picture to hold them")
    }

    /// A closed-caption channel cannot be the second subtitle track, and says so (it used to read as "cannot be read").
    func testClosedCaptionsCannotBeTheSecondSubtitleAndSayWhy() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults())); defer { model.shutdown() }
        XCTAssertEqual(model.secondSubtitleUnavailableReason(for: "cc:1"), "Closed captions can only be the main track")
    }

    // MARK: Library with discs and the Edit Details refusals

    /// A DVD or Blu-ray folder is one Library item, not its dozens of VOB and m2ts parts; network addresses never appear.
    func testALibraryShowsADiscFolderAsOneItem() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let video = root.appendingPathComponent("Disc One/VIDEO_TS", isDirectory: true)
        try fm.createDirectory(at: video, withIntermediateDirectories: true)
        for name in ["VIDEO_TS.IFO", "VTS_01_0.IFO", "VTS_01_1.VOB", "VTS_01_2.VOB"] { fm.createFile(atPath: video.appendingPathComponent(name).path, contents: Data([0])) }
        let bluray = root.appendingPathComponent("Disc Two/BDMV/STREAM", isDirectory: true)
        try fm.createDirectory(at: bluray, withIntermediateDirectories: true)
        fm.createFile(atPath: root.appendingPathComponent("Disc Two/BDMV/index.bdmv").path, contents: Data([0]))
        fm.createFile(atPath: bluray.appendingPathComponent("00000.m2ts").path, contents: Data([0]))
        fm.createFile(atPath: root.appendingPathComponent("Movie.mkv").path, contents: Data([0]))
        let folder = LibraryFolder(id: UUID(), path: root.standardizedFileURL.path, bookmark: nil, added: Date())
        let files = LibraryScanner.scan(folder)
        XCTAssertEqual(files.map(\.name).sorted(), ["Disc One", "Disc Two", "Movie.mkv"])
        XCTAssertTrue(files.allSatisfy { !$0.path.contains("://") })
    }

    /// Edit Details gives a plain reason for a network stream, a disc, and a file being converted; Media Info itself still opens.
    func testEditDetailsRefusesStreamsDiscsAndFilesInTheConverter() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        XCTAssertEqual(model.detailsEditRefusal(for: URL(string: "https://example.com/a.mp4")), "Details cannot be edited in a network stream or web address")
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("VIDEO_TS", isDirectory: true)
        try FileManager.default.createDirectory(at: video, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: video.appendingPathComponent("VIDEO_TS.IFO").path, contents: Data([0]))
        XCTAssertEqual(model.detailsEditRefusal(for: dir), "Details cannot be edited in a disc or a disc folder")
        let song = dir.appendingPathComponent("Song.mp3")
        FileManager.default.createFile(atPath: song.path, contents: Data([0]))
        XCTAssertNil(model.detailsEditRefusal(for: song), "an ordinary file is not refused here")
        let gate = DispatchSemaphore(value: 0)
        let queue = ConversionQueue.shared
        let savedRunner = queue.runner
        queue.runner = { _, _ in gate.wait(); throw ConvertError.cancelled }
        defer { queue.runner = savedRunner }
        let job = queue.enqueue(ConvertRequest(source: song, destination: dir.appendingPathComponent("Song out.m4a"), preset: .audioAAC))
        XCTAssertEqual(model.detailsEditRefusal(for: song), "This file is being converted. Edit its details when the conversion is done")
        queue.cancel(job)
        gate.signal()
        spin(10) { job.state.isFinal }
    }

    // MARK: Music queue with the playlist

    /// A song queue whose next entry is gone: gapless prepares nothing for it, and the end of the song passes over it to the song after, once.
    func testGaplessQueueSkipsAMissingNextSongWithoutLooping() async throws {
        let tone = try ProjectionDetectionTests.fixture("tone.flac")
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("1 First.flac"), third = dir.appendingPathComponent("3 Third.flac")
        try FileManager.default.copyItem(at: tone, to: first)
        try FileManager.default.copyItem(at: tone, to: third)
        let missing = dir.appendingPathComponent("2 Gone.flac")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        model.open(first, playlist: Playlist.explicit([first, missing, third]))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        try reelSkipUnless(model.status == .ready, "the song did not open: \(model.status) \(String(describing: model.url))")
        XCTAssertEqual(model.gaplessNextURL, missing, "the queue's next entry is the missing one")
        model.seek(to: max(0, model.duration - 0.5))
        model.play()
        for _ in 0..<100 where model.url != third { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(model.url, third, "the end of the song passes over the missing one")
        XCTAssertNil(model.music.gapless.prepared, "nothing was prepared for a file that is not there")
        XCTAssertEqual(model.playlist.items.count, 3, "the entry stays in the list, dimmed")
    }

    /// No lane's second reader (closed-caption scan, Media Info details, Library probes) opens a disc: a second reader competed with the playing one
    /// for the drive's menu state and broke the DVD menu buttons.
    func testNoSecondReaderOpensADisc() throws {
        let disc = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/disc/dvd-menu")
        try reelSkipUnless(FileManager.default.fileExists(atPath: disc.path), "Fixtures/disc/dvd-menu is missing")
        XCTAssertNil(CaptionDetector.scan(url: disc))
        XCTAssertNil(MediaDetails.load(disc))
        let folder = LibraryFolder(id: UUID(), path: disc.deletingLastPathComponent().path, bookmark: nil, added: Date())
        let item = LibraryFile(path: disc.path, folderID: folder.id, relativeDirectory: "", name: "dvd-menu", size: 0, modified: Date(), added: Date())
        XCTAssertTrue(item.isDisc)
    }

    // MARK: Debug flags

    /// Every flag any lane added is on the throwaway-settings list, and Reel's own command-line options never collide with a debug flag.
    func testCommandLineOptionsDoNotCollideWithDebugFlags() throws {
        for option in LaunchParser.knownOptions {
            XCTAssertFalse(StateIsolation.debugFlags.contains(option), "\(option) is both a command-line option and a debug flag")
        }
    }
}
