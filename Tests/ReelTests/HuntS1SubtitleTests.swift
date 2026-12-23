import XCTest
@testable import Reel

/// Lane S1: the subtitle findings of the 1.0.1 audit (5, 7, 8, 12, 13, 14), each as what the viewer would see.
@MainActor
final class HuntS1SubtitleTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = Fixtures.dir.appendingPathComponent("s1-\(UUID().uuidString)")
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

    // MARK: 5, several files beside a film

    func testThePreferredLanguageIsShownAmongSeveralFiles() async throws {
        let film = try video("Movie.mkv")
        for code in ["de", "en"] { try srt("Movie.\(code).srt", code) }
        let m = model(MemoryDefaults(), preferred: "en")
        defer { m.shutdown() }
        try await open(m, film)
        await wait { m.activeExternalSubtitleID != nil }
        await settle()
        XCTAssertEqual(shown(m), "Movie.en.srt")
    }

    func testEveryFileBesideTheFilmIsListedInNameOrder() async throws {
        let film = try video("Movie.mkv")
        for code in ["ar", "cs", "da", "de", "en"] { try srt("Movie.\(code).srt", code) }
        let m = model(MemoryDefaults(), preferred: "en")
        defer { m.shutdown() }
        try await open(m, film)
        await wait { m.externalSubtitles.count == 5 && m.activeExternalSubtitleID != nil }
        XCTAssertEqual(m.externalSubtitles.map(\.url.lastPathComponent), ["ar", "cs", "da", "de", "en"].map { "Movie.\($0).srt" })
        XCTAssertEqual(shown(m), "Movie.en.srt")
    }

    func testTheNextEpisodeShowsTheLanguageChosenOnTheLastOne() async throws {
        let one = try video("Show S01E01.mkv"), two = try video("Show S01E02.mkv")
        for episode in ["E01", "E02"] { for code in ["de", "en"] { try srt("Show S01\(episode).\(code).srt", code) } }
        let defaults = MemoryDefaults()
        let m = model(defaults)
        defer { m.shutdown() }
        try await open(m, one)
        await wait { m.externalSubtitles.count == 2 }
        m.selectSubtitleTrack("ext:" + (m.externalSubtitles.first { $0.url.lastPathComponent.contains(".en.") }?.id ?? ""))
        XCTAssertEqual(shown(m), "Show S01E01.en.srt")
        try await open(m, two)
        await wait { m.externalSubtitles.count == 2 && m.activeExternalSubtitleID != nil }
        await settle()
        XCTAssertEqual(shown(m), "Show S01E02.en.srt")
    }

    /// What 1.0.3 stored for a subtitle file had no language: it still reads, and the language setting decides.
    func testASeriesChoiceFromBeforeStillReads() async throws {
        let two = try video("Show S01E02.mkv")
        for code in ["de", "en"] { try srt("Show S01E02.\(code).srt", code) }
        let defaults = MemoryDefaults()
        let old = #"{"subtitle":{"kind":"external","isForced":false,"isHearingImpaired":false},"updated":\#(Date().timeIntervalSince1970),"series":"\#(SeriesFolderKey.seriesCode(for: two)!)"}"#
        defaults.set([SeriesFolderKey.key(for: two)!: Data(old.utf8)], forKey: "seriesChoices")
        let m = model(defaults, preferred: "en")
        defer { m.shutdown() }
        XCTAssertEqual(m.preferences.seriesChoices(for: two)?.subtitle?.kind, .external)
        try await open(m, two)
        await wait { m.activeExternalSubtitleID != nil }
        await settle()
        XCTAssertEqual(shown(m), "Show S01E02.en.srt")
    }

    /// (Small) A chosen file that was deleted no longer keeps the other files beside the film from showing.
    func testADeletedChoiceDoesNotHoldTheOtherFilesBack() async throws {
        let film = try video("Movie.mkv")
        let chosen = try srt("Movie.fr.srt", "fr")
        try srt("Movie.srt", "plain")
        let defaults = MemoryDefaults()
        let m = model(defaults)
        try await open(m, film)
        await wait { m.externalSubtitles.count == 2 }
        m.selectSubtitleTrack("ext:" + chosen.absoluteString)
        m.shutdown()
        try FileManager.default.removeItem(at: chosen)
        let again = model(defaults)
        defer { again.shutdown() }
        try await open(again, film)
        await wait(5) { again.activeExternalSubtitleID != nil }
        XCTAssertEqual(shown(again), "Movie.srt")
    }

    // MARK: 7, two series in one folder

    func testOneSeriesDoesNotGetAnothersTiming() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let alpha = folder.appendingPathComponent("Alpha S01E01.mkv")
        let beta = folder.appendingPathComponent("Beta S01E01.mkv"), betaTwo = folder.appendingPathComponent("Beta S01E02.mkv")
        prefs.updateSeriesChoices(for: alpha) { $0.subtitleDelay = 2; $0.rate = 1.25; $0.framing = Framing(); $0.audio = SeriesAudioChoice(language: "de", channels: 2, title: nil, isCommentary: false) }
        prefs.updateSeriesChoices(for: beta) { $0.subtitle = .off }
        let entry = try XCTUnwrap(prefs.seriesChoices(for: betaTwo))
        let carried = PlayerModel.carriedChoices(entry, for: betaTwo, asNext: false)
        XCTAssertNil(carried.subtitleDelay)
        XCTAssertNil(carried.rate)
        XCTAssertNil(carried.framing)
        XCTAssertEqual(carried.audio?.language, "de", "the language is the viewer's, not the show's")
        XCTAssertEqual(carried.subtitle, SeriesSubtitleChoice.off)
    }

    func testTheSameSeriesKeepsItsTimingAcrossChanges() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let one = folder.appendingPathComponent("Alpha S01E01.mkv"), two = folder.appendingPathComponent("Alpha S01E02.mkv")
        prefs.updateSeriesChoices(for: one) { $0.subtitleDelay = 2 }
        prefs.updateSeriesChoices(for: two) { $0.subtitle = .off }
        XCTAssertEqual(prefs.seriesChoices(for: two)?.subtitleDelay, 2)
        let film = folder.appendingPathComponent("A Film.mkv"), extra = folder.appendingPathComponent("Behind the Scenes.mkv")
        prefs.updateSeriesChoices(for: film) { $0.audioDelay = 1 }
        prefs.updateSeriesChoices(for: extra) { $0.subtitle = .off }
        XCTAssertEqual(prefs.seriesChoices(for: extra)?.audioDelay, 1, "files without episode numbers are one group, as before")
    }

    // MARK: 8, taking a sync back

    private func synced(_ defaults: MemoryDefaults, _ film: URL, _ sync: RememberedSync, delay: Double? = nil, preferred: String? = nil) {
        Preferences(defaults: defaults).updateRememberedTracks(for: film) { $0.subtitleSync = sync; $0.subtitleDelay = delay }
    }

    func testARememberedSyncCanBeRemovedAndStaysRemoved() async throws {
        let film = try video("Movie.mkv")
        let file = try srt("Movie.srt", "line")
        let defaults = MemoryDefaults()
        synced(defaults, film, RememberedSync(subtitle: "file:Movie.srt", offset: -2, rate: 1.04, split: true), delay: 0.5)
        let m = model(defaults)
        try await open(m, film)
        await wait { m.subtitleSync.applied != nil }
        XCTAssertEqual(m.subtitleShift, -2, accuracy: 1e-9)
        XCTAssertTrue(m.canRemoveSubtitleSync)
        m.removeSubtitleSync()
        XCTAssertEqual(m.subtitleShift, 0)
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertEqual(m.subtitleDelay, 0.5, accuracy: 1e-9, "the viewer's own delay stays")
        XCTAssertFalse(m.canRemoveSubtitleSync)
        XCTAssertNil(m.preferences.rememberedTracks(for: film)?.subtitleSync)
        XCTAssertEqual(shown(m), file.lastPathComponent)
        m.shutdown()
        let again = model(defaults)
        defer { again.shutdown() }
        try await open(again, film)
        await wait { again.activeExternalSubtitleID != nil }
        XCTAssertEqual(again.subtitleRate, 1)
        XCTAssertEqual(again.subtitleShift, 0)
    }

    /// An entry from 0.1.35 has its shift inside the remembered delay: removing it takes the shift out of the delay too.
    func testAnOldFormSyncIsRemovedWholly() async throws {
        let film = try video("Movie.mkv")
        try srt("Movie.srt", "line")
        let defaults = MemoryDefaults()
        synced(defaults, film, RememberedSync(subtitle: "file:Movie.srt", offset: 3, rate: 1), delay: 3.5)
        let m = model(defaults)
        defer { m.shutdown() }
        try await open(m, film)
        await wait { m.subtitleSync.applied != nil }
        m.removeSubtitleSync()
        XCTAssertEqual(m.subtitleShownDelay, 0.5, accuracy: 1e-9)
    }

    // MARK: 12, the synced copy of a track inside the video

    private func embeddedFilm() async throws -> (URL, String) {
        let first = try srt("source-a.txt.srt", "German line"), second = try srt("source-b.txt.srt", "English line")
        let made = try Fixtures.make("s1-embedded.mkv", ["-i", first.path, "-i", second.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s",
                                                          "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt", "-metadata:s:s:0", "language=ger", "-metadata:s:s:1", "language=eng"], seconds: 40)
        let sub = folder.appendingPathComponent("inside")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let film = sub.appendingPathComponent("Inside.mkv")
        try FileManager.default.copyItem(at: made, to: film)
        let m = model(MemoryDefaults())
        defer { m.shutdown() }
        try await open(m, film)
        await wait { m.embeddedSubtitleTracks.count == 2 }
        return (film, try XCTUnwrap(m.embeddedSubtitleTracks.last?.id))
    }

    private func expectSyncedCopy(_ defaults: MemoryDefaults, _ film: URL, _ embedded: String) async throws {
        let again = model(defaults)
        defer { again.shutdown() }
        try await open(again, film)
        await wait(8) { again.activeExternalSubtitleID != nil }
        XCTAssertEqual(again.activeExternalSubtitleID, "synced-track:" + embedded)
        XCTAssertEqual(again.subtitleShift, 2, accuracy: 1e-9)
    }

    func testTheSyncedCopyIsThereAgainAfterBeingPicked() async throws {
        let (film, embedded) = try await embeddedFilm()
        let defaults = MemoryDefaults()
        synced(defaults, film, RememberedSync(subtitle: "track:" + embedded, offset: 2, rate: 1, split: true))
        let m = model(defaults)
        try await open(m, film)
        m.selectSubtitleTrack(embedded)
        await wait { m.activeExternalSubtitleID != nil }
        m.selectSubtitleTrack(m.embeddedSubtitleTracks.first!.id)
        m.selectSubtitleTrack("ext:synced-track:" + embedded)
        m.shutdown()
        try await expectSyncedCopy(defaults, film, embedded)
    }

    /// What 1.0.3 stored: a subtitle "file" called synced-track:…
    func testAStoredPickOfTheCopyFromBeforeStillWorks() async throws {
        let (film, embedded) = try await embeddedFilm()
        let defaults = MemoryDefaults()
        synced(defaults, film, RememberedSync(subtitle: "track:" + embedded, offset: 2, rate: 1, split: true))
        Preferences(defaults: defaults).updateRememberedTracks(for: film) { $0.subtitle = TrackChoice(kind: .external, id: "synced-track:" + embedded, title: "English (synced)") }
        try await expectSyncedCopy(defaults, film, embedded)
    }

    // MARK: 13, loading an edited file again

    func testLoadingAnEditedFileAgainShowsTheNewLines() async throws {
        let film = try video("Movie.mkv")
        let file = try srt("other.srt", "Teh typo")
        let defaults = MemoryDefaults()
        let m = model(defaults)
        defer { m.shutdown() }
        try await open(m, film)
        m.loadSubtitleFile(file)
        await wait { m.activeExternalSubtitleID != nil }
        try srt("other.srt", "The fixed line", age: 100)
        m.loadSubtitleFile(file)
        await wait(5) { m.externalSubtitles.first?.track.all.first?.text == "The fixed line" }
        XCTAssertEqual(m.externalSubtitles.map { $0.track.all.compactMap(\.text) }, [["The fixed line"]])
    }

    func testASyncDoesNotStayOnAnEditedFile() async throws {
        let film = try video("Movie.mkv")
        try srt("Movie.srt", "old words")
        let cues = [SyncCue(start: 0, end: 30, text: "old words")]
        let defaults = MemoryDefaults()
        synced(defaults, film, RememberedSync(subtitle: "file:Movie.srt", offset: -2, rate: 1.04, fingerprint: PlayerModel.fingerprint(of: cues), split: true))
        let m = model(defaults)
        defer { m.shutdown() }
        try await open(m, film)
        await wait { m.subtitleSync.applied != nil }
        XCTAssertEqual(m.subtitleShift, -2, accuracy: 1e-9)
        try srt("Movie.srt", "new words", age: 100)
        // The address the window lists it under (the temporary folder is reached through a link).
        m.loadSubtitleFile(try XCTUnwrap(m.externalSubtitles.first).url)
        await wait(5) { m.subtitleSync.applied == nil }
        XCTAssertEqual(m.subtitleShift, 0)
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertNil(m.preferences.rememberedTracks(for: film)?.subtitleSync)
    }

    // MARK: 14, a VobSub pair

    /// A two-language VobSub pair, its .sub padded past the size a text subtitle may have.
    private func vobsub(_ base: String) throws {
        func bytes16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        func packet(stream: UInt8, pts seconds: Double) -> [UInt8] {
            let x1 = 260, x2 = 459, y1 = 400, y2 = 439, header = 4
            let line = bytes16((x2 - x1 + 1) << 2 | 1)
            let top = Array(Array(repeating: line, count: 20).joined()), bottom = top
            let control = header + top.count + bottom.count
            var commands: [UInt8] = [0x01, 0x03, 0x32, 0x10, 0x04, 0x00, 0xF0, 0x05,
                                     UInt8(x1 >> 4), UInt8((x1 & 0xF) << 4 | x2 >> 8), UInt8(x2 & 0xFF), UInt8(y1 >> 4), UInt8((y1 & 0xF) << 4 | y2 >> 8), UInt8(y2 & 0xFF), 0x06]
            commands += bytes16(header) + bytes16(header + top.count) + [0xFF]
            let next = control + 4 + commands.count
            var spu = bytes16(0) + bytes16(control) + top + bottom + bytes16(0) + bytes16(next) + commands + bytes16(1000) + bytes16(next) + [0x02, 0xFF]
            spu.replaceSubrange(0..<2, with: bytes16(spu.count))
            let pts = Int(seconds * 90_000)
            let stamp: [UInt8] = [UInt8(0x21 | (pts >> 29 & 0x0E)), UInt8(pts >> 22 & 0xFF), UInt8(0x01 | (pts >> 14 & 0xFE)), UInt8(pts >> 7 & 0xFF), UInt8(0x01 | (pts << 1 & 0xFE))]
            let body: [UInt8] = [0x81, 0x80, 0x05] + stamp + [stream] + spu
            let pack: [UInt8] = [0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x89, 0xC3, 0xF8]
            return pack + [0x00, 0x00, 0x01, 0xBD] + bytes16(body.count) + body
        }
        var sub: [UInt8] = []
        var index = "# VobSub index file, v7 (do not modify this line!)\nsize: 720x480\npalette: 000000, ffffff, 808080, 404040, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000\nlangidx: 0\n"
        for (number, code) in ["en", "de"].enumerated() {
            index += "\nid: \(code), index: \(number)\n"
            index += String(format: "timestamp: 00:00:02:000, filepos: %09x\n", sub.count)
            sub += packet(stream: UInt8(0x20 + number), pts: 2)
        }
        sub += Array(repeating: 0, count: 17 * 1024 * 1024)
        try Data(sub).write(to: folder.appendingPathComponent(base + ".sub"))
        try index.write(to: folder.appendingPathComponent(base + ".idx"), atomically: true, encoding: .utf8)
    }

    func testAVobSubPairIsOneFileWithEveryLanguageAndNoMessage() async throws {
        let film = try video("Movie.mkv")
        try vobsub("Movie")
        let m = model(MemoryDefaults(), preferred: "de")
        defer { m.shutdown() }
        try await open(m, film)
        var messages: [String] = []
        await wait(8) {
            if let text = m.hud?.text, !messages.contains(text) { messages.append(text) }
            return m.externalSubtitles.count == 2 && m.activeExternalSubtitleID != nil
        }
        await settle()
        if let text = m.hud?.text { messages.append(text) }
        XCTAssertEqual(messages.filter { $0.contains("too large") }, [])
        XCTAssertEqual(m.externalSubtitles.map(\.url.pathExtension), ["idx", "idx"])
        XCTAssertEqual(m.externalSubtitles.map(\.name), ["Movie.idx (English)", "Movie.idx (German)"])
        XCTAssertEqual(m.externalSubtitles.first { $0.id == m.activeExternalSubtitleID }?.name, "Movie.idx (German)")
        // The other language is read when it is chosen.
        m.selectSubtitleTrack("ext:" + (m.externalSubtitles.first?.id ?? ""))
        await wait(8) { m.externalSubtitles.first?.track.count ?? 0 > 0 }
        XCTAssertEqual(m.externalSubtitles.first?.track.count, 1)
    }
}
