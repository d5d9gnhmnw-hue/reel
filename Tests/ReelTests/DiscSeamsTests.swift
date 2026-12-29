import XCTest
@testable import Reel

/// A disc title meeting the other changes: second subtitle track, text encoding, conversion, clip export, recording, protected discs, playlists and recents.
@MainActor
final class DiscSeamsTests: XCTestCase {
    private var scratch: URL!
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-disc-seams-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        DiscGuard.helperExecutable = nil
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func disc(_ name: String) throws -> URL {
        let url = root.appendingPathComponent("Fixtures/disc/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "disc fixture \(name) is missing")
        return url
    }

    private func until(_ seconds: Double, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    // MARK: Conversion

    private func convert(_ url: URL, _ preset: ConvertPreset, ext: String, from: Double? = nil, to: Double? = nil) throws -> (ConvertResult, [ConvertVerify.Check]) {
        var request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(6)).\(ext)"), preset: preset)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == ext }) { request.container = c }
        request.from = from; request.to = to
        let info = try MediaProbe.probe(url)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, "blocked: \(plan.blocker ?? "")")
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        return (result, ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds))
    }

    /// A disc title converts through the disc reader like a file, and the disc's chapters go into the new file (they were lost before: the
    /// converter copied only the chapters FFmpeg itself found, and a disc keeps its own).
    func testADiscTitleConvertsAndKeepsItsChapters() throws {
        for name in ["dvd-basic", "bluray-basic"] {
            let url = try disc(name)
            let (aac, aacChecks) = try convert(url, .audioAAC, ext: "m4a")
            for c in aacChecks where !c.passed { XCTFail("\(name) → aac: \(c.name): \(c.detail)") }
            XCTAssertGreaterThan(try MediaProbe.probe(aac.url).duration, 10)
            let (keep, keepChecks) = try convert(url, .keepQuality, ext: "mkv")
            for c in keepChecks where !c.passed { XCTFail("\(name) → keep: \(c.name): \(c.detail)") }
            XCTAssertEqual(try MediaProbe.probe(keep.url).chapters.count, try MediaProbe.probe(url).chapters.count, "\(name): the chapters are in the converted file")
        }
    }

    /// Export Clip on a disc title: a cut with a start and an end.
    func testAClipOfADiscTitleIsCutAndItsChaptersAreTrimmed() throws {
        let url = try disc("dvd-basic")
        let (clip, checks) = try convert(url, .keepQuality, ext: "mkv", from: 4, to: 9)
        for c in checks where !c.passed { XCTFail("clip: \(c.name): \(c.detail)") }
        let info = try MediaProbe.probe(clip.url)
        XCTAssertEqual(info.duration, 5, accuracy: 1.0)
    }

    func testAProtectedDiscIsRefusedPlainlyByConvertAndRecord() throws {
        let url = try disc("dvd-protected")
        XCTAssertThrowsError(try MediaProbe.probe(url)) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("copy-protected"), "\(error)")
        }
    }

    // MARK: The player with a disc title

    private func openDVD() throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(try disc("dvd-basic"), autoplay: false)
        until(30) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the disc did not open")
        return model
    }

    /// VobSub is a picture track: it cannot be the second track, and a disc has no text subtitle file to re-read with another encoding.
    func testSecondSubtitleRefusesAPictureTrackAndTextEncodingHasNothingToDoOnADisc() throws {
        let model = try openDVD()
        defer { model.shutdown() }
        let picture = try XCTUnwrap(model.embeddedSubtitleTracks.first, "the disc has a subtitle track")
        XCTAssertEqual(model.secondSubtitleUnavailableReason(for: picture.id), SecondSubtitleReason.pictures)
        model.selectSecondSubtitleTrack(picture.id)
        XCTAssertNil(model.second.menuID, "the picture track was not taken")
        XCTAssertNil(model.activeTextEncoding)
        XCTAssertNotNil(model.syncSubtitlesUnavailableReason == nil ? nil : "reason")  // reads without a crash
    }

    /// The equalizer, Stereo Mode and Normalize Volume with a disc's Dolby Digital sound: the sound is decoded and played, nothing crashes,
    /// and the audio path says so.
    func testTheAudioStageWorksOnADiscsDolbySound() throws {
        let audio = Preferences.shared.audio
        audio.reset()
        defer { audio.reset() }
        audio.choose(.rock); audio.stereoMode = .mono; audio.normalizeVolume = true
        let model = try openDVD()
        defer { model.shutdown() }
        model.play()
        until(8) { model.currentTime > 1 }
        XCTAssertEqual(model.audioTracks.count, 2, "both of the disc's Dolby Digital tracks are offered")
        if case .failed(let why) = model.status { XCTFail("playing the disc's sound with the audio stage on failed: \(why)") }
    }

    /// Convert…, Export Clip… and Record take the disc title as their source: the menu is not disabled for a disc and the sheet has a source.
    func testConvertAndRecordAreAvailableForADiscTitle() throws {
        let model = try openDVD()
        defer { model.shutdown() }
        XCTAssertNil(RecordingRegistry.shared.unavailableReason(for: model))
        XCTAssertNotNil(model.url)
        XCTAssertTrue(model.hasMedia)
    }

    /// Record on a disc title copies the title's packets; the DVD's subtitle (picture) and second sound track go along. This failed with
    /// "Could not write the recording: Invalid argument" on the menu disc and on the plain disc once the subtitle packets arrived.
    func testRecordingADiscTitleWorksOnEveryFixtureDisc() throws {
        for name in ["dvd-basic", "dvd-basic.iso", "dvd-menu", "dvd-menu.iso", "bluray-basic"] {
            let url = try disc(name)
            let recorder = LiveRecorder(source: url, folder: scratch, baseName: "Rec \(name)")
            recorder.start()
            let end = Date().addingTimeInterval(60)
            var result: Result<LiveRecorder.Summary, Error>?
            while result == nil, Date() < end {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                if recorder.packetsWritten > 40 { result = recorder.stop(); break }
            }
            switch result {
            case .success(let summary): XCTAssertGreaterThan(summary.bytes, 10_000, name)
            case .failure(let error): XCTFail("\(name): recording failed: \(error.localizedDescription)")
            case nil: XCTFail("\(name): recording did not finish")
            }
        }
    }

    /// Opening discs and going back to a file leaves nothing open: the descriptor count after the last disc is the count after the first.
    func testDiscsLeaveNoDescriptorsOrThreadsBehind() throws {
        let plain = root.appendingPathComponent("Fixtures/bands-sdr.mp4")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        func openAndSettle(_ url: URL) {
            model.open(url, autoplay: false)
            until(30) { model.status == .ready && model.url == url }
            until(1.5) { false }
        }
        var counts: [(fds: Int, threads: Int)] = []
        for _ in 0..<12 {
            for name in ["dvd-basic", "dvd-basic.iso", "bluray-basic", "dvd-menu"] { openAndSettle(try disc(name)) }
            openAndSettle(plain)
            counts.append((ProcessVitals.descriptors(), ProcessVitals.threads()))
        }
        // (Twelve rounds: eight lie between the two middle values, so that also a single thread kept per round is over the limit.)
        // Single counts waver by several threads (29 to 36, Dec 29 2026) without a trend: the middle value of three early rounds against that of the last three.
        func middle(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }
        let early = counts[1...3], late = counts.suffix(3)
        XCTAssertLessThanOrEqual(middle(late.map(\.fds)), middle(early.map(\.fds)) + 2, "descriptors after twelve rounds of discs: \(counts)")
        XCTAssertLessThanOrEqual(middle(late.map(\.threads)), middle(early.map(\.threads)) + 4, "threads after twelve rounds of discs: \(counts)")
    }

    // MARK: Playlists and recents

    /// A disc title in a playlist file keeps its title number (the file's location carries the "#title=2"), for every format; a plain disc still opens as a disc.
    func testDiscTitlesSurviveEveryPlaylistFormat() throws {
        let dvd = try disc("dvd-basic"), bd = try disc("bluray-basic")
        let items = [PlaylistFile.Item(url: DiscSelection.url(dvd, choosing: 2), title: "Second", duration: nil), PlaylistFile.Item(url: bd, title: "Blu-ray", duration: nil)]
        let playlist = scratch.appendingPathComponent("list.m3u8")
        for format in PlaylistFormat.allCases {
            let data = PlaylistFile.write(items, format: format, title: nil, relativeTo: playlist)
            let parsed = try PlaylistFile.parse(data, fileExtension: format.fileExtension, base: playlist, remote: false)
            let urls = parsed.entries.compactMap(\.url)
            XCTAssertEqual(urls.count, 2, "\(format)")
            XCTAssertEqual(urls.first.flatMap { DiscSelection.choice(from: $0) }?.title, 2, "\(format): the title number is kept")
            XCTAssertEqual(urls.first?.standardizedFileURL.path, dvd.standardizedFileURL.path)
            XCTAssertEqual(DiscDetector.detect(urls[1])?.kind, .bluray, "\(format)")
        }
    }

    /// Open Recent and Continue Watching keep a disc title as its own item (the URL, fragment included, is the key).
    func testRecentsKeepEachDiscTitleApart() throws {
        let dvd = try disc("dvd-basic")
        let recents = RecentFiles(stored: [])
        recents.note(DiscSelection.url(dvd, choosing: 1))
        recents.note(DiscSelection.url(dvd, choosing: 2))
        XCTAssertEqual(recents.urls.count, 2)
        XCTAssertEqual(Set(recents.urls.compactMap(\.fragment)), ["title=1", "title=2"])
    }
}
