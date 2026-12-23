import XCTest
@testable import Reel

/// Edit Details: tags as other programs write them, a copy damaged during its check, texts behind an AVI's picture.
final class HuntO1SecondLookTests: AdvO1Case {
    /// The tags TagLib and Mutagen programs write: version 4, sizes as the standard says, some room behind the last frame.
    func testOrdinaryVersion4Tags() throws {
        let sound = try plainMP3()
        func t(_ id: String, _ s: String) -> [UInt8] { Self.frame(id, [3] + Self.text(s), synchsafe: true) }
        func comment(_ n: Int) -> [UInt8] { Self.frame("COMM", [3] + Self.text("eng") + [0] + Self.text(String(repeating: "A remark. ", count: n / 10)), synchsafe: true) }
        func lyrics(_ n: Int) -> [UInt8] { Self.frame("USLT", [3] + Self.text("eng") + [0] + Self.text(String(repeating: "la la la. ", count: n / 10)), synchsafe: true) }
        var tally: [String: Int] = [:]
        for (name, length) in [("comment", 200), ("comment", 600), ("lyrics", 1500), ("lyrics", 2500), ("comment", 100)] {
            for room in [1024, 2048, 4096] {
                let long = name == "comment" ? comment(length) : lyrics(length)
                let body = t("TIT2", "Old") + t("TPE1", "Someone") + long + t("TCON", "Rock") + t("TRCK", "3/9") + [UInt8](repeating: 0, count: room)
                let url = try write(Self.id3(4, body) + sound, "o.mp3")
                let probe = String(decoding: try run(Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe"), ["-v", "warning", "-show_entries", "format_tags=genre,track", "-of", "csv", url.path]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let outcome = edit(url, [("title", "New")])
                tally["\(name) \(length)", default: 0] += outcome.isSaved ? 1 : 0
                print("O1 v4 \(name) \(length) room \(room): \(outcome) (ffprobe before: \(probe))")
                XCTAssertTrue(outcome.isSaved, "\(name) \(length) room \(room): \(outcome)")
            }
        }
    }

    /// An MP3 as ffmpeg and yt-dlp write it, edited twice in Reel.
    func testAnMP3EditedTwice() throws {
        for n in [60, 150, 300, 900] {
            let url = try ffmpeg(tone + ["-c:a", "libmp3lame", "-metadata", "title=Old", "-metadata", "artist=Someone", "-metadata", "comment=" + String(repeating: "words ", count: n / 6), "-metadata", "genre=Rock"], to: "twice\(n).mp3")
            let one = edit(url, [("title", "A longer title than the one before")]), two = edit(url, [("title", "New")]), three = edit(url, [("artist", "Somebody")])
            print("O1 twice \(n): \(one) / \(two) / \(three)")
            XCTAssertTrue(one.isSaved && two.isSaved && three.isSaved, "\(n)")
        }
    }

    private final class Box: @unchecked Sendable { var done = false }
    /// The hidden copy of a song is cut or overwritten after its packets were compared.
    func testACopyOfASongCutWhileItIsChecked() throws {
        for how in ["cut", "zeros"] {
            let url = try ffmpeg(["-f", "lavfi", "-i", "sine=duration=600", "-c:a", "libmp3lame", "-metadata", "title=Old"], to: "long-\(how).mp3"), before = try packets(url), box = Box(), folder = self.folder!
            var outcome = "saved"
            do {
                let made = try MetadataWriter.prepare(url: url, changes: [("title", "New")], cover: .keep, progress: { value in
                    guard value > 0.8, value < 1, !box.done, let copy = try? FileManager.default.contentsOfDirectory(atPath: folder.path).first(where: { $0.contains("reel-edit") }) else { return }
                    box.done = true
                    let h = try! FileHandle(forWritingTo: folder.appendingPathComponent(copy))
                    if how == "cut" { let size = try! h.seekToEnd(); try! h.truncate(atOffset: size - 1000) } else { try! h.seek(toOffset: 100_000); try! h.write(contentsOf: Data(repeating: 0, count: 50_000)) }
                    try! h.close()
                })
                try MetadataWriter.commit(made)
            } catch { outcome = "refused \(error.localizedDescription)" }
            let same = try packets(url) == before
            print("O1 copy \(how) while checked: \(outcome), packets the same \(same)")
            XCTAssertTrue(same || outcome != "saved", how)
        }
    }

    func testATitleInAnAVIWithItsTextsBehindThePicture() throws {
        let source = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=2", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2", "-c:v", "mpeg4", "-c:a", "libmp3lame", "-metadata", "title=Old", "-metadata", "artist=Someone"], to: "a.avi")
        let list = HuntO1RandomTagTests.chunks([UInt8](try Data(contentsOf: source)))!
        func isInfo(_ c: (id: String, body: [UInt8])) -> Bool { c.id == "LIST" && Array(c.body.prefix(4)) == Self.text("INFO") }
        let info = list.first(where: isInfo)!, others = list.filter { !isInfo($0) }
        for (name, order) in [("between", others.flatMap { $0.id == "idx1" ? [info, $0] : [$0] }), ("end", others + [info])] {
            let body = Self.text("AVI ") + order.flatMap { HuntO1RandomTagTests.chunk($0.id, $0.body) }
            for title in ["New title", "", String(repeating: "x", count: 3000)] {
                let url = try write(Self.text("RIFF") + HuntO1RandomTagTests.le(body.count) + body, "x.avi"), sound = try packets(url)
                let outcome = edit(url, [("title", title)]), now = [UInt8](try Data(contentsOf: url))
                print("O1 avi \(name) \(title.count): \(outcome)")
                XCTAssertTrue(outcome.isSaved, "\(name): \(outcome)")
                XCTAssertEqual(try packets(url), sound)
                XCTAssertEqual(HuntO1RandomTagTests.chunks(now)?.filter(isInfo).count, 1)
                XCTAssertEqual(HuntO1RandomTagTests.chunks(now)?.filter { !isInfo($0) }.map(\.body), others.map(\.body))
                XCTAssertEqual(MediaDetails.load(url)?.tag("artist"), "Someone")
            }
        }
    }

    /// Only the old block, its fields filled up with spaces as many programs of that time did.
    func testAnOldBlockFilledWithSpaces() throws {
        let sound = try plainMP3()
        func pad(_ s: String, _ n: Int) -> [UInt8] { Array((Self.text(s) + [UInt8](repeating: 0x20, count: n)).prefix(n)) }
        for (name, album) in [("full", "Album"), ("noalbum", "")] {
            let url = try write(sound + Self.text("TAG") + pad("Old", 30) + pad("Artist", 30) + pad(album, 30) + pad("1987", 4) + pad("Remark", 28) + [0, 9, 17], "\(name).mp3")
            let before = MediaDetails.load(url)!.containerTags.map { "\($0.label)=\($0.value)|" }
            let outcome = edit(url, [("title", "New")])
            print("O1 v1 spaces \(name): \(outcome)\n  \(before)\n  \(MediaDetails.load(url)!.containerTags.map { "\($0.label)=\($0.value)|" })")
            XCTAssertTrue(outcome.isSaved, "\(outcome)")
        }
    }

    /// The shape yt-dlp gives an MP3: a long description beside the comment, edited in the batch and then alone.
    func testASongFromYtDlp() throws {
        for long in [180, 1200, 4500] {
            let url = try ffmpeg(tone + ["-c:a", "libmp3lame", "-metadata", "title=Old", "-metadata", "artist=Channel", "-metadata", "date=20240101", "-metadata", "comment=https://example.invalid/watch?v=abcdefghijk", "-metadata", "purl=https://example.invalid/watch?v=abcdefghijk",
                                         "-metadata", "synopsis=" + String(repeating: "words ", count: long / 6), "-metadata", "description=" + String(repeating: "words ", count: long / 6)], to: "yt\(long).mp3")
            var request = BatchEditing.Request(); request.changes = [("album", "A collection of songs that is new here")]
            let batch = BatchEditing.run(urls: [url], request: request).map(\.outcome), one = edit(url, [("title", "New")]), two = edit(url, [("title", "Newer")])
            print("O1 yt \(long): \(batch) / \(one) / \(two)")
            XCTAssertTrue(one.isSaved && two.isSaved)
        }
    }
}
