import XCTest
@testable import Reel

/// A piece cut out of a recording at any packet, as a cutting tool or an ordinary splitter leaves it. The packets of every stream are counted from 0 to 15,
/// so the count of one stream goes on by chance in one of sixteen cuts: one stream alone does not say whether something is missing.
@MainActor
final class HuntE5CutTests: XCTestCase {
    private static func broadcast(_ sound: String) -> [String] { ["-c:v", "mpeg2video", "-b:v", "4M", "-g", "15", "-bf", "2", "-c:a", sound, "-b:a", "192k", "-muxrate", "6M"] }
    private var made: [URL] = []

    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures") }
    override func tearDown() { made.forEach { try? FileManager.default.removeItem(at: $0) } }

    /// The same numbers in every run.
    private struct Numbers: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 29) }
    }

    private func written(_ name: String, _ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        made.append(url)
        return url
    }

    private func parts(_ data: Data, _ name: String) throws -> [TimelineMap.Stretch] {
        let map = TimelineMap(path: try written(name, data).path, kind: .transport, size: Int64(data.count))
        map.scan(upTo: .max)
        return map.all
    }

    /// 1,600 cuts of 18 to 36 seconds at random packets of four 90-second recordings. With sound none may be missed. Without it only the counts
    /// speak, and in a recording that holds nothing but the picture and tables written by the clock all of them can go on by chance once in several hundred cuts.
    func testARecordingCutAtAnyPacketIsJoined() throws {
        for (name, codecs, allowed) in [("e5-cut-broadcast.ts", Self.broadcast("mp2"), 0), ("e5-cut-dolby.ts", Self.broadcast("ac3"), 0),
                                        ("e5-cut-h264.ts", E1Joined.h264, 0), ("e5-cut-silent.ts", E1Joined.h264 + ["-an"], 2)] {
            let data = try Data(contentsOf: try Fixtures.make(name, codecs, seconds: 90))
            let packets = data.count / 188, around = packets * 3 / 90
            var numbers = Numbers(state: 11)
            var missed: [String] = [], wrong: [String] = []
            for _ in 0..<400 {
                let from = Int.random(in: packets / 10..<packets / 2, using: &numbers)
                let to = from + Int.random(in: packets / 5..<packets * 2 / 5, using: &numbers)
                // Three seconds on either side of the cut are enough, and quicker to write.
                let found = try parts(data[(from - around) * 188..<from * 188] + data[to * 188..<(to + around) * 188], "e5-cut-now.ts")
                if found.count == 1 { missed.append("\(from)-\(to)") } else if found.count != 2 || abs(found[1].start + found[1].length - 6) > 1.2 { wrong.append("\(from)-\(to)") }
            }
            print("E5 cuts \(name): \(missed.count) of 400 taken for a pause \(missed), \(wrong.count) with a wrong length \(wrong)")
            XCTAssertLessThanOrEqual(missed.count, allowed, "\(name): taken for a pause: \(missed)")
            XCTAssertEqual(wrong, [], name)
        }
    }

    /// The cut that used to be missed: the picture's count goes on by chance, and no other stream comes before the second clock reference. The picture must
    /// not stand still for the length of what is gone, and that is not in the length shown.
    func testACutWhereThePictureCountGoesOnPlaysThrough() throws {
        let data = [UInt8](try Data(contentsOf: try Fixtures.make("e5-cut-broadcast.ts", Self.broadcast("mp2"), seconds: 90)))
        let packets = data.count / 188
        func pid(_ i: Int) -> Int { Int(data[i * 188 + 1] & 0x1F) << 8 | Int(data[i * 188 + 2]) }
        func number(_ i: Int) -> UInt8? { data[i * 188 + 3] & 0x10 != 0 ? data[i * 188 + 3] & 15 : nil }
        func hasClock(_ i: Int) -> Bool { data[i * 188 + 3] & 0x20 != 0 && data[i * 188 + 4] >= 7 && data[i * 188 + 5] & 0x10 != 0 }
        let from = packets / 6
        let video = try XCTUnwrap((0..<packets).first(where: hasClock).map(pid))
        let last = try XCTUnwrap((0..<from).last { pid($0) == video && number($0) != nil }.flatMap(number))
        // From here to the second clock reference there is only the picture (and padding), and its first packet has the next number.
        func fits(_ start: Int) -> Bool {
            guard pid(start) == video, number(start) == (last + 1) & 15 else { return false }
            var clocks = 0
            for i in start..<min(packets, start + 2000) {
                if pid(i) != video, pid(i) != 0x1FFF { return false }
                if hasClock(i) { clocks += 1; if clocks == 2 { return true } }
            }
            return false
        }
        // And nothing else between the last clock reference and the cut has a say: the counts there run on in any case.
        let to = try XCTUnwrap((packets / 2..<packets * 3 / 4).first(where: fits), "no such place in the recording")
        let cut = Double(from) / Double(packets) * 90, gone = Double(to - from) / Double(packets) * 90
        let url = try written("e5-cut-by-chance.ts", Data(data[0..<from * 188] + data[(to * 188)...]))

        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        func spin(_ seconds: Double, until: () -> Bool = { false }) {
            let deadline = Date().addingTimeInterval(seconds)
            while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        }
        engine.load()
        spin(20) { engine.hasJoinedTimeline }
        spin(5) { engine.diagnostics.videoFrames > 0 }
        XCTAssertEqual(engine.duration, 90 - gone, accuracy: 1, "what was cut out counts for the length")
        engine.seek(to: cut - 2)
        spin(4) { engine.lastSeekFirstFrameMs != nil }
        engine.play()
        spin(3) { engine.isPlaying }
        var pictures = engine.diagnostics.videoFrames, since = Date(), longest = 0.0
        let end = Date().addingTimeInterval(6)
        while Date() < end {
            spin(0.02)
            if engine.diagnostics.videoFrames != pictures { pictures = engine.diagnostics.videoFrames; since = Date() }
            longest = max(longest, Date().timeIntervalSince(since))
        }
        XCTAssertLessThan(longest, 1.5, "the picture stood still at the cut")
        XCTAssertGreaterThan(engine.currentTime, cut + 1)
    }

    /// Some tools number the packets anew when they cut, so no count breaks. The sound still has nothing for the time between.
    func testACutWithPacketsNumberedAnewIsJoined() throws {
        let data = try Data(contentsOf: try Fixtures.make("e5-cut-h264.ts", E1Joined.h264, seconds: 90))
        let packets = data.count / 188
        var cut = [UInt8](data.prefix(packets / 4 * 188) + data.suffix(from: packets / 2 * 188))
        var numbers: [Int: UInt8] = [:]
        for i in 0..<cut.count / 188 where cut[i * 188 + 3] & 0x10 != 0 {
            let pid = Int(cut[i * 188 + 1] & 0x1F) << 8 | Int(cut[i * 188 + 2])
            numbers[pid] = ((numbers[pid] ?? 15) + 1) & 15
            cut[i * 188 + 3] = cut[i * 188 + 3] & 0xF0 | (numbers[pid] ?? 0)
        }
        let found = try parts(Data(cut), "e5-cut-anew.ts")
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual((found.last?.start ?? 0) + (found.last?.length ?? 0), 90 * Double(cut.count) / Double(data.count), accuracy: 2)
    }

    // MARK: Made by hand

    /// Packets with contents of their own (a serial number), so that only a real repetition is the same byte for byte.
    private struct Recording {
        var data = Data()
        private var serial: UInt32 = 0
        private var numbers: [Int: Int] = [:]
        private var clocks = 0
        /// `skipping`: how many packets of this stream are gone before this one.
        mutating func add(_ pid: Int, pcr: Double? = nil, skipping: Int = 0) {
            let number = (numbers[pid] ?? 0) + skipping
            numbers[pid] = number + 1
            var p = E5.packet(pid: pid, counter: number, pcr: pcr, pts: pcr.map { $0 + 0.5 })
            serial += 1
            p.replaceSubrange(180..<184, with: withUnsafeBytes(of: serial.bigEndian) { Data($0) })
            data.append(p)
        }
        mutating func repeatLast() { data.append(Data(data.suffix(188))) }
        /// A table whose writer never counts: the same packet every time, as some receivers write it.
        mutating func addTable() { data.append(E5.packet(pid: 4096, counter: 0)) }
        /// Pictures at 10 a second with a clock reference each, a table every half second and two streams beside them.
        mutating func run(from: Double, seconds: Double, repeating: Bool = false) {
            for i in 0..<Int(seconds * 10) {
                add(256, pcr: from + Double(i) / 10)
                add(256)
                if repeating { repeatLast() }
                if i % 5 == 0 { addTable(); add(17); add(300) }
            }
        }
    }

    /// A silent recording whose picture stands still for twenty seconds: packets sent twice and a table that is never counted are no break.
    func testAPauseWithRepeatedPacketsIsNotACut() throws {
        var recording = Recording()
        recording.run(from: 10, seconds: 5, repeating: true)
        recording.run(from: 35, seconds: 5, repeating: true)
        let found = try parts(recording.data, "e5-hand-pause.ts")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.clockLength ?? 0, 29.9, accuracy: 0.2)
    }

    /// Sixteen packets of the picture are gone, so its count goes on; the other streams, which come later, have the last word.
    func testACutThatOnlyALaterStreamShows() throws {
        var recording = Recording()
        recording.run(from: 10, seconds: 5)
        for i in 0..<4 { recording.add(256, pcr: 35 + Double(i) / 10); recording.add(256) }
        recording.add(17, skipping: 3)
        recording.run(from: 35.4, seconds: 5)
        let found = try parts(recording.data, "e5-hand-later.ts")
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found.last?.raw ?? 0, 35, accuracy: 0.001, "the part begins with its first clock reference")
        XCTAssertEqual(found.last?.start ?? 0, 5, accuracy: 0.2)
    }

    /// Fifteen packets are gone: the next one has the number of the last, with other contents.
    func testTheSameNumberWithOtherContentsIsABreak() throws {
        var recording = Recording()
        recording.run(from: 10, seconds: 5)
        recording.add(256, pcr: 35, skipping: 15)
        recording.add(256)
        recording.run(from: 35.1, seconds: 5)
        XCTAssertEqual(try parts(recording.data, "e5-hand-same.ts").count, 2)
    }
}
