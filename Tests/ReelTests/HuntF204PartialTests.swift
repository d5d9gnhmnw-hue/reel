import XCTest
@testable import Reel

/// A film with a place that can never be read: every reader of its subtitle track fails at its `from`th read and at all after it. (Only those readers: the
/// player's own, and those it starts for the film's colors and captions, read on.)
private final class F204BadPlace: @unchecked Sendable {
    private var counts: [ObjectIdentifier: Int] = [:], readers: [Demuxer] = []
    private(set) var failed = 0
    /// `readers`: how many of them meet it, one after the other.
    init(_ url: URL, from: Int, readers most: Int = .max) {
        Demuxer.beforeReadOf = { [self] demuxer in
            guard demuxer.url == url, demuxer.activeStreams.count == 1, demuxer.info.subtitleStreams.contains(where: { demuxer.activeStreams.contains($0.index) }) else { return }
            if counts[ObjectIdentifier(demuxer)] == nil { readers.append(demuxer) }   // (kept, so that no later one gets its number)
            counts[ObjectIdentifier(demuxer), default: 0] += 1
            guard counts[ObjectIdentifier(demuxer)] == from, failed < most else { return }
            H8BadRead.arm(demuxer, times: .max, code: -EIO)
            failed += 1
        }
    }
    func over() { Demuxer.beforeReadOf = nil; H8BadRead.left = 0; readers = [] }
}

/// Lane F204: a film with a place that can never be read, and a caption file whose drive goes away (stand-ins only, libx264).
@MainActor
final class HuntF204PartialTests: Hunt8ACase {
    /// A film of 90 s with a subtitle track of 45 lines.
    private func subtitled() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let srt = try X5.scratch("f204-srt").appendingPathComponent("lines.srt")
        var text = ""
        for n in 0..<45 { text += "\(n + 1)\n00:\(String(format: "%02d:%02d", n * 2 / 60, n * 2 % 60)),200 --> 00:\(String(format: "%02d:%02d", n * 2 / 60, n * 2 % 60)),900\nThis is line number \(n + 1).\n\n" }
        try text.write(to: srt, atomically: true, encoding: .utf8)
        return try Fixtures.make("f204-sub.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:s", "srt", "-metadata:s:s:0", "language=eng"] + E1Containers.video, seconds: 90)
    }

    private func ready(_ film: URL, store: GeneratedSubtitleStore, translator: SubtitleTranslating? = nil) async throws -> PlayerModel {
        let model = model()
        model.generatedStore = store
        if let translator { model.subtitleTranslator = translator }
        model.open(film, autoplay: false)
        await wait(15) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the film did not load")
        await wait(3) { !model.embeddedSubtitleTracks.isEmpty }
        await wait(2)   // the player has filled its queues and reads nothing more
        return model
    }

    func testASecondTrackShowsTheLinesThatCouldBeRead() async throws {
        disk = try H8Disk(label: "f204")
        let film = try disk!.put(try subtitled(), as: "film.mkv")
        let model = try await ready(film, store: GeneratedSubtitleStore())
        let id = try XCTUnwrap(model.embeddedSubtitleTracks.first?.id)
        let share = F204BadPlace(film, from: 20)
        defer { share.over() }
        model.selectSecondSubtitleTrack(id)
        await wait(30) { model.second.track != nil || model.second.menuID == nil }
        XCTAssertEqual(share.failed, 2, "the place was not met twice: the test proves nothing")
        let lines = model.second.track?.all.count ?? 0
        XCTAssertTrue((1..<45).contains(lines), "\(lines) lines, hud \(model.hud?.text ?? "-")")
        XCTAssertTrue(model.hud?.text?.contains("could not be read") == true, "not told: \(model.hud?.text ?? "-")")
    }

    /// The reader goes on behind a place it could not read, both times: the lines are not all of the track.
    func testAPlaceSkippedBothTimesDoesNotPassForTheWholeTrack() throws {
        let film = try subtitled()
        let index = try XCTUnwrap(MediaProbe.probe(film).subtitleStreams.first?.index)
        final class Reads: @unchecked Sendable { var by: [ObjectIdentifier: Int] = [:]; var skips = 0 }
        let reads = Reads()
        Demuxer.beforeReadOf = { demuxer in
            guard demuxer.url == film, let pb = demuxer.context.pointee.pb else { return }
            reads.by[ObjectIdentifier(demuxer), default: 0] += 1
            if reads.by[ObjectIdentifier(demuxer)] == 10 { pb.pointee.error = -EIO; reads.skips += 1 }
        }
        defer { Demuxer.beforeReadOf = nil }
        XCTAssertThrowsError(try SubtitleFile.loadEmbedded(of: film, streamIndex: index)) {
            XCTAssertGreaterThan(($0 as? PartialSubtitleTrack)?.cues.count ?? 0, 0, "\($0)")
        }
        XCTAssertEqual(reads.skips, 2, "not read twice: the test proves nothing")
    }

    /// The drive was away for a moment: the second read is whole, and the person gets it.
    func testATrackReadWholeTheSecondTimeIsGiven() throws {
        let film = try subtitled()
        let index = try XCTUnwrap(MediaProbe.probe(film).subtitleStreams.first?.index)
        let share = F204BadPlace(film, from: 20, readers: 1)
        defer { share.over() }
        XCTAssertEqual(try SubtitleFile.loadEmbedded(of: film, streamIndex: index).count, 45)
        XCTAssertEqual(share.failed, 1, "the reads did not fail: the test proves nothing")
    }

    /// Sync works with a line missing, as it did before; a track that breaks off is an error in the plain sentence.
    func testSyncGoesOnWithAHoleAndNotWithACutTrack() async throws {
        let film = try subtitled()
        let model = try await ready(film, store: GeneratedSubtitleStore())
        model.speechTranscriber = StubTranscriber()
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.first?.id)
        await wait(1)
        model.syncLanguage = .ready
        final class Reads: @unchecked Sendable { var by: [ObjectIdentifier: Int] = [:]; var skips = 0 }
        let reads = Reads()
        Demuxer.beforeReadOf = { demuxer in
            guard demuxer.url == film, demuxer.activeStreams.count == 1, demuxer.info.subtitleStreams.contains(where: { demuxer.activeStreams.contains($0.index) }), let pb = demuxer.context.pointee.pb else { return }
            reads.by[ObjectIdentifier(demuxer), default: 0] += 1
            if reads.by[ObjectIdentifier(demuxer)] == 10 { pb.pointee.error = -EIO; reads.skips += 1 }
        }
        model.syncSubtitles(locale: Locale(identifier: "en_US"))
        await wait(40) { !model.subtitleSync.isRunning }
        Demuxer.beforeReadOf = nil
        XCTAssertEqual(reads.skips, 2, "not read twice: the test proves nothing")
        XCTAssertEqual(model.subtitleSync.phase, .finished, model.subtitleSync.message ?? "-")
        let share = F204BadPlace(film, from: 20)
        defer { share.over() }
        model.syncSubtitles(locale: Locale(identifier: "en_US"))
        await wait(40) { !model.subtitleSync.isRunning }
        XCTAssertEqual(model.subtitleSync.message, ResilienceWording.driveGone)
    }

    /// A correction remembered for the track inside the film comes back with a line missing too (its copy is made from the lines there are).
    func testARememberedSyncComesBackWithAHole() async throws {
        let film = try subtitled()
        let first = try await ready(film, store: GeneratedSubtitleStore())
        let id = try XCTUnwrap(first.embeddedSubtitleTracks.first?.id)
        first.shutdown()
        let again = model { $0.updateRememberedTracks(for: film) { $0.subtitleSync = RememberedSync(subtitle: "track:" + id, offset: 2, rate: 1, split: true) } }
        again.open(film, autoplay: false)
        await wait(15) { again.status == .ready }
        await wait(3) { !again.embeddedSubtitleTracks.isEmpty }
        await wait(2)
        final class Reads: @unchecked Sendable { var by: [ObjectIdentifier: Int] = [:]; var skips = 0 }
        let reads = Reads()
        Demuxer.beforeReadOf = { demuxer in
            guard demuxer.url == film, demuxer.activeStreams.count == 1, demuxer.info.subtitleStreams.contains(where: { demuxer.activeStreams.contains($0.index) }), let pb = demuxer.context.pointee.pb else { return }
            reads.by[ObjectIdentifier(demuxer), default: 0] += 1
            if reads.by[ObjectIdentifier(demuxer)] == 10 { pb.pointee.error = -EIO; reads.skips += 1 }
        }
        defer { Demuxer.beforeReadOf = nil }
        again.selectSubtitleTrack(id)
        await wait(30) { again.activeExternalSubtitleID != nil }
        XCTAssertEqual(reads.skips, 2, "not read twice: the test proves nothing")
        XCTAssertEqual(again.activeExternalSubtitleID, "synced-track:" + id)
    }

    func testATranslationOfTheLinesThatCouldBeReadIsNotKept() async throws {
        disk = try H8Disk(label: "f204t")
        let film = try disk!.put(try subtitled(), as: "film.mkv")
        let store = GeneratedSubtitleStore()
        let model = try await ready(film, store: store, translator: StubTranslator())
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.first?.id)
        await wait(1)
        let before = store.keys(withPrefix: "").count
        let share = F204BadPlace(film, from: 20)
        defer { share.over() }
        model.translateSubtitles(from: "en", to: "de")
        await wait(2) { model.translated.isRunning }
        await wait(30) { !model.translated.isRunning }
        XCTAssertEqual(share.failed, 2, "the place was not met twice: the test proves nothing")
        let track = model.translated.tracks.first
        XCTAssertTrue((1..<45).contains(track?.cues.count ?? 0), "\(track?.cues.count ?? -1) lines, \(model.translated.lastError ?? "-")")
        XCTAssertEqual(track?.isComplete, false, "a piece of a track passes for all of it")
        XCTAssertEqual(store.keys(withPrefix: "").count, before, "a piece of a track was saved as the translation")
        XCTAssertTrue(model.hud?.text?.contains("could not be read") == true, "not told: \(model.hud?.text ?? "-")")
    }
}

/// E7 and E9.
final class HuntF204CaptionTests: XCTestCase {
    override func tearDown() { Demuxer.beforeReadOf = nil }

    /// FFmpeg reads a caption file whole while opening it. A drive that goes away then leaves an error on the reader: the lines so far are not the file.
    func testACaptionFileWhoseDriveWentAwayIsNotTakenForWhole() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = X5.fixture("cc-captions.scc")
        XCTAssertFalse(try CaptionFile.load(url).isEmpty)
        Demuxer.beforeReadOf = { demuxer in
            guard demuxer.url == url, let pb = demuxer.context.pointee.pb else { return }
            pb.pointee.error = -EIO
        }
        XCTAssertThrowsError(try CaptionFile.load(url)) { XCTAssertTrue(ResilienceWording.isDriveGone($0), "\($0)") }
    }

    /// A camera or a station left on for days: the newest captions still show.
    func testCaptionsGoOnAfterTheMostThatAreKept() {
        let track = SubtitleTrack()
        track.add([SubtitleCue(start: 0, end: .infinity, text: "still open")])
        let limit = SubtitleTrack.maximumCues
        var batch: [SubtitleCue] = []
        batch.reserveCapacity(limit + 1)
        for n in 1...(limit + 1) { batch.append(SubtitleCue(start: Double(n), end: Double(n) + 0.5, text: "c\(n)")) }
        track.add(batch)
        XCTAssertEqual(track.cues(at: Double(limit + 1) + 0.1).map(\.text).filter { $0 != "still open" }, ["c\(limit + 1)"])
        XCTAssertLessThanOrEqual(track.count, limit)
        XCTAssertTrue(track.all.contains { $0.text == "still open" }, "the open line was thrown out")
    }
}
