import XCTest
@testable import Reel

final class AdvO1MatroskaTests: AdvO1Case {
    /// The index in front of the clusters (mkclean, "optimized for streaming", ffmpeg -cues_to_front): when the header grows, the clusters
    /// move and every position in that index must move with them.
    func testIndexBeforeThePictureStaysRightWhenTheTitleGrows() throws {
        for (name, extra) in [("front.mkv", ["-cues_to_front", "1"]), ("back.mkv", [])] {
            for length in [60, 300, 5000] {
                let url = try ffmpeg(h264 + ["-metadata", "ARTIST=Someone"] + extra, to: "\(length)-\(name)")
                let before = try MKV(url)
                XCTAssertGreaterThan(before.wrongCues().all, 0)
                XCTAssertEqual(before.wrongCues().wrong, 0)
                let sound = try packets(url)
                let outcome = edit(url, [("title", String(repeating: "t", count: length))])
                let after = try MKV(url)
                let cues = after.wrongCues()
                print("ADV cues \(name) title \(length): \(outcome), wrong \(cues.wrong) of \(cues.all)")
                XCTAssertTrue(outcome.isSaved, "\(outcome)")
                XCTAssertEqual(cues.wrong, 0, "\(name), title of \(length): \(cues.wrong) of \(cues.all) index entries no longer point to a cluster (seeking is broken)")
                XCTAssertEqual(after.wrongSeeks(), [], name)
                XCTAssertEqual(try packets(url), sound)
            }
        }
    }

    /// The same file as an optimizer leaves it: the index in front, no filler and no tags, so an ordinary title is already too long.
    func testAnOrdinaryTitleInAnOptimizedFileWithoutSpareRoom() throws {
        let source = try ffmpeg(h264 + ["-cues_to_front", "1"], to: "source.mkv")
        let file = try MKV(source)
        let gone = file.parts.filter { [0xEC, 0x1254_C367, 0x114D_9B74].contains($0.id) }.reduce(0) { $0 + $1.end - $1.at }
        var body: [UInt8] = []
        for part in file.parts where ![0xEC, 0x1254_C367, 0x114D_9B74].contains(part.id) {
            var bytes = Array(file.data[part.at..<part.end])
            if part.id == 0x1C53_BB6B {
                for point in file.kids(part) where point.id == 0xBB { for track in file.kids(point) where track.id == 0xB7 { for f in file.kids(track) where f.id == 0xF1 {
                    let value = Int(file.number(f)) - gone
                    bytes.replaceSubrange(f.body.lowerBound - part.at..<f.body.upperBound - part.at, with: Self.num(value, f.body.count))
                } } }
                bytes = bytes.starts(with: [0x1C, 0x53, 0xBB, 0x6B]) ? bytes : []
            }
            body += bytes
        }
        let url = try write(Array(file.data[..<file.segment.at]) + Self.el([0x18, 0x53, 0x80, 0x67], body), "tight.mkv")
        XCTAssertEqual(try MKV(url).wrongCues().wrong, 0)
        XCTAssertGreaterThan(try MKV(url).wrongCues().all, 0)
        func landing() throws -> String {
            String(decoding: try run("/opt/homebrew/bin/ffprobe", ["-v", "error", "-select_streams", "v", "-read_intervals", "4%+#1", "-show_entries", "packet=pts_time,flags", "-of", "csv", url.path]), as: UTF8.self)
        }
        let before = try landing()
        let outcome = edit(url, [("title", "An Ordinary Title")])
        let cues = try MKV(url).wrongCues()
        print("ADV tight: \(outcome), wrong \(cues), a jump to 4 s lands at \(try landing().trimmingCharacters(in: .newlines)) instead of \(before.trimmingCharacters(in: .newlines))")
        XCTAssertEqual(cues.wrong, 0, "\(cues.wrong) of \(cues.all) index entries are wrong")
        XCTAssertEqual(try landing(), before)
    }

    /// What a jump in the file does after such an edit, with FFmpeg's own index use.
    func testSeekingAfterAnEditOfAnOptimizedFile() throws {
        let url = try ffmpeg(h264 + ["-cues_to_front", "1"], to: "seek.mkv")
        func landing() throws -> String {
            String(decoding: try run("/opt/homebrew/bin/ffprobe", ["-v", "error", "-select_streams", "v", "-read_intervals", "4%+#1", "-show_entries", "packet=pts_time,flags", "-of", "csv", url.path]), as: UTF8.self)
        }
        let before = try landing()
        let outcome = edit(url, [("title", String(repeating: "t", count: 5000))])
        XCTAssertEqual(try landing(), before, "\(outcome)")
    }

    /// TV libraries: the series, season and episode are told apart only by TargetTypeValue (70, 60, 50); no track or chapter number is named.
    func testSeriesAndSeasonTagsStayWhenTheTitleChanges() throws {
        for spelled in [false, true] {
            let url = try ffmpeg(h264, to: "tv\(spelled).mkv")
            func level(_ value: Int, _ name: String) -> [UInt8] { Self.el([0x68, 0xCA], Self.num(value)) + (spelled ? Self.el([0x63, 0xCA], Self.text(name)) : []) }
            let tags = (Self.tag(level(70, "COLLECTION"), [("TITLE", "The Series"), ("ARTIST", "Studio")]) + Self.tag(level(60, "SEASON"), [("TITLE", "Season Name"), ("PART_NUMBER", "3")])
                                   + Self.tag(level(50, "EPISODE"), [("TITLE", "Old Episode"), ("PART_NUMBER", "7")]))
            try appendNamed([0x12, 0x54, 0xC3, 0x67], tags, to: url)
            print("ADV tv shown: \(MediaDetails.load(url)?.containerTags.map { "\($0.label)=\($0.value)" } ?? [])")
            let before = try MKV(url).tagList()
            let outcome = edit(url, [("title", "New Episode")], anyway: true)
            let after = try MKV(url).tagList()
            print("ADV tv spelled=\(spelled): \(outcome)\n before \(before)\n after \(after)")
            for row in before where !row.contains("Old Episode") { XCTAssertTrue(after.contains(row), "TargetType text \(spelled): lost \(row); outcome \(outcome)") }
            let track = edit(url, [("track", "8")], anyway: true)
            XCTAssertTrue(try MKV(url).tagList().contains { $0.contains("PART_NUMBER=3") }, "the season number went with a new episode number (\(track))")
        }
    }

    /// Titles in several languages.
    func testATitleInAnotherLanguageIsNamedOrKept() throws {
        let url = try ffmpeg(h264, to: "lang.mkv")
        func simple(_ name: String, _ value: String, _ language: String) -> [UInt8] { Self.el([0x67, 0xC8], Self.el([0x45, 0xA3], Self.text(name)) + Self.el([0x44, 0x7A], Self.text(language)) + Self.el([0x44, 0x87], Self.text(value))) }
        try appendNamed([0x12, 0x54, 0xC3, 0x67], Self.el([0x73, 0x73], Self.el([0x63, 0xC0], []) + simple("TITLE", "Der Titel", "ger") + simple("TITLE", "The Title", "eng")), to: url)
        let outcome = edit(url, [("title", "New")])
        print("ADV languages: \(outcome) \(try MKV(url).tagList())")
        if outcome.isSaved { XCTAssertTrue(try MKV(url).tagList().contains { $0.contains("Der Titel") }, "the German title went without a word") }
    }

    /// The picture shown as the cover is an attached image that is not named cover, poster or folder.
    func testACoverWithAnotherNameCanBeRemovedAndReplaced() throws {
        let jpg = try ffmpeg(["-f", "lavfi", "-i", "color=red:size=64x64", "-frames:v", "1"], to: "art.jpg")
        let png = try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=blue:size=64x64", "-frames:v", "1"], to: "new.png"))
        let base = try ffmpeg(h264, to: "base.mkv")
        for (name, cover) in [("remove", MetadataEdits.Cover.remove), ("replace", .replace(png))] {
            let url = try ffmpeg(["-i", base.path, "-c", "copy", "-attach", jpg.path, "-metadata:s:t:0", "mimetype=image/jpeg", "-metadata:s:t:0", "filename=art.jpg"], to: "\(name).mkv")
            XCTAssertNotNil(MediaDetails.load(url)?.coverArt)
            let outcome = edit(url, [], cover: cover)
            let shown = MediaDetails.load(url)?.coverArt
            print("ADV other cover name \(name): \(outcome), shown \(shown?.count ?? 0)")
            XCTAssertTrue(outcome.isSaved, "\(name): \(outcome)")
            if case .replace(let new) = cover { XCTAssertEqual(shown, new, "the sheet still shows the old picture after Replace") }
        }
    }

    /// A live recording: the segment and the clusters have no size.
    func testAStreamedFileWithOpenSizes() throws {
        for extra in [["-live", "1"], ["-live", "1", "-cluster_time_limit", "1000"]] {
            let url = try ffmpeg(h264 + ["-metadata", "ARTIST=Someone"] + extra, to: "live\(extra.count).mkv")
            let sound = try packets(url)
            for title in ["short", String(repeating: "long ", count: 2000), "short again"] {
                let outcome = edit(url, [("title", title), ("comment", title)])
                XCTAssertTrue(outcome.isSaved, "\(outcome)")
                XCTAssertEqual(try packets(url), sound)
                XCTAssertEqual(try MKV(url).wrongSeeks(), [])
            }
        }
    }

    /// Tags behind the index, then something behind the tags; edited many times, grown and shrunk, with a cover and chapters in between.
    func testManyEditsInARowKeepEveryPositionRight() throws {
        let font = try write([UInt8](repeating: 7, count: 9000), "f.ttf")
        let png = try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=blue:size=640x640", "-frames:v", "1"], to: "c.png"))
        let base = try ffmpeg(h264, to: "base.mkv")
        for front in [[], ["-cues_to_front", "1"]] {
            let url = try ffmpeg(["-i", base.path, "-c", "copy", "-attach", font.path, "-metadata:s:t:0", "mimetype=font/ttf", "-metadata", "DIRECTOR=Keep"] + front, to: "many\(front.count).mkv")
            try append(Self.el([0x12, 0x54, 0xC3, 0x67], Self.tag([], [("CUSTOM", "Keep too")])) + Self.el([0xEC], [UInt8](repeating: 0, count: 50)), to: url)
            // Picture and sound only: a new cover comes as one packet of its own.
            func content() throws -> [String] { try packets(url).filter { $0.contains("stream_index=0|") || $0.contains("stream_index=1|") } }
            let sound = try content()
            var seed: UInt64 = 42
            func random(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
            for step in 0..<14 {
                let text = String(repeating: "x", count: [1, 40, 700, 9000][random(4)])
                let outcome: Outcome = switch random(4) {
                case 0: edit(url, [("title", text)])
                case 1: edit(url, [("comment", text)])
                case 2: edit(url, [], cover: random(2) == 0 ? .replace(png) : .remove)
                default: edit(url, [], chapters: random(3) == 0 ? [] : [ChapterEdit(start: 0, title: text.prefix(100) + "a"), ChapterEdit(start: 2, title: "b")])
                }
                let file = try MKV(url)
                XCTAssertTrue(outcome.isSaved, "step \(step): \(outcome)")
                XCTAssertEqual(file.wrongCues().wrong, 0, "step \(step), index in front: \(!front.isEmpty)")
                XCTAssertEqual(file.wrongSeeks(), [], "step \(step)")
                XCTAssertTrue(file.tagList().contains { $0.contains("DIRECTOR=Keep") } && file.tagList().contains { $0.contains("CUSTOM=Keep too") }, "step \(step)")
            }
            XCTAssertEqual(try content(), sound)
        }
    }

    /// Every fixture of the project in a format of this part: a title edit, a long one and a short one.
    func testEveryFixtureTakesATitle() throws {
        let fixtures = root.appendingPathComponent("Fixtures")
        for name in try FileManager.default.contentsOfDirectory(atPath: fixtures.path).sorted() where ["mkv", "avi", "flac", "mp3", "wav", "opus", "ogg"].contains((name as NSString).pathExtension) {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixtures.appendingPathComponent(name), to: url)
            let before = try packets(url), wrongBefore = name.hasSuffix("mkv") ? try MKV(url).wrongCues().wrong : 0   // two fixtures have an index that was patched by hand
            for title in ["Short", String(repeating: "A long title ", count: 100)] {
                let outcome = edit(url, [("title", title)])
                if !outcome.isSaved { print("ADV fixture \(name): \(outcome)") }
                XCTAssertTrue(outcome.isSaved, "\(name): \(outcome)")
                XCTAssertEqual(try packets(url), before, name)
                if name.hasSuffix("mkv") { let file = try MKV(url); XCTAssertLessThanOrEqual(file.wrongCues().wrong, wrongBefore, "\(name) \(title.count)"); XCTAssertEqual(file.wrongSeeks(), [], name) }
            }
        }
    }

    /// A second seek index behind the clusters that names elements in front of them (written by some muxers).
    func testASecondSeekIndexBehindThePictureStaysRight() throws {
        let url = try ffmpeg(h264 + ["-metadata", "ARTIST=Someone"], to: "second.mkv")
        let file = try MKV(url)
        func position(_ n: Node) -> Int { n.at - file.segment.body.lowerBound }
        var entries: [UInt8] = []
        for id: UInt64 in [0x1549_A966, 0x1654_AE6B, 0x1254_C367] {
            let n = try XCTUnwrap(file.all(id).first)
            entries += Self.el([0x4D, 0xBB], Self.el([0x53, 0xAB], Self.num(Int(id), 4)) + Self.el([0x53, 0xAC], Self.num(position(n), 8)))
        }
        for n in file.all(0x1F43_B675) { entries += Self.el([0x4D, 0xBB], Self.el([0x53, 0xAB], [0x1F, 0x43, 0xB6, 0x75]) + Self.el([0x53, 0xAC], Self.num(position(n), 8))) }
        try append(Self.el([0x11, 0x4D, 0x9B, 0x74], entries), to: url)
        XCTAssertEqual(try MKV(url).wrongSeeks(), [])
        for length in [10, 5000] {
            let outcome = edit(url, [("title", String(repeating: "t", count: length)), ("comment", "new")])
            print("ADV second seek \(length): \(outcome) wrong \(try MKV(url).wrongSeeks())")
            XCTAssertEqual(try MKV(url).wrongSeeks(), [], "title of \(length): \(outcome)")
        }
    }

    /// A chapter whose name alone changes: what hangs on the edition is kept or named.
    func testEditionNameAndLanguageOnAChapterEdit() throws {
        let url = try ffmpeg(h264, to: "edition.mkv")
        let atom = Self.el([0xB6], Self.el([0x73, 0xC4], [5]) + Self.el([0x91], [0]) + Self.el([0x80], Self.el([0x85], Self.text("Anfang")) + Self.el([0x43, 0x7C], Self.text("ger"))))
        let display = Self.el([0x45, 0x20], Self.el([0x45, 0x21], Self.text("Director's Cut")))
        try append(Self.el([0x10, 0x43, 0xA7, 0x70], Self.el([0x45, 0xB9], Self.el([0x45, 0xBC], [9]) + display + atom)), to: url)
        let outcome = edit(url, [], chapters: [ChapterEdit(start: 0, title: "Start")])
        print("ADV edition: \(outcome) name kept \(try contains(url, Self.text("Director's Cut"))) language kept \(try contains(url, Self.text("ger")))")
        if outcome.isSaved { XCTAssertTrue(try contains(url, Self.text("Director's Cut")), "the edition's name went without a word") }
    }
}
