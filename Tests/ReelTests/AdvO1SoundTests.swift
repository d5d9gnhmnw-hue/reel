import XCTest
@testable import Reel

final class AdvO1SoundTests: AdvO1Case {
    private func v1(title: String, artist: String, album: String) -> [UInt8] {
        func pad(_ s: String, _ n: Int) -> [UInt8] { Array((Self.text(s) + [UInt8](repeating: 0, count: n)).prefix(n)) }
        return Self.text("TAG") + pad(title, 30) + pad(artist, 30) + pad(album, 30) + pad("1999", 4) + pad("A comment", 28) + [0, 5] + [17]
    }

    /// An old MP3 with only the block at its end: after a title edit the artist and the album must still be shown.
    func testAnMP3WithOnlyAnOldTagKeepsItsOtherFields() throws {
        let url = try write(try plainMP3() + v1(title: "Old", artist: "The Artist", album: "The Album"), "v1.mp3")
        let before = MediaDetails.load(url)?.containerTags.map { "\($0.label)=\($0.value)" } ?? []
        let outcome = edit(url, [("title", "New")], anyway: true)
        let after = MediaDetails.load(url)?.containerTags.map { "\($0.label)=\($0.value)" } ?? []
        print("ADV id3v1 only: \(outcome)\n before \(before)\n after \(after)")
        XCTAssertTrue(outcome.isSaved, "\(outcome)")
        XCTAssertEqual(MediaDetails.load(url)?.tag("artist"), "The Artist")
        XCTAssertEqual(MediaDetails.load(url)?.tag("album"), "The Album")
    }

    /// iTunes wrote ID3v2.4 tags with plain frame sizes (as in 2.3) for years. Its CD table frame (MCDI, 804 bytes, many zeros) is where a
    /// reader that trusts the size goes wrong. Nothing may go without a word.
    func testAnITunesTagWithPlainFrameSizesIsNotCutShort() throws {
        var toc = Self.num(802, 2) + [1, 20]
        for i in 0..<100 { toc += [0, 0x10, UInt8(i + 1), 0] + Self.num(i * 15000, 4) }
        let mcdi = Self.frame("MCDI", toc)
        let rating = Self.frame("POPM", Self.text("a@b") + [0, 196, 0, 0, 0, 1]), play = Self.frame("PCNT", [0, 0, 0, 9])
        let relative = Self.frame("RVA2", Self.text("track") + [0, 1, 0xFE, 0, 0])
        for order in 0..<2 {
            let body = Self.frame("TIT2", [3] + Self.text("Old")) + Self.frame("TPE1", [3] + Self.text("Artist")) + (order == 0 ? mcdi + rating + play + relative : rating + mcdi + play + relative)
            let url = try write(Self.id3(4, body + [UInt8](repeating: 0, count: 200)) + (try plainMP3("p\(order).mp3")), "itunes\(order).mp3")
            let outcome = edit(url, [("title", "New")])
            print("ADV itunes sizes \(order): \(outcome) toc \(try contains(url, toc)) rating \(try contains(url, rating)) count \(try contains(url, play)) relative \(try contains(url, relative))")
            for (name, bytes) in [("CD table", toc), ("rating", rating), ("play count", play), ("volume", relative)] { XCTAssertTrue(try contains(url, bytes), "\(name) lost, outcome \(outcome)") }
        }
    }

    /// The same with a long text frame before the others (visible to FFmpeg this time).
    func testAnITunesTagWithALongTextFrame() throws {
        let words = Self.text("eng") + [0xFF, 0xFE, 0, 0, 0xFF, 0xFE] + "Words of the song, again and again. ".utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] } + String(repeating: "la ", count: 90).utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }
        let body = Self.frame("TIT2", [3] + Self.text("Old")) + Self.frame("USLT", [1] + words) + Self.frame("TPE1", [3] + Self.text("Artist")) + Self.frame("POPM", Self.text("a@b") + [0, 196])
        let url = try write(Self.id3(4, body) + (try plainMP3()), "words.mp3")
        let original = try Data(contentsOf: url)
        print("ADV long text shown: \(MediaDetails.load(url)?.containerTags.map(\.label) ?? [])")
        let outcome = edit(url, [("title", "New")])
        print("ADV long text: \(outcome)")
        if outcome.isSaved { XCTAssertTrue(try contains(url, words)); XCTAssertTrue(try contains(url, Self.text("a@b"))) } else { XCTAssertEqual(try Data(contentsOf: url), original) }
    }

    /// Anything behind the first zero byte that is not padding, and an extended header that is announced but not there, must stop the edit.
    func testATagThatCannotBeReadToItsEndIsRefused() throws {
        let sound = try plainMP3()
        let keep = Self.frame("POPM", Self.text("a@b") + [0, 196])
        let hidden = Self.frame("TIT2", [3] + Self.text("Old")) + [0, 0, 0] + keep
        let noExtended = Self.frame("TIT2", [3] + Self.text("Old")) + Self.frame("TPE1", [3] + Self.text("Artist")) + keep
        for (name, bytes) in [("zeros.mp3", Self.id3(3, hidden)), ("ext3.mp3", Self.id3(3, flags: 0x40, noExtended)), ("ext4.mp3", Self.id3(4, flags: 0x40, noExtended))] {
            let url = try write(bytes + sound, name)
            let outcome = edit(url, [("title", "New")])
            print("ADV unread \(name): \(outcome), kept \(try contains(url, keep))")
            XCTAssertTrue(try contains(url, keep), "\(name): frames went without a word (\(outcome))")
        }
    }

    /// Both a comment and a description, as yt-dlp writes them into Opus and FLAC. FFmpeg shows them joined as one comment; the edit replaces
    /// both with what was typed. Printed, not asserted: the person saw both texts.
    func testACommentAndADescriptionInVorbisComments() throws {
        for (codec, name) in [("libopus", "d.opus"), ("flac", "d.flac")] {
            let url = try ffmpeg(tone + ["-c:a", codec, "-metadata", "COMMENT=https://example.invalid/watch", "-metadata", "description=The long description of the video"], to: "two-" + name)
            let shown = MediaDetails.load(url)?.tag("comment") ?? ""
            let outcome = edit(url, [("comment", "Mine")])
            print("ADV description \(name): shown \(shown); \(outcome); description kept \(try contains(url, Self.text("The long description")))")
        }
    }

    /// The same old MP3 in a batch, and one with two ID3v2 tags in a row (some programs add a second one).
    func testOldTagInABatchAndTwoTagsInARow() throws {
        let sound = try plainMP3()
        let old = try write(sound + v1(title: "Old", artist: "The Artist", album: "The Album"), "batch-v1.mp3")
        var request = BatchEditing.Request()
        request.changes = [("title", "New")]
        print("ADV id3v1 only in a batch: \(BatchEditing.run(urls: [old], request: request).map(\.outcome))")
        let first = Self.id3(3, Self.frame("TIT2", [0] + Self.text("Old"))), second = Self.id3(3, Self.frame("TPE1", [0] + Self.text("Artist")) + Self.frame("POPM", Self.text("a@b") + [0, 196]))
        let url = try write(first + second + sound, "two.mp3")
        let outcome = edit(url, [("title", "New")])
        print("ADV two tags: \(outcome)")
        XCTAssertTrue(try contains(url, second))
    }

    // MARK: WAV and AVI

    private func wave(_ chunks: [(String, [UInt8])], pad: Bool = true) -> [UInt8] {
        var body = Self.text("WAVE")
        for (id, data) in chunks { body += Self.text(id) + Self.num(data.count, 4).reversed() + data + (pad && data.count & 1 == 1 ? [0] : []) }
        return Self.text("RIFF") + Self.num(body.count, 4).reversed() + body
    }
    private var format: [UInt8] { [1, 0, 1, 0, 0x80, 0xBB, 0, 0, 0, 0x77, 1, 0, 2, 0, 16, 0] }
    private func sound(_ frames: Int = 96000) -> [UInt8] { (0..<frames).flatMap { i in [UInt8(i & 255), UInt8((i >> 8) & 31)] } }

    /// Many programs write the text entries of a WAV without the filler byte after an odd length. FFmpeg reads those; so must the writer.
    func testWaveTextsWithoutFillerBytesStay() throws {
        func entry(_ id: String, _ text: String) -> [UInt8] { Self.text(id) + Self.num(text.utf8.count, 4).reversed() + Self.text(text) }
        let info = Self.text("INFO") + entry("INAM", "Odd") + entry("IART", "The Artist") + entry("IGNR", "Rock") + entry("ICOP", "Mine")
        let url = try write(wave([("fmt ", format), ("LIST", info), ("data", sound())]), "odd.wav")
        print("ADV wave shown \(MediaDetails.load(url)?.containerTags.map { "\($0.label)=\($0.value)" } ?? [])")
        let outcome = edit(url, [("title", "New")])
        print("ADV wave odd entries: \(outcome)")
        XCTAssertTrue(outcome.isSaved, "a good file: \(outcome)")
        XCTAssertTrue(try contains(url, Self.text("The Artist")) && contains(url, Self.text("Rock")))
    }

    /// A WAV that carries an ID3 chunk as well (Mp3tag, iTunes, recorders).
    func testAWaveWithAnID3ChunkCanBeEdited() throws {
        for id in ["id3 ", "ID3 "] {
            let tag = Self.id3(3, Self.frame("TIT2", [0] + Self.text("Old")) + Self.frame("TPE1", [0] + Self.text("Artist")))
            let url = try write(wave([("fmt ", format), ("data", sound()), (id, tag)]), "id3-\(id.first!).wav")
            let original = try Data(contentsOf: url)
            let outcome = edit(url, [("title", "New")])
            print("ADV wave with \(id): \(outcome)")
            if !outcome.isSaved { XCTAssertEqual(try Data(contentsOf: url), original) } else { XCTAssertTrue(try contains(url, tag)) }
        }
    }

    func testRF64AndOddLengths() throws {
        let rf64 = try ffmpeg(tone + ["-c:a", "pcm_s24le", "-ac", "1", "-rf64", "always", "-metadata", "artist=Someone"], to: "a.wav")
        let before = try packets(rf64)
        for title in ["New", "Longer title here", ""] {
            let outcome = edit(rf64, [("title", title)])
            XCTAssertTrue(outcome.isSaved, "\(outcome)")
            let d = [UInt8](try Data(contentsOf: rf64))
            let size = d[20..<28].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            XCTAssertEqual(size, UInt64(d.count - 8), "the 64-bit length of the file")
        }
        XCTAssertEqual(try packets(rf64), before)
        // An odd number of sound bytes, with and without the filler byte at the end of the file.
        for (name, data) in [("odd1.wav", wave([("fmt ", [1, 0, 1, 0, 0x80, 0xBB, 0, 0, 0x80, 0xBB, 0, 0, 1, 0, 8, 0]), ("data", [UInt8](repeating: 0x81, count: 96001))])),
                             ("odd2.wav", wave([("fmt ", [1, 0, 1, 0, 0x80, 0xBB, 0, 0, 0x80, 0xBB, 0, 0, 1, 0, 8, 0]), ("data", [UInt8](repeating: 0x81, count: 96001))], pad: false))] {
            let url = try write(data, name)
            let before = try packets(url)
            let outcome = edit(url, [("title", "New")])
            XCTAssertTrue(outcome.isSaved, "\(name) \(outcome)")
            XCTAssertEqual(try packets(url), before, name)
            XCTAssertEqual(MediaDetails.load(url)?.tag("title"), "New")
            let d = [UInt8](try Data(contentsOf: url))
            XCTAssertEqual(Int(d[4]) | Int(d[5]) << 8 | Int(d[6]) << 16, d.count - 8, name)
        }
    }

    /// AVI: a title that does not fit, both kinds of index, and an information list behind the picture data.
    func testAVIIndexStaysRight() throws {
        for extra in [[], ["-reserve_index_space", "0"]] as [[String]] {
            let url = try ffmpeg(picture + tone + ["-c:v", "mpeg4", "-vtag", "XVID", "-g", "10", "-c:a", "libmp3lame", "-metadata", "title=Old", "-metadata", "artist=Someone"] + extra, to: "a\(extra.count).avi")
            let before = try packets(url)
            func index() throws -> (wrong: Int, all: Int) {
                let d = [UInt8](try Data(contentsOf: url)), data = Data(d)
                guard let idx = data.range(of: Data("idx1".utf8), options: .backwards), let movi = data.range(of: Data("movi".utf8)) else { return (0, 0) }
                func le(_ at: Int) -> Int { Int(d[at]) | Int(d[at + 1]) << 8 | Int(d[at + 2]) << 16 | Int(d[at + 3]) << 24 }
                var wrong = 0, count = 0
                for at in stride(from: idx.upperBound + 4, to: min(d.count - 15, idx.upperBound + 4 + le(idx.upperBound)), by: 16) {
                    count += 1
                    let relative = movi.lowerBound + le(at + 8), absolute = le(at + 8)
                    func ok(_ p: Int) -> Bool { p + 4 <= d.count && Array(d[p..<p + 4]) == Array(d[at..<at + 4]) }
                    if !ok(relative), !ok(absolute) { wrong += 1 }
                }
                return (wrong, count)
            }
            XCTAssertEqual(try index().wrong, 0)
            for length in [5, 200, 5000, 3] {
                let outcome = edit(url, [("title", String(repeating: "t", count: length))])
                let state = try index()
                print("ADV avi \(extra.count) title \(length): \(outcome), wrong \(state)")
                XCTAssertEqual(state.wrong, 0)
                XCTAssertEqual(try packets(url), before)
            }
        }
    }

    /// An AVI whose index counts from the start of the file: the picture data must not move.
    func testAnAVIIndexThatCountsFromTheFileStartStaysRight() throws {
        let made = try ffmpeg(picture + tone + ["-c:v", "mpeg4", "-vtag", "XVID", "-g", "10", "-c:a", "libmp3lame", "-metadata", "title=Old"], to: "abs.avi")
        var d = [UInt8](try Data(contentsOf: made))
        let data = Data(d), idx = try XCTUnwrap(data.range(of: Data("idx1".utf8), options: .backwards)), movi = try XCTUnwrap(data.range(of: Data("movi".utf8)))
        func le(_ at: Int) -> Int { Int(d[at]) | Int(d[at + 1]) << 8 | Int(d[at + 2]) << 16 | Int(d[at + 3]) << 24 }
        for at in stride(from: idx.upperBound + 4, to: idx.upperBound + 4 + le(idx.upperBound), by: 16) { d.replaceSubrange(at + 8..<at + 12, with: Self.num(le(at + 8) + movi.lowerBound, 4).reversed()) }
        try Data(d).write(to: made)
        for length in [5, 200, 20000] {
            let outcome = edit(made, [("title", String(repeating: "t", count: length))])
            d = [UInt8](try Data(contentsOf: made))
            let at = try XCTUnwrap(Data(d).range(of: Data("idx1".utf8), options: .backwards)).upperBound + 4, target = le(at + 8)
            print("ADV avi absolute title \(length): \(outcome)")
            XCTAssertEqual(Array(d[target..<target + 4]), Array(d[at..<at + 4]), "\(outcome)")
        }
    }

    /// Several pictures: only the front cover may go, and only named ones may be lost.
    func testOtherPicturesStayWhenTheFrontCoverChanges() throws {
        func picture(_ color: String) throws -> [UInt8] { [UInt8](try Data(contentsOf: ffmpeg(["-f", "lavfi", "-i", "color=\(color):size=48x48", "-frames:v", "1"], to: "\(color).png"))) }
        let front = try picture("red"), back = try picture("green"), artist = try picture("yellow"), new = try picture("blue")
        func apic(_ kind: UInt8, _ data: [UInt8]) -> [UInt8] { Self.frame("APIC", [0] + Self.text("image/png") + [0, kind, 0] + data, synchsafe: true) }
        let mp3 = try write(Self.id3(4, Self.frame("TIT2", [3] + Self.text("Old"), synchsafe: true) + apic(4, back) + apic(3, front) + apic(8, artist)) + (try plainMP3()), "pictures.mp3")
        func block(_ kind: Int, _ data: [UInt8]) -> [UInt8] { let body = Self.num(kind, 4) + Self.num(9, 4) + Self.text("image/png") + Self.num(0, 4) + Self.num(48, 4) + Self.num(48, 4) + Self.num(24, 4) + Self.num(0, 4) + Self.num(data.count, 4) + data; return [6] + Self.num(body.count, 3) + body }
        var bytes = [UInt8](try Data(contentsOf: ffmpeg(tone + ["-c:a", "flac"], to: "p.flac")))
        bytes.insert(contentsOf: block(4, back) + block(3, front) + block(8, artist), at: 4 + 4 + 34)
        let flac = try write(bytes, "pictures.flac")
        for url in [mp3, flac] {
            let outcome = edit(url, [], cover: .replace(Data(new)))
            XCTAssertTrue(outcome.isSaved, "\(url.lastPathComponent) \(outcome)")
            XCTAssertTrue(try contains(url, back) && contains(url, artist) && contains(url, new), url.lastPathComponent)
            XCTAssertFalse(try contains(url, front), url.lastPathComponent)
            print("ADV pictures \(url.lastPathComponent): \(outcome), remove: \(edit(url, [], cover: .remove)), others kept \(try contains(url, back) && contains(url, artist))")
        }
    }

    /// A variable-rate MP3 without a length header: quiet at first, loud later (FFmpeg guesses its length from the start).
    func testAVariableRateMP3WithoutALengthHeader() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=20", "-f", "lavfi", "-i", "anoisesrc=r=44100:d=60:a=0.5", "-filter_complex", "[0][1]concat=n=2:v=0:a=1", "-c:a", "libmp3lame", "-q:a", "2", "-write_xing", "0"], to: "vbr.mp3")
        print("ADV vbr without header: \(edit(url, [("title", "New")]))")
    }

    // MARK: FLAC, Ogg and tags beside tags

    func testTagsOfOtherKindsStayByteForByte() throws {
        let sound = try plainMP3()
        let ape = Self.text("APETAGEX") + [0xD0, 7, 0, 0] + [51, 0, 0, 0] + [1, 0, 0, 0] + [0, 0, 0, 0x80] + [UInt8](repeating: 0, count: 8)
        let item: [UInt8] = [4, 0, 0, 0, 0, 0, 0, 0] + Self.text("Artist") + [0] + Self.text("Some")
        let foot = Self.text("APETAGEX") + [0xD0, 7, 0, 0] + [51, 0, 0, 0] + [1, 0, 0, 0] + [0, 0, 0, 0] + [UInt8](repeating: 0, count: 8)
        let mp3 = try write(Self.id3(4, Self.frame("TIT2", [3] + Self.text("Old"), synchsafe: true)) + sound + ape + item + foot + v1(title: "Old", artist: "A", album: "B"), "ape.mp3")
        let one = edit(mp3, [("title", "New")])
        XCTAssertTrue(one.isSaved, "\(one)")
        XCTAssertTrue(try contains(mp3, ape + item + foot))
        XCTAssertTrue(try contains(mp3, sound))

        let flac = [UInt8](try Data(contentsOf: ffmpeg(tone + ["-c:a", "flac", "-metadata", "title=Old"], to: "f.flac")))
        let two = try write(Self.id3(3, Self.frame("POPM", Self.text("a@b") + [0, 196])) + flac + v1(title: "Old", artist: "A", album: "B"), "both.flac")
        let before = try packets(two)
        let outcome = edit(two, [("title", "New")])
        print("ADV flac with id3: \(outcome)")
        XCTAssertTrue(try contains(two, Self.text("a@b") + [0, 196]))
        XCTAssertEqual(try packets(two), before)
    }

    /// Old kinds of ID3 tag are refused or edited, never cut.
    func testOldAndRareID3KindsAreLeftAlone() throws {
        let sound = try plainMP3()
        let v22 = Self.text("ID3") + [2, 0, 0] + Self.synch(26) + Self.text("TT2") + [0, 0, 4, 0] + Self.text("Old") + Self.text("TP1") + [0, 0, 7, 0] + Self.text("Artist") + [0, 0, 0]
        let unsync = Self.id3(3, flags: 0x80, Self.frame("TIT2", [1, 0xFF, 0, 0xFE, 0x4F, 0]) + [0])
        let footed = Self.id3(4, flags: 0x10, Self.frame("TIT2", [3] + Self.text("Old"), synchsafe: true)) + Self.text("3DI") + [4, 0, 0x10] + Self.synch(14)
        for (name, tag) in [("v22", v22), ("unsync", unsync), ("footer", footed)] {
            let url = try write(tag + sound, "\(name).mp3")
            let original = try Data(contentsOf: url)
            let outcome = edit(url, [("title", "New")])
            print("ADV \(name): \(outcome)")
            if !outcome.isSaved { XCTAssertEqual(try Data(contentsOf: url), original, name) }
        }
    }
}
