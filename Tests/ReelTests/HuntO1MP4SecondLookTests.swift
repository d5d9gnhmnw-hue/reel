import XCTest
@testable import Reel

/// Edit Details on MP4: chapter pictures beside a cover, and what a comparison of positions must not miss.
final class HuntO1MP4SecondLookTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        folder = Fixtures.dir.appendingPathComponent("o1mp4again-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    private func ffmpeg(_ args: [String], _ name: String) throws -> URL {
        let p = Process(), e = Pipe()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg); p.currentDirectoryURL = folder; p.standardError = e
        p.arguments = ["-nostdin", "-v", "error", "-y"] + args + [name]
        try p.run(); let text = e.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, String(decoding: text, as: UTF8.self))
        return folder.appendingPathComponent(name)
    }
    private let clip = ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=4", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=4",
                        "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac"]
    private func picture(_ color: String) throws -> Data { try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=\(color):size=64x64", "-frames:v", "1"], "\(color).png")) }

    /// A podcast with chapter pictures: picture track 3 named by the `chap` references beside the titles (same bytes and lengths, only two fields change).
    private func podcast(sound: Bool = false) throws -> URL {
        try Data(";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=2000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=2000\nEND=4000\ntitle=Two\n".utf8).write(to: folder.appendingPathComponent("ch.txt"))
        let base = try ffmpeg(clip, "base.mp4")
        let url = try ffmpeg(["-i", base.path, "-f", "lavfi", "-i", "testsrc=size=64x36:rate=1:duration=4", "-i", "ch.txt", "-map", "0:v", "-map", "0:a", "-map", "1:v", "-map_metadata", "2",
                              "-c:v:0", "copy", "-c:a", "copy", "-c:v:1", "mjpeg", "-pix_fmt:v:1", "yuvj420p"], "pics.mp4")
        // Every chap reference [4] becomes a reference to 4 and 3: the box grows by four bytes, and with it tref, trak and moov (movie box last).
        var d = [UInt8](try Data(contentsOf: url))
        func size(_ at: Int) -> Int { d[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        func put(_ v: Int, _ at: Int) { for i in 0..<4 { d[at + i] = UInt8(truncatingIfNeeded: v >> ((3 - i) * 8)) } }
        func find(_ type: String, _ from: Int, _ to: Int) -> Int? { var o = from; while o + 8 <= to { if String(decoding: d[o + 4..<o + 8], as: UTF8.self) == type { return o }; o += max(8, size(o)) }; return nil }
        let moov = find("moov", 0, d.count)!
        var at = moov + 8, number = 0
        while at + 8 <= moov + size(moov) {
            guard String(decoding: d[at + 4..<at + 8], as: UTF8.self) == "trak" else { at += size(at); continue }
            number += 1
            if let tref = find("tref", at + 8, at + size(at)), let chap = find("chap", tref + 8, tref + size(tref)) {
                if number == 3 { d.replaceSubrange(tref + 4..<tref + 8, with: Array("free".utf8)) }
                else {
                    d.insert(contentsOf: [0, 0, 0, 3], at: chap + size(chap))
                    for box in [chap, tref, at, moov] { put(size(box) + 4, box) }
                }
            }
            at += size(at)
        }
        let out = folder.appendingPathComponent("podcast.mp4")
        try Data(d).write(to: out)
        XCTAssertEqual(MetadataWriter.pictures(out).count, 1, "FFmpeg sees the chapter picture")
        return out
    }

    private func save(_ url: URL, title: String? = nil, cover: MetadataEdits.Cover = .keep, chapters: [ChapterEdit]? = nil) throws -> [String] {
        let p = try MetadataWriter.prepare(url: url, changes: title.map { [("title", $0)] } ?? [], cover: cover, chapters: chapters)
        try MetadataWriter.commit(p)
        return p.droppedTags
    }

    func testANewCoverOnAFileWithChapterPictures() throws {
        let url = try podcast(), red = try picture("red")
        XCTAssertNoThrow(try save(url, cover: .replace(red)))
        XCTAssertTrue(MetadataWriter.pictures(url).contains(red))
    }

    /// A podcast with a cover of its own beside the chapter pictures: the cover is the one shown, replaced and removed.
    func testTheCoverBesideChapterPicturesCanBeReplacedAndRemoved() throws {
        let url = try podcast(), red = try picture("red"), blue = try picture("blue")
        _ = try save(url, cover: .replace(red)); XCTAssertEqual(MediaDetails.load(url)?.coverArt, red)
        _ = try save(url, cover: .replace(blue)); XCTAssertEqual(MediaDetails.load(url)?.coverArt, blue)
        XCTAssertEqual(MetadataWriter.pictures(url).count, 2)
        _ = try save(url, cover: .remove); XCTAssertEqual(MetadataWriter.pictures(url).count, 1, "the chapter picture stays")
    }

    /// The cover is the same picture as the first chapter's, as podcasts often have it.
    func testACoverThatIsAlsoAChapterPictureCanBeRemoved() throws {
        let url = try podcast(), chapter = MetadataWriter.pictures(url)[0]
        _ = try save(url, cover: .replace(chapter)); XCTAssertEqual(MetadataWriter.pictures(url), [chapter, chapter])
        XCTAssertNoThrow(try save(url, cover: .remove)); XCTAssertEqual(MetadataWriter.pictures(url), [chapter])
        // Only the chapter's picture is left: nothing to remove, and the file stays as it is.
        let whole = try Data(contentsOf: url)
        XCTAssertThrowsError(try save(url, cover: .remove)); XCTAssertEqual(try Data(contentsOf: url), whole)
    }

    func testRemovingTheChaptersKeepsTheirPictures() throws {
        let url = try podcast()
        XCTAssertEqual(try save(url, chapters: []), [])
        XCTAssertEqual(MetadataWriter.pictures(url).count, 1)
        XCTAssertEqual(try save(url, chapters: [ChapterEdit(start: 1, title: "Again")]), [])
        XCTAssertEqual(MetadataWriter.pictures(url).count, 1)
        XCTAssertEqual(try MediaProbe.probe(url).chapters.map(\.title), ["Again"])
    }

    // MARK: What the comparison of positions cannot see. Each makes a right copy, spoils one position in it and asks the check.

    private func big(_ d: [UInt8], _ at: Int, _ count: Int) -> Int { d[at..<at + count].reduce(0) { $0 << 8 | Int($1) } }

    /// Fragments of the same size begin with the same sixteen bytes, so an index that names the wrong fragment passes.
    func testAFragmentIndexThatNamesTheWrongFragment() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "8", "-c:a", "pcm_s16le", "-movflags", "empty_moov+default_base_moof", "-frag_duration", "1000000"], "frag.mov")
        var d = [UInt8](try Data(contentsOf: url))
        let at = try XCTUnwrap(Data(d).range(of: Data("tfra".utf8))).lowerBound + 4
        let entry = 16 + 3, count = big(d, at + 12, 4)
        XCTAssertGreaterThan(count, 3)
        let third = at + 16 + 2 * entry + 8, second = at + 16 + entry + 8
        XCTAssertNotEqual(big(d, third, 8), big(d, second, 8))
        d.replaceSubrange(third..<third + 8, with: Array(d[second..<second + 8]))
        let copy = folder.appendingPathComponent("wrong.mov"); try Data(d).write(to: copy)
        XCTAssertNotNil(try MP4Editor.positionFault(original: url, new: copy, splices: [], chaptersReplaced: false), "the third entry names the second fragment")
    }

    /// Silence: chunk positions that are all wrong lead to the same zeros.
    func testPositionsInSilenceThatAreAllWrong() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "8", "-c:a", "pcm_s16le"], "silence.mov")
        var d = [UInt8](try Data(contentsOf: url))
        let at = try XCTUnwrap(Data(d).range(of: Data("stco".utf8))).lowerBound + 4
        for i in 1..<big(d, at + 4, 4) { let p = at + 8 + 4 * i, v = big(d, p, 4) - 64; for k in 0..<4 { d[p + k] = UInt8(truncatingIfNeeded: v >> ((3 - k) * 8)) } }
        let copy = folder.appendingPathComponent("wrong.mov"); try Data(d).write(to: copy)
        XCTAssertNotNil(try MP4Editor.positionFault(original: url, new: copy, splices: [], chaptersReplaced: false))
    }

    /// Dash cameras (Novatek) list the positions of their GPS blocks in a `gps ` box inside the movie box.
    func testAListOfGPSBlocksInTheMovieBox() throws {
        let base = try ffmpeg(clip + ["-movflags", "+faststart"], "fast.mp4")
        var d = [UInt8](try Data(contentsOf: base))
        func n(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> ((3 - $0) * 8)) } }
        let block = Array("freeGPS 51.5,-0.12 ".utf8)
        // The list takes the place of the movie box's user data (the same length, so nothing moves).
        let udta = try XCTUnwrap(Data(d).range(of: Data("udta".utf8))).lowerBound - 4, room = big(d, udta, 4)
        let list = n(24) + Array("gps ".utf8) + n(0x101) + n(1) + n(d.count) + n(block.count + 8)
        d.replaceSubrange(udta..<udta + room, with: list + n(room - 24) + Array("free".utf8) + [UInt8](repeating: 0, count: room - 32))
        let url = folder.appendingPathComponent("dashcam.mp4"); try Data(d + n(block.count + 8) + Array("free".utf8) + block).write(to: url)
        func target() throws -> [UInt8] { let f = [UInt8](try Data(contentsOf: url)), g = try XCTUnwrap(Data(f).range(of: Data("gps ".utf8))).lowerBound + 4, at = big(f, g + 8, 4) + 8; return Array(f[at..<min(f.count, at + block.count)]) }
        XCTAssertEqual(try target(), block)
        do { _ = try save(url, title: "A new title") } catch { return }
        XCTAssertEqual(try target(), block, "saved, and the list no longer leads to the GPS block")
    }

    /// A "meco" box holds more "meta" boxes, whose items are found by position as well.
    func testItemsOfAMetaBoxInsideMeco() throws {
        let url = try ffmpeg(clip + ["-movflags", "+faststart"], "meco.mp4")
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] { let n = body.count + 8; return (0..<4).map { UInt8(truncatingIfNeeded: n >> ((3 - $0) * 8)) } + Array(type.utf8) + body }
        let meco = box("meco", box("meta", [0, 0, 0, 0] + box("iloc", [UInt8](repeating: 0, count: 8))))
        let whole = try Data(contentsOf: url) + Data(meco)
        try whole.write(to: url)
        XCTAssertThrowsError(try save(url, title: String(repeating: "A much longer title. ", count: 400))) { XCTAssertTrue($0.localizedDescription.contains("stored by position"), $0.localizedDescription) }
        XCTAssertEqual(try Data(contentsOf: url), whole)
    }
}
