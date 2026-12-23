import XCTest
@testable import Reel

/// Seams of the merge of the 0.1.44 lanes (Library list, captions round 2, 3D and projection, hunt X3) into 0.1.45
/// (convert/stream/record round 2, redaction, shortcut editor fixes): each test crosses one border between the two sides.
@MainActor
final class MergeM5Tests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-m5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private var sources: URL { HDRWholeInterfaceTests.sources }

    // MARK: 1. Captions with the converter

    /// The sidecar of a conversion never replaces a file that is already there (a sidecar of an earlier conversion, the owner's own subtitles): it takes the next number,
    /// and nothing but the finished .srt is left in the folder.
    func testTheCaptionSidecarTakesTheNextNumberInsteadOfReplacing() throws {
        let source = try ProjectionDetectionTests.fixture("cc-708.ts")
        let output = scratch.appendingPathComponent("Movie.mp4")
        let existing = scratch.appendingPathComponent("Movie.srt")
        try "owner's own subtitles".write(to: existing, atomically: true, encoding: .utf8)
        let first = try XCTUnwrap(CaptionCarrying.writeSidecar(source: source, beside: output))
        XCTAssertEqual(first.lastPathComponent, "Movie 2.srt")
        let second = try XCTUnwrap(CaptionCarrying.writeSidecar(source: source, beside: output))
        XCTAssertEqual(second.lastPathComponent, "Movie 3.srt")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "owner's own subtitles")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted(), ["Movie 2.srt", "Movie 3.srt", "Movie.srt"], "no temporary file is left behind")
        XCTAssertTrue(try String(contentsOf: first, encoding: .utf8).contains("HELLO 708 POP ON"))
    }

    /// A cancelled export writes nothing at all (the file appears in one atomic write after the last caption was read).
    func testACancelledSidecarLeavesNothing() throws {
        let source = try ProjectionDetectionTests.fixture("cc-708.ts")
        let output = scratch.appendingPathComponent("Clip.mp4")
        XCTAssertThrowsError(try CaptionCarrying.writeSidecar(source: source, beside: output, isCancelled: { true }))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
    }

    /// Every path that ends in a recording or a stream is a packet copy (nothing re-encodes the picture), so the captions inside it stay; the queue is the only
    /// place that writes sidecars, and it does so after the converter finished (Quit waits for it).
    func testRecordingsAndStreamsCopyPacketsAndOnlyTheQueueWritesSidecars() throws {
        let plan = CaptionCarrying.plan(sourceCarriesCaptions: true, videoCodec: "h264", outputContainer: "mkv", path: .streamCopy)
        XCTAssertEqual(plan.outcome, .kept)
        for file in ["Network/BackgroundRecordings.swift", "Export/RecordingRegistry.swift", "Stream/StreamPlan.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(text.contains("writeSidecar"), "\(file) writes no sidecar of its own")
        }
        let queue = try String(contentsOf: sources.appendingPathComponent("Export/ConversionQueue.swift"), encoding: .utf8)
        XCTAssertTrue(queue.contains("ConvertCaptions.finish"))
        let run = try XCTUnwrap(queue.range(of: "ConvertCaptions.finish"))
        let signal = try XCTUnwrap(queue.range(of: "done.signal()"))
        XCTAssertLessThan(run.lowerBound, signal.lowerBound, "Quit waits for the sidecar: the semaphore is signaled after it")
    }

    // MARK: 9. AV1 into MOV

    /// FFmpeg's MOV muxer refuses AV1, so Convert says so in a plain sentence before it starts instead of failing at the first write.
    func testAV1IntoMOVIsRefusedWithAPlainSentenceAndMP4StillTakesIt() throws {
        let source = try ProjectionDetectionTests.fixture("pattern-av1-opus.mkv")
        let info = try MediaProbe.probe(source)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("o.mov"), preset: .keepQuality)
        request.container = .mov
        let mov = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let blocker = try XCTUnwrap(mov.blocker)
        XCTAssertTrue(blocker.contains("cannot go in"), blocker)
        XCTAssertTrue(blocker.contains("Matroska"), blocker)
        request.container = .mp4
        request.destination = scratch.appendingPathComponent("o.mp4")
        XCTAssertNil(ConvertPlanner.plan(info: info, request: request, sourceBytes: nil).blocker)
        XCTAssertFalse(ContainerFit.movVideo.contains("av1"))
        XCTAssertTrue(ContainerFit.mp4Video.contains("av1"))
    }

    // MARK: 2. Launch options with the picture geometry

    /// A projected picture keeps its own geometry: the launch crop and rotate are refused with the Video menu's reason and change nothing; deinterlace is not a geometry choice.
    func testLaunchCropAndRotateAreRefusedWhileThePictureIsProjected() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false; prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        model.open(try ProjectionDetectionTests.fixture("proj-equirect360-sv3d.mp4"), autoplay: false)
        spin(12) { model.status == .ready && model.projection.detection.setup.rendersThroughProjection }
        try reelSkipUnless(model.status == .ready && model.projection.isActive, "the 360 fixture did not open projected")
        var options = LaunchOptions()
        options.crop = "16:9"
        options.rotate = 90
        var notes: [String] = []
        let before = model.look.geometry
        model.applyLaunchVideoOptions(options, notes: &notes)
        XCTAssertEqual(model.look.geometry, before, "the projected picture is left alone")
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(notes.allSatisfy { $0.contains("not applied") && $0.contains(ProjectionReasons.noGeometry) }, "\(notes)")
    }

    // MARK: 3. Menus

    /// AirPlay and the Equalizer never share a key, whichever way the commands are listed.
    func testAirPlayAndEqualizerKeysAreDifferent() throws {
        let commands = try String(contentsOf: sources.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        let airplay = try String(contentsOf: sources.appendingPathComponent("AirPlay/AirPlayMenus.swift"), encoding: .utf8)
        XCTAssertTrue(airplay.contains(".keyboardShortcut(\"a\", modifiers: [.command, .option])"))
        XCTAssertFalse((commands + airplay).contains(".keyboardShortcut(\"e\", modifiers: [.command, .option])"), "Option-Command-E belongs to the Equalizer")
        let equalizer = try String(contentsOf: sources.appendingPathComponent("App/AudioStageMenus.swift"), encoding: .utf8)
        XCTAssertTrue(equalizer.contains(".keyboardShortcut(\"e\", modifiers: [.command, .option])"))
    }

    // MARK: 5. Redaction

    func testMediaInfoJSONAndTextHideTheSecretsOfANetworkAddress() throws {
        let url = URL(string: "https://user:hunter2@media.example.test/live/stream.m3u8?token=SECRETTOKEN123&quality=hd")!
        let info = MediaInfo(url: url, container: "hls", containerLongName: "HLS", duration: 0, bitRate: 0, title: nil, streams: [], chapters: [])
        let json = String(decoding: try MediaInfoReport.json(info: info, details: nil, engine: nil, decoding: nil, hardware: nil, speed: nil), as: UTF8.self)
        let text = MediaInfoText.make(info: info, details: nil, engine: nil, decoding: nil, hardware: nil, speed: nil)
        for output in [json, text] {
            for secret in ["hunter2", "SECRETTOKEN123", "user:"] { XCTAssertFalse(output.contains(secret), "\(secret) in \(output)") }
            XCTAssertTrue(output.contains("media.example.test"))
        }
    }

    func testTheLogAndItsExportNeverCarryAnAddressSecret() {
        let store = LogStore(capacity: 50)
        store.record(.info, "Captions", "Looking for captions in https://user:hunter2@media.example.test/live.ts?token=SECRETTOKEN123&sig=ABCDEF")
        store.record(.warning, "FFmpeg/http", "Opening 'https://media.example.test/a.ts?X-Plex-Token=PLEXSECRET9' failed")
        let lines = store.snapshot()
        for includeNames in [true, false] {
            let text = LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: includeNames, header: "Reel", now: Date())
            for secret in ["hunter2", "SECRETTOKEN123", "ABCDEF", "PLEXSECRET9"] { XCTAssertFalse(text.contains(secret), "\(secret) (file names \(includeNames)): \(text)") }
        }
    }

    // MARK: 6. Damaged state and the Library

    /// The address list and the recent discs live in defaults: a value of the wrong kind reads as an empty list and the next note replaces it with a good one.
    func testAddressListAndRecentDiscsRecoverFromDamagedValues() throws {
        let defaults = MemoryDefaults()
        defaults.set("not a list", forKey: "recentStreams")
        defaults.set(Data("{ broken".utf8), forKey: "recentDiscs")
        let history = StreamHistory(defaults: defaults, secrets: MemoryTokenStore())
        XCTAssertEqual(history.entries, [])
        history.note(URL(string: "https://media.example.test/live.m3u8?token=T1")!)
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertFalse(history.entries[0].contains("T1"))
        let discs = RecentDiscs(defaults: defaults)
        XCTAssertEqual(discs.entries { _ in true }, [])
        let folder = scratch.appendingPathComponent("DISC")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
        discs.clear()
        XCTAssertEqual(discs.entries { _ in true }, [])
    }

    /// The Library reads headers and lists folders only: the disc readers, the title picker and the recent-discs list are not part of it.
    func testTheLibraryHasNoDiscReader() throws {
        let folder = sources.appendingPathComponent("Library")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            for reader in ["DVDStream", "BlurayStream", "DiscRouter", "RecentDiscs", "DiscTitle", "DiscPlayback"] {
                XCTAssertFalse(text.contains(reader), "\(name) uses \(reader)")
            }
        }
    }

    /// A song with a hostile CUE sheet next to it: the hand-over to it still carries the saved downmix and the audio delay (plus the output device's delay).
    func testTheNextSongCarriesDownmixAndDelayWhateverItsCueSheetSays() throws {
        let hostile = "FILE \"a.wav\" WAVE\n  TRACK 01 AUDIO\n    INDEX 01 99999999:00:00\n  TRACK 02 AUDIO\n    INDEX 01 00:00:00\n"
        _ = CueSheet.parse(hostile)   // does not crash; the tracks that cannot be placed are skipped
        let song = scratch.appendingPathComponent("a.wav")
        try Data().write(to: song)
        try hostile.write(to: scratch.appendingPathComponent("a.cue"), atomically: true, encoding: .utf8)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.rememberTracks = true
        prefs.updateRememberedTracks(for: song) { $0.audioDelay = 0.25; $0.downmix = DownmixMode.night.rawValue }
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        model.deviceAudioDelay = 0.05
        XCTAssertEqual(model.gaplessAudioDelay(for: song), 0.30, accuracy: 0.0001)
        XCTAssertEqual(model.gaplessDownmix(for: song), .night)
    }

    // MARK: 7. State isolation

    /// Every flag of both sides is listed (the wider source scan lives in the isolation tests; this one names the flags that came from the merge).
    func testTheMergedFlagsAreListedInStateIsolation() throws {
        let text = try String(contentsOf: sources.appendingPathComponent("Services/StateIsolation.swift"), encoding: .utf8)
        for flag in ["--export-captions", "--teletext-report", "--spatial-report", "--convert", "--record"] {
            XCTAssertTrue(text.contains("\"\(flag)\""), flag)
        }
    }
}
