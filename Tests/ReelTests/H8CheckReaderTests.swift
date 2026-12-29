import AppKit
import XCTest
@testable import Reel

/// Finding 1: what the readers behind Generate, Translate, Sync and the second subtitle make of a read that fails.
@MainActor
final class H8CheckReaderTests: Hunt8ACase {
    override func tearDown() async throws {
        H8BadRead.left = 0
        try await super.tearDown()
    }

    /// 90 s with a subtitle track of 45 lines, two seconds each.
    private func subtitled(_ ext: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let srt = try X5.scratch("h8c-srt").appendingPathComponent("lines.srt")
        var text = ""
        for n in 0..<45 { text += "\(n + 1)\n00:\(String(format: "%02d:%02d", n * 2 / 60, n * 2 % 60)),200 --> 00:\(String(format: "%02d:%02d", n * 2 / 60, n * 2 % 60)),900\nThis is line number \(n + 1).\n\n" }
        try text.write(to: srt, atomically: true, encoding: .utf8)
        return try Fixtures.make("h8c-sub.\(ext)", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:s", ext == "mp4" ? "mov_text" : "srt", "-metadata:s:s:0", "language=eng"] + E1Containers.video, seconds: 90)
    }

    /// The sound of the whole film is heard although one read of it timed out.
    private func sound(_ ext: String, of file: URL? = nil) throws {
        let film = try file ?? clip(ext)
        func heard(failing: Bool) throws -> (end: Double, seconds: Double) {
            let reader = try SpeechAudioReader(url: film, sampleRate: 16_000)
            try reader.begin(at: 0)
            var end = 0.0, chunks = 0
            while let chunk = reader.next() {
                end = chunk.start + chunk.duration
                chunks += 1
                if chunks == 20, failing {
                    let demuxer = try XCTUnwrap(Mirror(reflecting: reader).children.first { $0.label == "demuxer" }?.value as? Demuxer)
                    H8BadRead.arm(demuxer, times: 1)
                }
            }
            return (end, reader.producedSeconds)
        }
        let whole = try heard(failing: false), again = try heard(failing: true)
        h8Note("CHECK 1 sound \(ext): whole to \(whole.end) (\(whole.seconds) s), with one failed read to \(again.end) (\(again.seconds) s), failed \(H8BadRead.hit)")
        XCTAssertEqual(H8BadRead.hit, 1, "the read did not fail: the test proves nothing")
        XCTAssertGreaterThan(again.end, whole.end - 1, "one failed read ended the listening")
        XCTAssertGreaterThan(again.seconds, whole.seconds - 7, "more than a few seconds are missing")
    }
    func testOneFailedReadDoesNotEndTheSoundMKV() throws { try sound("mkv") }
    func testOneFailedReadDoesNotEndTheSoundMP4() throws { try sound("mp4") }
    func testOneFailedReadDoesNotEndTheSoundTS() throws { try sound("ts") }
    func testOneFailedReadDoesNotEndTheSoundAAC() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try sound("aac", of: Fixtures.make("h8c-sound.aac", ["-vn", "-c:a", "aac"], seconds: 90))
    }

    /// A subtitle track inside a film whose share is lost for a dozen reads: the whole track (a line or two may be missing), or an error. Never a piece.
    private func track(_ ext: String) throws {
        let film = try subtitled(ext)
        let index = try XCTUnwrap(MediaProbe.probe(film).subtitleStreams.first?.index)
        XCTAssertEqual(try SubtitleFile.loadEmbedded(of: film, streamIndex: index).count, 45)
        let share = H8LostShare(film, from: 10)
        let result = Result { try SubtitleFile.loadEmbedded(of: film, streamIndex: index) }
        share.over()
        XCTAssertTrue(share.wasLost, "the reads did not fail: the test proves nothing")
        switch result {
        case .success(let cues):
            h8Note("CHECK 1 track \(ext): \(cues.count) of 45 lines")
            XCTAssertGreaterThanOrEqual(cues.count, 42, "a piece of the track passes for the whole one")
        case .failure(let error):
            h8Note("CHECK 1 track \(ext): \(error.localizedDescription)")
        }
    }
    func testATrackIsWholeOrAnErrorMKV() throws { try track("mkv") }
    /// (An MP4 is read by jumping about. H8LostShare's socket refuses the jumps too, which a pulled disk and a lost share do not do: only their reads fail.)
    func testATrackIsWholeOrAnErrorMP4() throws { try lostReads("mp4", times: 12, whole: true) }
    func testATrackWhoseDriveStaysAwayIsAnErrorMP4() throws { try lostReads("mp4", times: .max, whole: false) }
    func testATrackWhoseDriveStaysAwayIsAnErrorMKV() throws { try lostReads("mkv", times: .max, whole: false) }
    private func lostReads(_ ext: String, times: Int, whole: Bool) throws {
        let film = try subtitled(ext)
        let index = try XCTUnwrap(MediaProbe.probe(film).subtitleStreams.first?.index)
        var reads: [ObjectIdentifier: Int] = [:], armed = false
        H8BadRead.hit = 0
        Demuxer.beforeReadOf = { demuxer in
            reads[ObjectIdentifier(demuxer), default: 0] += 1
            // (A share that stays away does so for the second reader as well.)
            if reads[ObjectIdentifier(demuxer)] == 10, !armed || !whole { armed = true; H8BadRead.arm(demuxer, times: times, code: -ENOTCONN) }
        }
        defer { Demuxer.beforeReadOf = nil; H8BadRead.left = 0 }
        let result = Result { try SubtitleFile.loadEmbedded(of: film, streamIndex: index) }
        XCTAssertGreaterThan(H8BadRead.hit, 0, "the reads did not fail: the test proves nothing")
        switch result {
        case .success(let cues): XCTAssertTrue(whole, "\(cues.count) of 45 lines pass for the whole track"); XCTAssertGreaterThanOrEqual(cues.count, 42, "a piece of the track passes for the whole one")
        case .failure(let error): h8Note("CHECK 1 lost reads \(ext): \(error.localizedDescription)")
        }
    }

    /// One or two reads of an MKV fail and FFmpeg goes on with its next cluster without a word: the track is read once more, so no line is missing.
    private func noHole(failing times: Int) throws {
        let film = try subtitled("mkv")
        let index = try XCTUnwrap(MediaProbe.probe(film).subtitleStreams.first?.index)
        var reads = 0
        H8BadRead.hit = 0
        Demuxer.beforeReadOf = { demuxer in
            reads += 1
            if reads == 10 { H8BadRead.arm(demuxer, times: times) }
        }
        defer { Demuxer.beforeReadOf = nil }
        let cues = try SubtitleFile.loadEmbedded(of: film, streamIndex: index)
        XCTAssertEqual(H8BadRead.hit, times, "the reads did not fail: the test proves nothing")
        XCTAssertEqual(cues.count, 45, "a track with a hole passes for the whole one")
    }
    func testOneFailedReadLeavesNoHoleInATrackMKV() throws { try noHole(failing: 1) }
    func testTwoFailedReadsLeaveNoHoleInATrackMKV() throws { try noHole(failing: 2) }

    /// The drive goes for good in the middle of a second run: the whole list of before is back in the window, and the reason is said.
    func testTheEarlierListComesBackWhenTheDriveIsGoneForGood() async throws {
        disk = try H8Disk(label: "cg")
        let disk = disk!, film = try disk.put(try clip("mkv"), as: "film.mkv"), store = GeneratedSubtitleStore()
        let model = model()
        model.generatedStore = store
        model.speechTranscriber = StubTranscriber()
        model.open(film, autoplay: false)
        await wait(15) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the film did not load")
        await wait(2)
        model.generateSubtitles(locale: Locale(identifier: "en_US"))
        await wait(30) { model.generated.isComplete }
        await wait(0.5)
        let whole = model.generated.cues.count
        XCTAssertGreaterThan(whole, 10)
        disk.pull(atRead: 1500)
        model.generateSubtitles(locale: Locale(identifier: "en_US"))
        await wait(1) { model.generated.isRunning }
        await wait(40) { !model.generated.isRunning }
        await wait(0.5)
        h8Note("CHECK 1 generate, gone for good: whole \(whole), now \(model.generated.cues.count), error \(model.generated.lastError ?? "-"), hud \(model.hud?.text ?? "-")")
        XCTAssertEqual(model.generated.cues.count, whole, "a cut list took the place of the whole one")
        XCTAssertNotNil(model.generated.lastError)
    }

    /// The same at a first run: what was made stays, but it does not count as complete.
    func testAFirstRunThatLosesItsDriveIsNotComplete() async throws {
        disk = try H8Disk(label: "cf")
        let disk = disk!, film = try disk.put(try clip("mkv"), as: "film.mkv")
        let model = model()
        model.generatedStore = GeneratedSubtitleStore()
        model.speechTranscriber = StubTranscriber()
        model.open(film, autoplay: false)
        await wait(15) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the film did not load")
        await wait(2)
        disk.pull(atRead: 1500)
        model.generateSubtitles(locale: Locale(identifier: "en_US"))
        await wait(1) { model.generated.isRunning }
        await wait(40) { !model.generated.isRunning }
        h8Note("CHECK 1 generate, first run, gone for good: \(model.generated.cues.count) lines, complete \(model.generated.isComplete), hud \(model.hud?.text ?? "-")")
        XCTAssertFalse(FileManager.default.fileExists(atPath: film.path), "the disk did not go: the test proves nothing")
        XCTAssertFalse(model.generated.isComplete, "a piece counts as the whole list")
    }
}
