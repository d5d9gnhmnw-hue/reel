import XCTest
@testable import Reel

/// The check of lane S1: what it left open about the files beside a video and Remove Subtitle Sync.
@MainActor
final class HuntS1CheckTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = Fixtures.dir.appendingPathComponent("s1k-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    // MARK: Making things

    private func video(_ name: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let source = try Fixtures.make("s1-plain.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 40)
        let url = folder.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    @discardableResult
    private func srt(_ name: String, _ text: String, age: TimeInterval = 600) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try "1\n00:00:00,000 --> 00:00:30,000\n\(text)\n".write(to: url, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    private func model(_ defaults: MemoryDefaults, preferred: String? = nil) -> PlayerModel {
        let prefs = Preferences(defaults: defaults)
        prefs.engineMode = .extended
        if let preferred { prefs.preferredSubtitleLanguage = preferred }
        let m = PlayerModel(preferences: prefs)
        m.speechTranscriber = ScriptedListener(film: MadeUpFilm(seconds: 40, seed: 1))
        m.generatedStore = GeneratedSubtitleStore()
        return m
    }

    private func wait(_ timeout: Double = 20, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() { try? await Task.sleep(for: .milliseconds(30)) }
    }

    private func open(_ m: PlayerModel, _ url: URL) async throws {
        m.open(url, autoplay: false)
        await wait { m.status == .ready }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
    }

    /// Lets the loads that follow an open finish.
    private func settle() async { try? await Task.sleep(for: .milliseconds(900)) }

    private func shown(_ m: PlayerModel) -> String? { m.externalSubtitles.first { $0.id == m.activeExternalSubtitleID }?.url.lastPathComponent }

    private func film(_ name: String, withTrackInside language: String) throws -> URL {
        let text = try srt("inside.txt.srt", "inside")
        let made = try Fixtures.make("s1k-inside-\(language).mkv", ["-i", text.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt",
                                                                    "-metadata:s:s:0", "language=\(language)"], seconds: 40)
        let url = folder.appendingPathComponent(name)
        try FileManager.default.copyItem(at: made, to: url)
        return url
    }

    private func pick(_ m: PlayerModel, _ name: String) { m.selectSubtitleTrack("ext:" + (m.externalSubtitles.first { $0.url.lastPathComponent == name }?.id ?? "")) }

    // MARK: Forced and full

    /// Subtitles are off in Settings and the last episode showed the forced file; this one has only a full file: nothing, not every line.
    func testAForcedPickDoesNotBringAFullFile() async throws {
        let one = try video("Show S01E01.mkv"), two = try video("Show S01E02.mkv")
        try srt("Show S01E01.en.forced.srt", "forced"); try srt("Show S01E01.en.srt", "full"); try srt("Show S01E02.en.srt", "full")
        let m = model(MemoryDefaults(), preferred: "off")
        defer { m.shutdown() }
        try await open(m, one)
        await wait { m.externalSubtitles.count == 2 }
        pick(m, "Show S01E01.en.forced.srt")
        try await open(m, two)
        await wait { m.externalSubtitles.count == 1 }
        await settle()
        XCTAssertNil(shown(m))
    }

    /// The last episode showed the full file; this one has a forced file and a full track inside the video: the full track.
    func testAFullPickDoesNotBringAForcedFile() async throws {
        let one = try video("Show S01E01.mkv"), two = try film("Show S01E02.mkv", withTrackInside: "eng")
        try srt("Show S01E01.en.srt", "full"); try srt("Show S01E02.en.forced.srt", "forced")
        let m = model(MemoryDefaults(), preferred: "en")
        defer { m.shutdown() }
        try await open(m, one)
        await wait { m.externalSubtitles.count == 1 }
        pick(m, "Show S01E01.en.srt")
        try await open(m, two)
        await wait { m.externalSubtitles.count == 1 }
        await settle()
        XCTAssertNil(shown(m))
        XCTAssertNotNil(m.selectedEmbeddedSubtitleID)
    }

    func testTheOrderKeepsForcedAndFullApart() {
        func order(_ names: [String], forced: Bool, preferred: String) -> [String] {
            let files = names.map { name -> SubtitleSidecars.File in
                let url = URL(fileURLWithPath: "/x/" + name), info = SubtitleSidecars.nameInfo(of: url, video: URL(fileURLWithPath: "/x/Movie.mkv"))
                return SubtitleSidecars.File(url: url, language: info.language, isForced: info.forced, isHearingImpaired: info.hearingImpaired)
            }
            let last = SeriesSubtitleChoice(kind: .external, language: "en", isForced: forced, isHearingImpaired: false)
            return SubtitleSidecars.ordered(files, wanted: SubtitleSidecars.Wanted(series: last, preferred: preferred)).map(\.url.lastPathComponent)
        }
        XCTAssertEqual(order(["Movie.de.srt", "Movie.en.forced.srt"], forced: false, preferred: "de").first, "Movie.de.srt")
        XCTAssertEqual(order(["Movie.en.forced.srt", "Movie.srt"], forced: false, preferred: "").first, "Movie.srt")
        XCTAssertEqual(order(["Movie.de.srt", "Movie.en.srt"], forced: true, preferred: "").first, "Movie.en.srt")
        XCTAssertEqual(order(["Movie.en.forced.srt", "Movie.en.sdh.srt", "Movie.en.srt"], forced: false, preferred: "de"), ["Movie.en.srt", "Movie.en.sdh.srt", "Movie.en.forced.srt"])
    }

    // MARK: A file that cannot be read

    /// The file that would be shown is empty (a download that failed): the next one is shown, and nothing is said.
    func testAnUnreadableFileGivesWayToTheNext() async throws {
        let film = try video("Movie.mkv")
        try Data().write(to: folder.appendingPathComponent("Movie.en.srt"))
        try srt("Movie.en.sdh.srt", "sdh")
        let m = model(MemoryDefaults(), preferred: "en")
        defer { m.shutdown() }
        try await open(m, film)
        await wait(5) { m.activeExternalSubtitleID != nil }
        XCTAssertEqual(shown(m), "Movie.en.sdh.srt")
        XCTAssertEqual(m.externalSubtitles.count, 1)
        XCTAssertNil(m.hud)
    }

    /// The same on the next episode of a series, with subtitles off in Settings; a forced file does not take the full one's place.
    func testAnUnreadableCarriedFileGivesWayOnlyToItsOwnKind() async throws {
        let one = try video("Show S01E01.mkv"), two = try video("Show S01E02.mkv"), three = try video("Show S01E03.mkv")
        try srt("Show S01E01.en.srt", "full")
        for episode in ["2", "3"] { try Data().write(to: folder.appendingPathComponent("Show S01E0\(episode).en.srt")) }
        try srt("Show S01E02.en.sdh.srt", "sdh"); try srt("Show S01E03.en.forced.srt", "forced")
        let m = model(MemoryDefaults(), preferred: "off")
        defer { m.shutdown() }
        try await open(m, one)
        await wait { m.externalSubtitles.count == 1 }
        pick(m, "Show S01E01.en.srt")
        try await open(m, two)
        await wait(5) { m.activeExternalSubtitleID != nil }
        XCTAssertEqual(shown(m), "Show S01E02.en.sdh.srt")
        try await open(m, three)
        await wait { m.externalSubtitles.count == 1 }
        await settle()
        XCTAssertNil(shown(m))
    }

    /// A picture file can be larger than all the text of a video may be together; the text files beside it are still listed.
    func testALargePictureFileDoesNotHideTheTextFiles() async throws {
        let film = try video("Movie.mkv")
        let large = folder.appendingPathComponent("Movie.a.sup")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(SubtitleSidecars.maximumTotalBytes) + 1)
        try handle.close()
        try srt("Movie.b.srt", "one"); try srt("Movie.c.srt", "two")
        let m = model(MemoryDefaults())
        defer { m.shutdown() }
        try await open(m, film)
        await wait(8) { m.externalSubtitles.filter { $0.url.pathExtension == "srt" }.count == 2 }
        XCTAssertEqual(m.externalSubtitles.map(\.url.lastPathComponent).filter { $0.hasSuffix(".srt") }, ["Movie.b.srt", "Movie.c.srt"])
    }

    // MARK: Pictures as the second track

    func testAPictureFileThatWasNotReadYetIsNotOfferedAsTheSecondTrack() async throws {
        let film = try video("Movie.mkv")
        let m = model(MemoryDefaults())
        defer { m.shutdown() }
        try await open(m, film)
        let file = SubtitleSidecars.File(url: folder.appendingPathComponent("Movie.idx"), stream: 1)
        m.listPictureSubtitle(file)
        XCTAssertEqual(m.secondSubtitleUnavailableReason(for: "ext:" + file.reference.absoluteString), SecondSubtitleReason.pictures)
    }

    // MARK: Remove Subtitle Sync on a translation

    /// A translation shows with the correction of the subtitle it was made from, so the correction can be taken back there too.
    func testRemovingASyncWhileItsTranslationIsShown() async throws {
        let film = try video("Movie.mkv")
        try srt("Movie.en.srt", "old words")
        let code = PlayerModel.fingerprint(of: [SyncCue(start: 0, end: 30, text: "old words")])
        let defaults = MemoryDefaults()
        Preferences(defaults: defaults).updateRememberedTracks(for: film) { $0.subtitleSync = RememberedSync(subtitle: "file:Movie.en.srt", offset: -2, rate: 1.04, fingerprint: code, split: true) }
        let m = model(defaults)
        defer { m.shutdown() }
        try await open(m, film)
        await wait { m.subtitleSync.applied != nil }
        let id = TranslatedSubtitlesState.idPrefix + code + "-de"
        m.translated.tracks.append(TranslatedSubtitlesState.Track(id: id, source: "en", target: "de", sourceKind: "external", fingerprint: code, sourceName: nil, cues: [], isComplete: true))
        let lines = SubtitleTrack()
        lines.add([SubtitleCue(start: 0, end: 30, text: "alte Worte")])
        m.externalSubtitles.append(PlayerModel.ExternalSubtitle(id: id, url: URL(string: "reel-translated:x")!, track: lines, title: "German"))
        m.selectSubtitleTrack("ext:" + id)
        XCTAssertEqual(m.subtitleShift, -2, accuracy: 1e-9)
        XCTAssertTrue(m.canRemoveSubtitleSync)
        m.removeSubtitleSync()
        XCTAssertEqual(m.subtitleShift, 0)
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertEqual(m.activeExternalSubtitleID, id, "the translation stays on")
        XCTAssertFalse(m.canRemoveSubtitleSync)
        XCTAssertNil(m.preferences.rememberedTracks(for: film)?.subtitleSync)
    }
}
