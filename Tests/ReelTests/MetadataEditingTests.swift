import XCTest
@testable import Reel

final class MetadataEditingTests: XCTestCase {
    private func copy(_ source: URL, as name: String) throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("edit-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    private var cover: Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    private func roundTrip(_ url: URL, cover: MetadataEdits.Cover = .keep, file: StaticString = #filePath, line: UInt = #line) throws {
        let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "New Title"), ("artist", "An Artist"), ("album", "An Album"), ("date", "1999"), ("track", "7"), ("comment", "Hello")], cover: cover)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.temporary.path), file: file, line: line)
        // Until commit the original is untouched.
        XCTAssertNil(MediaDetails.load(url)?.tag("album").flatMap { $0 == "An Album" ? $0 : nil }, file: file, line: line)
        try MetadataWriter.commit(prepared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.temporary.path), file: file, line: line)
        let details = try XCTUnwrap(MediaDetails.load(url), file: file, line: line)
        XCTAssertEqual(details.tag("title"), "New Title", file: file, line: line)
        XCTAssertEqual(details.tag("artist"), "An Artist", file: file, line: line)
        XCTAssertEqual(details.tag("album"), "An Album", file: file, line: line)
        XCTAssertEqual(details.tag("comment"), "Hello", file: file, line: line)
        if case .replace = cover { XCTAssertNotNil(details.coverArt, file: file, line: line) }
        XCTAssertNotNil(try? MediaProbe.probe(url), file: file, line: line)
    }

    func testMP4() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try roundTrip(copy(Fixtures.make("meta-a.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "a.mp4"), cover: .replace(cover))
    }
    func testMKV() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try roundTrip(copy(Fixtures.make("meta-a.mkv", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "a.mkv"), cover: .replace(cover))
    }
    func testMP3() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try roundTrip(copy(Fixtures.make("meta-s.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "s.mp3"), cover: .replace(cover))
    }
    func testFLAC() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try roundTrip(copy(Fixtures.make("meta-s.flac", ["-vn", "-c:a", "flac"]), as: "s.flac"), cover: .replace(cover))
    }
    func testOpusTagsOnly() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        try roundTrip(copy(Fixtures.make("meta-s.opus", ["-vn", "-c:a", "libopus"]), as: "s.opus"))
    }

    func testOpusCoverFailsAndLeavesFileAlone() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try copy(Fixtures.make("meta-s.opus", ["-vn", "-c:a", "libopus"]), as: "s.opus")
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try MetadataWriter.prepare(url: url, changes: [("title", "x")], cover: .replace(cover)))
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)).filter { $0.contains("reel-edit") }.count, 0)
    }

    func testRemoveCoverKeepsOtherTags() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try copy(Fixtures.make("meta-s.mp3", ["-vn", "-c:a", "libmp3lame"]), as: "s.mp3")
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [("title", "Keep Me")], cover: .replace(cover)))
        XCTAssertNotNil(MediaDetails.load(url)?.coverArt)
        try MetadataWriter.commit(MetadataWriter.prepare(url: url, changes: [], cover: .remove))
        let details = MediaDetails.load(url)
        XCTAssertNil(details?.coverArt)
        XCTAssertEqual(details?.tag("title"), "Keep Me")
    }

    func testDiscardLeavesOriginalAndNoTemporary() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try copy(Fixtures.make("meta-a.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"]), as: "a.mp4")
        let before = try Data(contentsOf: url)
        let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "Nope")], cover: .keep)
        MetadataWriter.discard(prepared)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)), ["a.mp4"])
    }

    func testEditsDiffAndTrim() {
        var a = MetadataEdits(); a.title = "Same"; a.artist = "Old"
        var b = a; b.artist = "  New  "; b.album = ""
        XCTAssertEqual(b.changes(from: a).map(\.key), ["artist"])
        XCTAssertEqual(b.changes(from: a).first?.value, "New")
        XCTAssertFalse(a.hasChanges(from: a))
        b.artist = "Old"; b.cover = .remove
        XCTAssertTrue(b.hasChanges(from: a))
    }

    func testBlockedReasons() {
        XCTAssertEqual(MetadataEditSupport.blockedReason(for: nil, container: nil), "Open a video first")
        XCTAssertNotNil(MetadataEditSupport.blockedReason(for: URL(string: "https://example.com/a.mp4"), container: "mov,mp4,m4a,3gp,3g2,mj2"))
        XCTAssertNotNil(MetadataEditSupport.blockedReason(for: URL(fileURLWithPath: "/tmp/a.avi"), container: "avi"))
        XCTAssertNotNil(MetadataEditSupport.format(container: "mp3", pathExtension: "MP3"))
        XCTAssertNil(MetadataEditSupport.format(container: "mp3", pathExtension: "wav"))
    }

    func testCoverPictureConversion() throws {
        let png = cover
        XCTAssertEqual(CoverPicture.make(from: png)?.isPNG, true)
        let tiff = NSBitmapImageRep(data: png)!.tiffRepresentation!
        XCTAssertEqual(CoverPicture.make(from: tiff)?.isPNG, false)
        XCTAssertNil(CoverPicture.make(from: Data("nope".utf8)))
    }

    func testMediaInfoTextCopyAll() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try Fixtures.make("meta-a.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"])
        let info = try MediaProbe.probe(url)
        let text = MediaInfoText.make(info: info, details: MediaDetails.load(url), engine: "Native", decoding: nil, hardware: nil, speed: nil)
        XCTAssertTrue(text.contains("h264") || text.contains("H.264") || text.contains("AVC"))
        XCTAssertFalse(text.isEmpty)
    }
}
