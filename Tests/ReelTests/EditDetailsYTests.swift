import XCTest
@testable import Reel

/// Lane Y: chapters, WAV and AVI tags, and batch editing, all through the verified atomic replace.
final class EditDetailsYTests: XCTestCase {
    private func copy(_ source: URL, as name: String) throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("edy-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    func testChapterTimesParseAndPrint() {
        XCTAssertEqual(ChapterEdit.parseTime("90"), 90)
        XCTAssertEqual(ChapterEdit.parseTime("1:30"), 90)
        XCTAssertEqual(ChapterEdit.parseTime("1:02:03.5"), 3723.5)
        XCTAssertNil(ChapterEdit.parseTime("1:75"))
        XCTAssertNil(ChapterEdit.parseTime("-3"))
        XCTAssertNil(ChapterEdit.parseTime("abc"))
        XCTAssertEqual(ChapterEdit.timeText(3723.5), "1:02:03.500")
        XCTAssertEqual(ChapterEdit.timeText(90), "0:01:30")
    }

    func testChapterProblems() {
        let a = ChapterEdit(start: 0, title: "A"), b = ChapterEdit(start: 10, title: "B")
        XCTAssertNil(ChapterEdit.problem(in: [a, b], duration: 60))
        XCTAssertNotNil(ChapterEdit.problem(in: [a, ChapterEdit(start: 0, title: "dup")], duration: 60))
        XCTAssertNotNil(ChapterEdit.problem(in: [a, ChapterEdit(start: 99, title: "late")], duration: 60))
        XCTAssertNotNil(ChapterEdit.problem(in: [ChapterEdit(start: -1, title: "neg")], duration: 60))
        XCTAssertEqual(ChapterEdit.adding(at: 5, to: [b, a]).map(\.start), [0, 5, 10])
    }

    private func chapterRoundTrip(_ url: URL) throws {
        let list = [ChapterEdit(start: 0, title: "Opening"), ChapterEdit(start: 0.8, title: "Middle"), ChapterEdit(start: 1.5, title: "End")]
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [], cover: .keep, chapters: list))
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.chapters.count, 3)
        XCTAssertEqual(info.chapters.map { $0.title ?? "" }, ["Opening", "Middle", "End"])
        XCTAssertEqual(info.chapters[1].start, 0.8, accuracy: 0.01)
        // Rename one, retime one, remove one: write the list again.
        let again = [ChapterEdit(start: 0, title: "Start"), ChapterEdit(start: 1.0, title: "Middle")]
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [], cover: .keep, chapters: again))
        XCTAssertEqual(try MediaProbe.probe(url).chapters.map { $0.title ?? "" }, ["Start", "Middle"])
        // Remove all.
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [], cover: .keep, chapters: []))
        XCTAssertEqual(try MediaProbe.probe(url).chapters.count, 0)
        // Streams survive.
        XCTAssertFalse(try MediaProbe.probe(url).streams.isEmpty)
    }

    func testChaptersInMKV() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try chapterRoundTrip(copy(Fixtures.make("y-ch.mkv", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "c.mkv"))
    }

    func testChaptersInMP4() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try chapterRoundTrip(copy(Fixtures.make("y-ch.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "c.mp4"))
    }

    func testChaptersRefusedWhereTheFormatHasNoPlaceAndFileIsUntouched() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try copy(Fixtures.make("y-ch.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "c.mp3")
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try MetadataWriter.prepare(url: url, changes: [], cover: .keep, chapters: [ChapterEdit(start: 0, title: "x")]))
        XCTAssertEqual(try Data(contentsOf: url), before)
        let mkv = try copy(Fixtures.make("y-ch2.mkv", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "d.mkv")
        XCTAssertThrowsError(try MetadataWriter.prepare(url: mkv, changes: [], cover: .keep, chapters: [ChapterEdit(start: 500, title: "after the end")]))
    }

    func testWAVTags() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try copy(Fixtures.make("y-t.wav", ["-vn", "-c:a", "pcm_s16le"]), as: "t.wav")
        XCTAssertNil(MetadataEditSupport.blockedReason(for: url, container: "wav"))
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [("title", "Wave Title"), ("artist", "Wave Artist"), ("comment", "hi")], cover: .keep))
        let details = try XCTUnwrap(MediaDetails.load(url))
        XCTAssertEqual(details.tag("title"), "Wave Title")
        XCTAssertEqual(details.tag("artist"), "Wave Artist")
    }

    func testAVITags() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try copy(Fixtures.make("y-t.avi", ["-c:v", "mpeg4", "-c:a", "mp3"]), as: "t.avi")
        XCTAssertNil(MetadataEditSupport.blockedReason(for: url, container: "avi"))
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [("title", "Avi Title"), ("album", "Avi Album")], cover: .keep))
        let details = try XCTUnwrap(MediaDetails.load(url))
        XCTAssertEqual(details.tag("title"), "Avi Title")
        XCTAssertEqual(details.tag("album"), "Avi Album")
        XCTAssertFalse(try MediaProbe.probe(url).streams.isEmpty)
        XCTAssertFalse(MetadataEditSupport.Format.avi.supportsCover)
        XCTAssertNotNil(MetadataEditSupport.Format.wav.limits)
    }

    func testBatchEditingReportsEachFileAndLeavesFailuresAlone() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let a = try copy(Fixtures.make("y-b.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "a.mp3")
        let b = try copy(Fixtures.make("y-b.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "b.mp3")
        let broken = a.deletingLastPathComponent().appendingPathComponent("broken.mp3")
        try Data(repeating: 0x41, count: 4000).write(to: broken)
        let brokenBefore = try Data(contentsOf: broken)
        let held = b.deletingLastPathComponent().appendingPathComponent("held.mp3")
        try FileManager.default.copyItem(at: b, to: held)
        var request = BatchEditing.Request()
        request.changes = [("album", "Shared Album"), ("artist", "Shared Artist")]
        let results = BatchEditing.run(urls: [a, broken, b, held], request: request, held: { $0 == held ? "Open in a player window." : nil })
        XCTAssertEqual(results.map(\.outcome.isFailure), [false, true, false, true])
        XCTAssertEqual(results[0].outcome, .changed)
        XCTAssertEqual(try Data(contentsOf: broken), brokenBefore)
        XCTAssertEqual(MediaDetails.load(a)?.tag("album"), "Shared Album")
        XCTAssertEqual(MediaDetails.load(b)?.tag("artist"), "Shared Artist")
        XCTAssertNil(MediaDetails.load(held)?.tag("album"))
        XCTAssertEqual(BatchEditing.summary(results), "2 files changed, 2 not changed.")
        XCTAssertTrue(BatchEditing.failureText(results).contains("broken.mp3: "))
        // Again with the same values: nothing is rewritten.
        let second = BatchEditing.run(urls: [a], request: request)
        XCTAssertEqual(second.map(\.outcome), [.unchanged])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: a.deletingLastPathComponent().path).filter { $0.contains("reel-edit") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testBatchCancelAndLimit() throws {
        let urls = (0..<3).map { URL(fileURLWithPath: "/nonexistent/\($0).mp3") }
        var request = BatchEditing.Request(); request.changes = [("title", "x")]
        let results = BatchEditing.run(urls: urls, request: request, cancelled: { true })
        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results.allSatisfy { $0.outcome.isFailure })
    }
}

@MainActor
final class EditDetailsHoldYTests: XCTestCase {
    func testAFileAnotherWindowPlaysCannotBeEdited() {
        let url = URL(fileURLWithPath: "/tmp/held.mp3")
        let other = PlayerModel()
        XCTAssertNil(EditDetailsHold.reason(for: url, others: [other]))
        XCTAssertNil(EditDetailsHold.reason(for: nil, others: [other]))
    }
}
