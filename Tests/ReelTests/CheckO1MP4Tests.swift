import XCTest
@testable import Reel

/// Adversarial cases against the MP4 writer of Edit Details (check of lane O1, part MP4). Every file is made here from ffmpeg output by
/// rearranging boxes with a parser of its own (it shares nothing with MP4Editor). The rule each test asks for: either the edit is refused
/// and the original stays byte for byte, or everything that is not the edited detail still points at the same bytes.
/// The four "...IsRefusedNotACrash" tests end the whole test process on the code that was checked: run them one at a time.
final class CheckO1MP4Tests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        folder = Fixtures.dir.appendingPathComponent("o1mp4-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    // MARK: Boxes

    private final class Node {
        let type: String; var body: [UInt8]; var kids: [Node]?; let start: Int   // where the box began in the file it was read from
        init(_ type: String, _ body: [UInt8] = [], kids: [Node]? = nil, start: Int = 0) { self.type = type; self.body = body; self.kids = kids; self.start = start }
        var bytes: [UInt8] { let b = kids.map { $0.flatMap(\.bytes) } ?? body; return CheckO1MP4Tests.n(b.count + 8, 4) + type.unicodeScalars.map { UInt8($0.value) } + b }
        func first(_ t: String) -> Node? { all(t).first }
        func all(_ t: String) -> [Node] { (kids ?? []).flatMap { ($0.type == t ? [$0] : []) + $0.all(t) } }
    }
    private static func n(_ v: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: v >> ((count - 1 - $0) * 8)) } }
    private func n(_ v: Int, _ count: Int = 4) -> [UInt8] { Self.n(v, count) }
    private func num(_ b: [UInt8], _ at: Int, _ count: Int = 4) -> Int { b[at..<at + count].reduce(0) { $0 << 8 | Int($1) } }
    private static let holders: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "udta", "edts", "tref", "moof", "traf", "mfra"]

    private func parse(_ d: [UInt8], _ from: Int = 0, _ to: Int? = nil) -> [Node] {
        var out: [Node] = [], o = from
        let end = to ?? d.count
        while o + 8 <= end {
            var size = num(d, o), head = 8
            let type = String(d[o + 4..<o + 8].map { Character(UnicodeScalar($0)) })
            if size == 1 { size = num(d, o + 8, 8); head = 16 }
            if size == 0 { size = end - o }
            guard size >= head, o + size <= end else { break }
            out.append(Node(type, Array(d[o + head..<o + size]), kids: Self.holders.contains(type) ? parse(d, o + head, o + size) : nil, start: o))
            o += size
        }
        return out
    }
    private func read(_ url: URL) throws -> [UInt8] { [UInt8](try Data(contentsOf: url)) }
    private func save(_ bytes: [UInt8], _ name: String) throws -> URL { let u = folder.appendingPathComponent(name); try Data(bytes).write(to: u); return u }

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

    /// The file with its movie box in front of the picture data and every stco moved to match. `change` edits the movie box first.
    private func movieFirst(_ d: [UInt8], between: [UInt8] = [], wide: Bool = false, change: (Node) -> Void = { _ in }) -> [UInt8] {
        let top = parse(d), ftyp = top.first { $0.type == "ftyp" }!, moov = top.first { $0.type == "moov" }!, mdat = top.first { $0.type == "mdat" }!
        change(moov)
        if wide { for stbl in moov.all("stbl") { stbl.kids = stbl.kids!.map { $0.type == "stco" ? Node("co64", Array($0.body[0..<8]) + (0..<num($0.body, 4)).flatMap { _ in n(0, 8) }) : $0 } } }
        let by = ftyp.bytes.count + moov.bytes.count + between.count - mdat.start
        let positions = parse(d).first { $0.type == "moov" }!.all("stbl").map { stbl in stbl.first("stco").map { s in (0..<num(s.body, 4)).map { num(s.body, 8 + 4 * $0) + by } } ?? [] }
        for (stbl, list) in zip(moov.all("stbl"), positions) {
            guard let table = stbl.first(wide ? "co64" : "stco") else { continue }
            table.body = Array(table.body[0..<8]) + list.flatMap { n($0, wide ? 8 : 4) }
        }
        return ftyp.bytes + moov.bytes + between + mdat.bytes
    }

    private enum Outcome { case refused(String), saved([String]) }
    /// Runs the real pipeline. A refusal must leave the file as it was and nothing beside it.
    private func edit(_ url: URL, title: String? = "A new title", chapters: [ChapterEdit]? = nil, line: UInt = #line) throws -> Outcome {
        let before = try read(url)
        do {
            let p = try MetadataWriter.prepare(url: url, changes: title.map { [("title", $0)] } ?? [], cover: .keep, chapters: chapters)
            try MetadataWriter.commit(p)
            return .saved(p.droppedTags)
        } catch {
            XCTAssertEqual(try read(url), before, "refused, but the original changed", line: line)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains(".reel-edit-") }, [], line: line)
            return .refused(error.localizedDescription)
        }
    }
    private let two = [ChapterEdit(start: 0.5, title: "A"), ChapterEdit(start: 2, title: "B")]

    // MARK: Positions the writer does not move (saved without a word on the checked code)

    /// Items stored by position in a file-level `meta` box (HEIF pictures inside an MP4). Only moov/meta and moov/udta/meta are looked at.
    func testItemsOfAFileLevelMetaBoxStillPointAtTheirData() throws {
        let item = Array("ITEM-ONE-DATA-0123456789".utf8)
        func meta(_ at: Int) -> [UInt8] {
            let iloc = Node("iloc", [0, 0, 0, 0, 0x44, 0, 0, 1] + n(1, 2) + n(0, 2) + n(1, 2) + n(at) + n(item.count))
            return Node("meta", n(0) + Node("hdlr", n(0, 8) + Array("pict".utf8) + n(0, 13)).bytes + Node("pitm", n(0) + n(1, 2)).bytes + iloc.bytes).bytes
        }
        let movie = movieFirst(try read(ffmpeg(clip, "base.mp4")))
        let url = try save(movie + meta(movie.count + meta(0).count + 8) + Node("mdat", item).bytes, "items.mp4")
        func target() throws -> [UInt8] {
            let d = try read(url), m = parse(d).first { $0.type == "meta" }!, i = parse(m.body, 4).first { $0.type == "iloc" }!
            let at = num(i.body, 14); return Array(d[at..<at + item.count])
        }
        XCTAssertEqual(try target(), item, "the test file is right")
        if case .saved = try edit(url) { XCTAssertEqual(try target(), item, "the item now points at other bytes") }
    }

    /// A segment index in front of the movie box counts from its own end, so it must grow with the movie box.
    func testASegmentIndexBeforeTheMovieBoxStillFindsTheFragments() throws {
        let d = try read(ffmpeg(clip + ["-movflags", "frag_keyframe+empty_moov+default_base_moof"], "frag.mp4")), top = parse(d), moov = top[1]
        let rest = Array(d[top[2].start...]), size = top[4].start - top[2].start
        func sidx(_ first: Int) -> Node { Node("sidx", n(0) + n(1) + n(12800) + n(0) + n(first) + n(0, 2) + n(1, 2) + n(size) + n(12800) + n(0x9000_0000)) }
        let url = try save(top[0].bytes + sidx(moov.bytes.count).bytes + moov.bytes + rest, "sidx.mp4")
        func target() throws -> String {
            let f = try read(url), s = parse(f).first { $0.type == "sidx" }!, at = s.start + 8 + s.body.count + num(s.body, 16)
            return String(decoding: f[at + 4..<at + 8], as: UTF8.self)
        }
        XCTAssertEqual(try target(), "moof")
        if case .saved = try edit(url) { XCTAssertEqual(try target(), "moof", "the index points into the movie box") }
    }

    /// A QuickTime movie whose sound is in another file: those positions count in the other file and must never move.
    func testPositionsInAnotherFileAreNotMoved() throws {
        let made = movieFirst(try read(ffmpeg(clip, "base.mov"))) { moov in
            let dinf = Node("dinf", Node("dref", self.n(0) + self.n(1) + Node("url ", self.n(0) + Array("file:///Volumes/Media/sound.mov\0".utf8)).bytes).bytes)
            let minf = moov.all("trak")[1].first("minf")!; minf.kids = minf.kids!.map { $0.type == "dinf" ? dinf : $0 }
        }
        let url = try save(made, "external.mov")
        func table() throws -> [UInt8] { try parse(read(url)).first { $0.type == "moov" }!.all("trak")[1].first("stco")!.body }
        let before = try table()
        if case .saved = try edit(url) { XCTAssertEqual(try table(), before, "positions in the other file were moved") }
    }

    /// The encryption data of a protected file lies inside the movie box (`senc`, found through `saio`): a chapter edit moves it.
    func testEncryptionDataIsStillFoundAfterAChapterEdit() throws {
        let url = try ffmpeg(clip + ["-movflags", "+faststart", "-encryption_scheme", "cenc-aes-ctr", "-encryption_key", "76a6c65c5ea762046bd749a2e632ccbb",
                                     "-encryption_kid", "a7e61c373e219033c21091fa607bf3b8"], "cenc.mp4")
        func pointsRight() throws -> [Bool] {
            let d = try read(url)
            return parse(d).first { $0.type == "moov" }!.all("stbl").compactMap { s in s.first("saio").map { num($0.body, 8) == s.first("senc")!.start + 16 } }
        }
        XCTAssertEqual(try pointsRight(), [true, true])
        if case .saved = try edit(url, title: nil, chapters: two) { XCTAssertEqual(try pointsRight(), [true, true], "saio points beside the data") }
    }

    /// A fragment index with 32-bit positions whose last fragment lies just under 4 GB: moving it past 4 GB wraps the position to a small number.
    /// Only the plan is made (no 4 GB copy). tool/bigcases.py makes the same file as tfra4g.mp4 for a run through the whole pipeline.
    func testAFragmentIndexWith32BitPositionsDoesNotWrap() throws {
        let d = try read(ffmpeg(clip + ["-movflags", "frag_keyframe+empty_moov+default_base_moof"], "frag.mp4")), top = parse(d)
        let last = top.last { $0.type == "moof" }!, mfra = top.last!
        XCTAssertEqual(mfra.type, "mfra")
        let hole = (1 << 32) - 100 - last.start - 16, by = hole + 16
        for t in mfra.all("tfra") {
            let x = t.body, entry = 16 + 3, rows = (0..<num(x, 12)).map { Array(x[16 + $0 * entry..<16 + ($0 + 1) * entry]) }
            t.body = [0] + x[1..<16] + rows.flatMap { r in n(num(r, 0, 8)) + n(num(r, 8, 8) + (num(r, 8, 8) >= last.start ? by : 0)) + r[16...] }
        }
        let url = folder.appendingPathComponent("near4g.mp4")
        FileManager.default.createFile(atPath: url.path, contents: Data(d[..<last.start]) + Data(n(1) + Array("free".utf8) + n(hole + 16, 8)))
        let h = try FileHandle(forWritingTo: url)
        try h.seek(toOffset: UInt64(last.start + by)); try h.write(contentsOf: Data(d[last.start..<mfra.start] + mfra.bytes)); try h.close()
        let source = try EditSource(url), edit = TagEdit(changes: [("title", String(repeating: "long title ", count: 100))], removeCover: false, newCover: nil, chapters: nil, duration: 4)
        guard let plan = try? MP4Editor.plan(source, edit: edit, quickTime: false) else { return }   // refusing is fine
        let new = try XCTUnwrap(plan.splices.last), grown = plan.splices[0].replacement.count - Int(plan.splices[0].length)
        let row = parse(new.replacement).first { $0.type == "tfra" }!.body
        XCTAssertEqual(num(row, 16 + 3 * 11 + 4), last.start + by + grown, "the last fragment's position wrapped around")
    }

    // MARK: Lost without a word

    /// Chapter lists in two languages (Apple's reader shows both): a chapter edit removes both and names nothing.
    func testAChapterListInAnotherLanguageIsNamedBeforeItIsDropped() throws {
        try Data(";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=2000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=2000\nEND=4000\ntitle=Two\n".utf8)
            .write(to: folder.appendingPathComponent("ch.txt"))
        let base = try ffmpeg(clip, "base.mp4")
        let d = try read(ffmpeg(["-i", base.path, "-i", "ch.txt", "-map", "0", "-map_metadata", "1", "-c", "copy"], "ch.mp4"))
        let top = parse(d), moov = top.first { $0.type == "moov" }!, mdat = top.first { $0.type == "mdat" }!, text = moov.all("trak").last!
        let french = parse(text.bytes)[0]
        french.first("tkhd")!.body.replaceSubrange(12..<16, with: n(4)); french.first("mdhd")!.body.replaceSubrange(20..<22, with: n(6 << 10 | 18 << 5 | 1, 2))
        moov.first("mvhd")!.body.replaceSubrange(96..<100, with: n(5))
        moov.all("chap").forEach { $0.body = n(3) + n(4) }
        moov.kids!.insert(french, at: moov.kids!.firstIndex { $0 === text }! + 1)
        XCTAssertLessThan(mdat.start, text.start, "the movie box comes last here, so nothing has to move")
        let url = try save(Array(d[..<moov.start]) + moov.bytes, "languages.mp4")
        if case .saved(let losses) = try edit(url, title: nil, chapters: two) { XCTAssertFalse(losses.isEmpty, "the French list went without a question") }
    }

    /// Chapter pictures: the report says they are named in the Save Anyway question. The edit is always refused instead.
    func testChapterPicturesDoNotStopEveryChapterEdit() throws {
        try Data(";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=2000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=2000\nEND=4000\ntitle=Two\n".utf8)
            .write(to: folder.appendingPathComponent("ch.txt"))
        let base = try ffmpeg(clip, "base.mp4")
        let d = try read(ffmpeg(["-i", base.path, "-f", "lavfi", "-i", "testsrc=size=64x36:rate=1:duration=4", "-i", "ch.txt", "-map", "0:v", "-map", "0:a", "-map", "1:v", "-map_metadata", "2",
                                 "-c:v:0", "copy", "-c:a", "copy", "-c:v:1", "mjpeg", "-pix_fmt:v:1", "yuvj420p"], "pics.mp4"))
        let moov = parse(d).first { $0.type == "moov" }!, picture = moov.all("trak")[2]
        picture.kids!.removeAll { $0.type == "tref" }
        moov.all("chap").forEach { $0.body = Array($0.body[0..<4]) + n(3) }
        let url = try save(Array(d[..<moov.start]) + moov.bytes, "pictures.mp4")
        XCTAssertEqual(MetadataWriter.pictures(url).count, 1, "FFmpeg sees the chapter picture")
        switch try edit(url, title: nil, chapters: two) {
        case .refused(let why): XCTFail("a chapter list with pictures can never be edited: \(why)")
        // Changed by the lane from the check's `losses.contains("chapter pictures")`: the check's own cure keeps the picture track named
        // by the new chapter list, so nothing is lost and there is nothing to ask. Asked for instead: the pictures are still there and named.
        case .saved(let losses):
            XCTAssertEqual(losses, [])
            XCTAssertEqual(MetadataWriter.pictures(url).count, 1, "the chapter pictures are still there")
            let tracks = parse(try read(url)).first { $0.type == "moov" }!.all("trak")
            XCTAssertEqual(tracks.count, 4, "picture, sound, chapter pictures and chapter titles")
            let named = tracks[0].all("chap").first.map { chap in Array(stride(from: 0, to: chap.body.count, by: 4)).map { self.num(chap.body, $0) } } ?? []
            XCTAssertTrue(named.contains(3), "the picture track is still named: \(named)")
        }
    }

    /// Padding after the movie box that is not empty: some recorders keep data there.
    func testPaddingThatHoldsSomethingIsNotErased() throws {
        let data = Array("GPS 51.5,-0.12;".utf8)
        let url = try save(movieFirst(read(ffmpeg(clip, "base.mp4")), between: Node("free", data).bytes), "padding.mp4")
        if case .saved(let losses) = try edit(url) { XCTAssertTrue(try Data(contentsOf: url).range(of: Data(data)) != nil || !losses.isEmpty, "the data after the movie box is gone") }
    }

    /// Fragmented file: the fragment index is found from the end of the file (its last four bytes are its size). Chapter titles go after it.
    func testTheFragmentIndexStaysAtTheEndAfterAChapterEdit() throws {
        let url = try ffmpeg(clip + ["-movflags", "frag_keyframe+empty_moov+default_base_moof"], "frag.mp4")
        func found() throws -> Bool { let d = try read(url), size = num(d, d.count - 4); return size > 16 && size < d.count && Array(d[d.count - size + 4..<d.count - size + 8]) == Array("mfra".utf8) }
        XCTAssertTrue(try found())
        if case .saved = try edit(url, title: nil, chapters: two) { XCTAssertTrue(try found(), "the index can no longer be found from the end") }
    }

    // MARK: Damaged files

    /// A sound track that reads well beside a picture track whose index has one wrong size: the sound's positions move, the picture's do not,
    /// so a repair tool finds the picture in the wrong place afterwards.
    func testADamagedIndexIsRefused() throws {
        var d = movieFirst(try read(ffmpeg(clip, "base.mp4")))
        let stco = try XCTUnwrap(Data(d).range(of: Data("stco".utf8))).lowerBound
        d.replaceSubrange(stco - 4..<stco, with: n(7))
        if case .saved = try edit(save(d, "damaged.mp4")) { XCTFail("a file with a damaged index was edited") }
    }

    /// One wrong size field at the start of the movie box: FFmpeg finds no track at all, and the edit is made anyway (it also drops eight bytes).
    func testAFileInWhichNoTrackIsFoundIsRefused() throws {
        var d = movieFirst(try read(ffmpeg(clip, "base.mp4")))
        let mvhd = try XCTUnwrap(Data(d).range(of: Data("mvhd".utf8))).lowerBound
        d.replaceSubrange(mvhd - 4..<mvhd, with: n(1))
        if case .saved = try edit(save(d, "notrack.mp4")) { XCTFail("a file without a readable track was edited") }
    }

    func testAPositionPastEveryFileIsRefusedNotACrash() throws {
        var d = movieFirst(try read(ffmpeg(clip, "base.mp4")), wide: true)
        let table = parse(d).first { $0.type == "moov" }!.all("co64")[1]
        let at = table.start + 8 + table.body.count - 8
        d.replaceSubrange(at..<at + 8, with: [0x80, 0, 0, 0, 0, 0, 0, 5])
        _ = try edit(save(d, "co64.mp4"))
    }

    func testAFragmentBasePastEveryFileIsRefusedNotACrash() throws {
        var d = try read(ffmpeg(clip + ["-movflags", "frag_keyframe+empty_moov"], "frag.mp4"))
        let tfhd = try XCTUnwrap(Data(d).range(of: Data("tfhd".utf8), options: .backwards)).lowerBound
        d.replaceSubrange(tfhd + 12..<tfhd + 20, with: [0x80, 0, 0, 0, 0, 0, 0, 5])
        _ = try edit(save(d, "tfhd.mp4"))
    }

    private func numbered(_ id: Int) throws -> URL {
        try save(movieFirst(read(ffmpeg(clip, "base.mp4"))) { moov in
            moov.all("tkhd")[1].body.replaceSubrange(12..<16, with: self.n(id)); moov.first("mvhd")!.body.replaceSubrange(96..<100, with: self.n(id))
        }, "numbered.mp4")
    }
    func testTheHighestTrackNumberIsRefusedNotACrash() throws { _ = try edit(numbered(0xFFFF_FFFF), title: nil, chapters: two) }
    func testTheHighestTrackNumberButOneIsRefusedNotACrash() throws { _ = try edit(numbered(0xFFFF_FFFE), title: nil, chapters: two) }
}
