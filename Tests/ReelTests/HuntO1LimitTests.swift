import XCTest
@testable import Reel

/// Edit Details: absurd numbers in a damaged file (a failure ends the process), and a quit while the original is still read.
final class HuntO1LimitTests: AdvO1Case {
    private func base(_ name: String = "t.mkv") throws -> URL {
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=64x64:rate=10:duration=2", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-metadata", "title=Old"], to: name)
    }

    /// The length field of the file is damaged (a huge number) and its chapters are edited.
    func testAHugeLengthAndAChapterEdit() throws {
        let url = try base()
        var file = try MKV(url)
        let info = file.all(0x1549_A966)[0], length = file.kids(info).first { $0.id == 0x4489 }!
        XCTAssertEqual(length.body.count, 8)
        let bits = Double(5e16).bitPattern
        for i in 0..<8 { file.data[length.body.lowerBound + i] = UInt8((bits >> (8 * (7 - UInt64(i)))) & 255) }
        if let crc = file.kids(info).first, crc.id == 0xBF { let v = HuntO1RandomMatroskaTests.crc(Array(file.data[crc.end..<info.end])); file.data.replaceSubrange(crc.at..<crc.end, with: v) }
        try Data(file.data).write(to: url)
        print("O1 huge length: \((try? MediaProbe.probe(url).duration) ?? -1)")
        let before = try packets(url)
        let outcome = edit(url, chapters: [ChapterEdit(start: 0, title: "A"), ChapterEdit(start: 1, title: "B")])
        print("O1 huge length: \(outcome)")
        // FFmpeg 9.0.3 takes an impossible length for an unknown one (9.0.1 passed it on, and Reel refused the edit): the chapters are saved, and every
        // picture is still there with its time.
        XCTAssertTrue(outcome.isSaved, "\(outcome)")
        XCTAssertEqual(before.count, 20)
        XCTAssertEqual("\(try packets(url))", "\(before)")
        let chapters = try MediaProbe.probe(url).chapters
        XCTAssertEqual(chapters.map(\.title), ["A", "B"])
        XCTAssertEqual(chapters.map(\.start), [0, 1])
    }

    /// The time of the last cluster is damaged (the largest number).
    func testAHugeClusterTime() throws {
        let url = try base()
        var file = try MKV(url)
        let clusters = file.all(0x1F43_B675), last = clusters.last!
        let time = file.kids(last).first { $0.id == 0xE7 }!
        let extra = [UInt8(0xE7), 0x88, 0x7F] + [UInt8](repeating: 0xFF, count: 7)
        var body = Array(file.data[last.body]).filter { _ in true }
        body.replaceSubrange((time.at - last.body.lowerBound)..<(time.end - last.body.lowerBound), with: extra)
        // The rest of the file goes, the segment stays open.
        file.data = Array(file.data[..<last.at]) + Self.el([0x1F, 0x43, 0xB6, 0x75], body)
        file.data.replaceSubrange(file.segment.at + 4..<file.segment.at + 12, with: [0x01] + [UInt8](repeating: 0xFF, count: 7))
        try Data(file.data).write(to: url)
        print("O1 huge cluster packets \((try? packets(url).suffix(2)) ?? [])")
        print("O1 huge cluster: \(edit(url, [("title", "New")]))")
    }

    /// The last page of an Ogg file counts to the largest number.
    func testAHugeOggPosition() throws {
        let url = try ffmpeg(["-f", "lavfi", "-i", "sine=duration=2", "-c:a", "libopus", "-metadata", "title=Old"], to: "g.opus")
        var d = [UInt8](try Data(contentsOf: url)), at = 0, last = 0
        while at < d.count { last = at; let n = Int(d[at + 26]); at += 27 + n + d[at + 27..<at + 27 + n].reduce(0) { $0 + Int($1) } }
        d.replaceSubrange(last + 6..<last + 14, with: [UInt8](repeating: 0xFF, count: 7) + [0x7F])
        d.replaceSubrange(last + 22..<last + 26, with: [0, 0, 0, 0])
        let sum = OggEditor.checksum(Array(d[last...]))
        d.replaceSubrange(last + 22..<last + 26, with: (0..<4).map { UInt8((sum >> (8 * $0)) & 255) })
        try Data(d).write(to: url)
        print("O1 huge ogg packets \((try? packets(url).suffix(2)) ?? [])")
        print("O1 huge ogg: \(edit(url, [("title", "New")]))")
    }

    /// Quit comes while the writer still reads the original, before the copy is on its list.
    func testQuitWhileTheOriginalIsStillRead() throws {
        let url = try base("q.mkv")
        var late = 0
        for round in 0..<40 {
            let ended = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                started.signal()
                if let made = try? MetadataWriter.prepare(url: url, changes: [("title", "New \(round)")], cover: .keep) { MetadataWriter.discard(made) }
                ended.signal()
            }
            started.wait()   // the delay counts from a running writer, whatever else the Mac is doing
            Thread.sleep(forTimeInterval: Double(round) * 0.0005)
            BatchWork.endAllAndWait()
            var seen = false
            while ended.wait(timeout: .now() + .milliseconds(1)) == .timedOut { if leftovers() != [] { seen = true } }
            if seen { late += 1 }
        }
        print("O1 quit before the copy is listed: \(late) of 40 made a hidden copy after the clean-up was over")
        // A writer that had not reached its first line when the quit came cannot be on the list: a round or two. Listed late, it was many.
        XCTAssertLessThanOrEqual(late, 2)
        XCTAssertEqual(leftovers(), [])
    }
}
