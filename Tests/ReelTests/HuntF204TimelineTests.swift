import XCTest
@testable import Reel

/// Lane F204: the parts of a joined recording (M111-map "Second look", N1 and N2), made of packets written by hand.
private struct F204Packets {
    static let picture = 0x100, sound = 0x101
    var data = Data()
    private var counters: [Int: UInt8] = [:]

    mutating func add(pid: Int, pcr: Double? = nil, pts: Double, broken: Bool = false) {
        var counter = counters[pid, default: 0]
        if broken { counter = (counter + 5) & 15 }
        counters[pid] = (counter + 1) & 15
        var p = Data([0x47, UInt8(pid >> 8 & 0x1F) | 0x40, UInt8(pid & 0xFF), 0x10 | counter])
        if let pcr {
            let t = UInt64(pcr * 90_000)
            p[3] |= 0x20
            p.append(contentsOf: [7, 0x10, UInt8(t >> 25 & 0xFF), UInt8(t >> 17 & 0xFF), UInt8(t >> 9 & 0xFF), UInt8(t >> 1 & 0xFF), UInt8(t & 1) << 7 | 0x7E, 0])
        }
        let t = UInt64(pts * 90_000)
        p.append(contentsOf: [0, 0, 1, pid == Self.sound ? 0xC0 : 0xE0, 0, 0, 0x80, 0x80, 5, 0x21 | UInt8(t >> 30 & 7) << 1, UInt8(t >> 22 & 0xFF), 1 | UInt8(t >> 15 & 0x7F) << 1, UInt8(t >> 7 & 0xFF), 1 | UInt8(t & 0x7F) << 1])
        p.append(Data(repeating: 0x55, count: 188 - p.count))
        data.append(p)
    }
    /// Picture with a clock, and sound beside it, every half second.
    mutating func running(from: Double, to: Double) {
        for t in stride(from: from, through: to, by: 0.5) { add(pid: Self.picture, pcr: t, pts: t); add(pid: Self.sound, pts: t) }
    }
}

final class HuntF204TimelineTests: XCTestCase {
    private var files: [URL] = []
    override func tearDown() { files.forEach { try? FileManager.default.removeItem(at: $0) } }

    private func written(_ data: Data) throws -> URL {
        let url = try X5.scratch("f204-map").appendingPathComponent("\(UUID().uuidString).ts")
        try data.write(to: url)
        files.append(url)
        return url
    }
    private func total(_ map: TimelineMap) -> Double { map.all.last.map { $0.start + $0.length } ?? 0 }

    /// Pictures and sound to 3 s, pictures at 17 and 22 s, the last one stands, and the sound is back from 24 to 120 s.
    func testSoundThatComesBackWhileAPartWaitsIsCountedToItsEnd() throws {
        var p = F204Packets()
        p.running(from: 100, to: 103)
        p.add(pid: F204Packets.picture, pcr: 117, pts: 117)
        p.add(pid: F204Packets.picture, pcr: 122, pts: 122)
        for t in stride(from: 124.0, through: 220, by: 0.5) { p.add(pid: F204Packets.sound, pts: t) }
        let url = try written(p.data)
        let map = TimelineMap(path: url.path, kind: .transport, size: Int64(p.data.count))
        map.scan(upTo: .max)
        XCTAssertEqual(total(map), 106, accuracy: 0.5, "\(map.all)")
    }

    /// 2.0.3 kept what it had measured of such a file, and a file with more than one part is never measured again from what is kept: it is kept anew.
    func testWhatAnEarlierVersionKeptOfAFileIsMeasuredAgain() throws {
        var p = F204Packets()
        p.running(from: 100, to: 103)
        p.add(pid: F204Packets.picture, pcr: 117, pts: 117)
        p.add(pid: F204Packets.picture, pcr: 122, pts: 122)
        for t in stride(from: 124.0, through: 220, by: 0.5) { p.add(pid: F204Packets.sound, pts: t) }
        let url = try written(p.data)
        var status = stat()
        XCTAssertEqual(stat(url.path, &status), 0)
        // What 2.0.3 wrote down: two parts, the second one short (18 s in all).
        func part(_ byte: Int, _ raw: Double, _ start: Double, _ length: Double) -> String {
            "{\"byte\":\(byte),\"raw\":\(raw),\"lastRaw\":\(raw + length),\"lastByte\":\(byte),\"start\":\(start),\"clocks\":[256]}"
        }
        let kept = "[{\"inode\":\(status.st_ino),\"size\":\(p.data.count),\"modified\":\(status.st_mtimespec.tv_sec),\"packetSize\":188,\"parts\":[\(part(0, 100, 0, 3)),\(part(188, 117, 3, 15))]}]"
        StateIsolation.defaults.set(Data(kept.utf8), forKey: "joinedFiles2")
        defer { StateIsolation.defaults.removeObject(forKey: "joinedFiles2") }
        let map = try XCTUnwrap(TimelineMap.shared(for: url, kind: .transport))
        defer { map.release() }
        map.scan(upTo: .max)
        XCTAssertEqual(total(map), 106, accuracy: 0.5, "\(map.all)")
    }

    /// The end of what is there falls between the first and the second clock after a cut, while a part waits: the cut must stay a cut.
    func testACutReadAtTheEndOfAGrowingRecordingWhileAPartWaitsStaysACut() throws {
        var p = F204Packets()
        p.running(from: 100, to: 103)
        p.add(pid: F204Packets.picture, pcr: 117, pts: 117)
        p.add(pid: F204Packets.picture, pcr: 122, pts: 122)
        p.add(pid: F204Packets.picture, pcr: 150, pts: 150, broken: true)
        let url = try written(p.data)
        let first = try XCTUnwrap(TimelineMap.shared(for: url, kind: .transport))
        defer { first.release() }
        first.scan(upTo: .max)
        XCTAssertEqual(first.all.count, 2, "the stand-in is not what it should be: \(first.all)")
        let had = p.data.count
        for t in [150.5, 151, 151.5, 152] { p.add(pid: F204Packets.picture, pcr: t, pts: t) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: p.data.dropFirst(had))
        try handle.close()
        let map = try XCTUnwrap(TimelineMap.shared(for: url, kind: .transport))
        defer { map.release() }
        XCTAssertTrue(map === first)
        map.scan(upTo: .max)
        XCTAssertEqual(map.all.count, 3, "the cut passed for a pause: \(map.all)")
    }
}
