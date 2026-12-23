import XCTest
@testable import Reel

/// Damaged and hostile files: a refusal must leave the file byte for byte, a save must keep every packet and everything that is not a tag.
final class AdvO1DamageTests: AdvO1Case {
    private struct Random { var s: UInt64; mutating func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(max(n, 1))) } }

    private func samples() throws -> [URL] {
        let short = ["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=1", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1"]
        let video = short + ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-metadata", "title=Old", "-metadata", "artist=Someone"]
        let sound = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1", "-metadata", "title=Old", "-metadata", "artist=Someone"]
        let font = try write([UInt8](repeating: 9, count: 300), "font.ttf")
        return [try ffmpeg(video + ["-attach", font.path, "-metadata:s:t:0", "mimetype=font/ttf"], to: "s.mkv"), try ffmpeg(sound + ["-c:a", "libmp3lame", "-write_id3v1", "1"], to: "s.mp3"),
                try ffmpeg(sound + ["-c:a", "flac"], to: "s.flac"), try ffmpeg(sound + ["-c:a", "libopus"], to: "s.opus"),
                try ffmpeg(sound + ["-c:a", "pcm_s16le"], to: "s.wav"), try ffmpeg(short + ["-c:v", "mpeg4", "-c:a", "libmp3lame", "-metadata", "title=Old"], to: "s.avi")]
    }

    /// Cut at many places: never saved as whole, never changed, nothing hidden left.
    func testFilesCutAtAnyPlace() throws {
        for sample in try samples() {
            let whole = try Data(contentsOf: sample)
            var saved: [Int] = []
            for part in 1..<40 {
                let length = whole.count * part / 40
                let url = folder.appendingPathComponent("cut.\(sample.pathExtension)")
                try whole.prefix(length).write(to: url)
                let outcome = edit(url, [("title", "New Title")])
                if outcome.isSaved { saved.append(length) } else { XCTAssertEqual(try Data(contentsOf: url), whole.prefix(length), "\(url.lastPathComponent) \(length): \(outcome)") }
                XCTAssertEqual(leftovers(), [])
            }
            print("ADV cut \(sample.lastPathComponent) (\(whole.count)): saved at \(saved)")
        }
    }

    /// One or a few bytes changed near the start and the end (sizes, counts, positions): no crash, and no silent loss.
    func testFilesWithDamagedBytes() throws {
        var random = Random(s: 7)
        for sample in try samples() {
            let whole = [UInt8](try Data(contentsOf: sample))
            var saved = 0, refused = 0, asked = 0
            for round in 0..<250 {
                var bytes = whole
                for _ in 0..<(1 + random.next(2)) {
                    let at = random.next(4) == 0 ? whole.count - 1 - random.next(min(600, whole.count)) : random.next(min(1200, whole.count))
                    bytes[at] = [0, 0xFF, 0x80, 0x7F, 1, UInt8(random.next(256))][random.next(6)]
                }
                let url = folder.appendingPathComponent("bad.\(sample.pathExtension)")
                try Data(bytes).write(to: url)
                let title = round % 3 == 0 ? String(repeating: "n", count: 3000) : "New Title"
                let outcome = edit(url, [("title", title)])
                switch outcome {
                case .saved:
                    saved += 1
                    let after = [UInt8](try Data(contentsOf: url))
                    // The file may only lose what the old tag held: everything after the header region is still there.
                    let tail = Array(bytes[(bytes.count * 2 / 3)..<(bytes.count - 700)])
                    if sample.pathExtension != "opus", Data(after).range(of: Data(tail)) == nil { XCTFail("\(sample.lastPathComponent) round \(round): media bytes changed") }
                    if sample.pathExtension == "mkv", Data(after).range(of: Data([UInt8](repeating: 9, count: 300))) == nil, Data(bytes).range(of: Data([UInt8](repeating: 9, count: 300))) != nil { XCTFail("round \(round): the font is gone") }
                    if Data(bytes).range(of: Data("Someone".utf8)) != nil, Data(after).range(of: Data("Someone".utf8)) == nil {
                        let differs = zip(whole, bytes).enumerated().filter { $0.element.0 != $0.element.1 }.map { "\($0.offset): \($0.element.0)->\($0.element.1)" }
                        XCTFail("\(sample.lastPathComponent) round \(round): the artist went without a word, damage at \(differs)")
                    }
                case .asks: asked += 1; XCTAssertEqual([UInt8](try Data(contentsOf: url)), bytes)
                case .refused: refused += 1; XCTAssertEqual([UInt8](try Data(contentsOf: url)), bytes)
                }
                XCTAssertEqual(leftovers(), [])
            }
            print("ADV damaged \(sample.lastPathComponent): saved \(saved), asked \(asked), refused \(refused)")
        }
    }
}

/// These end the process when they fail (an arithmetic trap), so each one runs on its own.
final class AdvO1TrapTests: AdvO1Case {
    private func rf64(riffSize: [UInt8]) throws -> URL {
        var d = [UInt8](try Data(contentsOf: ffmpeg(tone + ["-c:a", "pcm_s16le", "-rf64", "always", "-metadata", "title=Old"], to: "r.wav")))
        XCTAssertEqual(Array(d[12..<16]), Self.text("ds64"))
        d.replaceSubrange(20..<28, with: riffSize)
        return try write(d, "trap.wav")
    }

    func testAnRF64LengthOfAllOnes() throws {
        let url = try rf64(riffSize: [UInt8](repeating: 0xFF, count: 8)), original = try Data(contentsOf: url)
        let outcome = edit(url, [("title", "New")])
        print("ADV rf64 ones: \(outcome)")
        if !outcome.isSaved { XCTAssertEqual(try Data(contentsOf: url), original) }
    }

    func testAnRF64LengthWithTheTopBit() throws {
        let url = try rf64(riffSize: [0, 0, 0, 0, 0, 0, 0, 0x80]), original = try Data(contentsOf: url)
        let outcome = edit(url, [("title", "New")])
        print("ADV rf64 top bit: \(outcome)")
        if !outcome.isSaved { XCTAssertEqual(try Data(contentsOf: url), original) }
    }

    func testARIFFLengthSmallerThanItsTexts() throws {
        var d = [UInt8](try Data(contentsOf: ffmpeg(tone + ["-c:a", "pcm_s16le", "-metadata", "title=\(String(repeating: "Old", count: 60))"], to: "r.wav")))
        d.replaceSubrange(4..<8, with: [40, 0, 0, 0])
        let url = try write(d, "small.wav"), original = try Data(contentsOf: url)
        let outcome = edit(url, [("title", "")])
        print("ADV riff small: \(outcome)")
        if !outcome.isSaved { XCTAssertEqual(try Data(contentsOf: url), original) }
    }
}
