import Darwin
import XCTest
@testable import Reel

/// Hunt X6, area 1 (growing files) at the byte level: no ffmpeg, a writer thread appends in bursts, stops, is cut, rotated or deleted.
final class BugHuntX6GrowthTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x6-growth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func append(_ url: URL, _ bytes: Int, fill: UInt8 = 7) {
        let h = try! FileHandle(forWritingTo: url); defer { try? h.close() }
        try! h.seekToEnd(); try! h.write(contentsOf: Data(repeating: fill, count: bytes))
    }

    private func make(_ name: String, bytes: Int, quiet: Double) -> (URL, GrowingFileSource) {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 7, count: bytes))
        return (url, GrowingFileSource(path: url.path, interrupt: IOInterruptToken(), quietSeconds: quiet)!)
    }

    /// Reads until the end is reported; returns the byte count and how long it took.
    private func drain(_ s: GrowingFileSource, limit: Double = 15) -> (bytes: Int, seconds: Double) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var total = 0
        let start = Date()
        while Date().timeIntervalSince(start) < limit {
            let n = s.read(into: &buffer, capacity: buffer.count)
            if n <= 0 { break }
            total += n
        }
        return (total, Date().timeIntervalSince(start))
    }

    func testBurstsWithGapsShorterThanTheQuietTimeNeverEndTheRead() {
        let (url, s) = make("burst.bin", bytes: 1000, quiet: 1.0)
        var written = 1000
        let writer = Thread {
            for i in 0..<10 { Thread.sleep(forTimeInterval: 0.4); self.append(url, 5000 + i); written += 5000 + i }
        }
        writer.start()
        let r = drain(s)
        XCTAssertEqual(r.bytes, written, "everything the writer added was delivered before the end")
        XCTAssertEqual(s.ending, .quiet)
        XCTAssertGreaterThan(r.seconds, 3.9)
        XCTAssertLessThan(r.seconds, 6.5, "the end comes one quiet time after the last write")
    }

    func testAFileThatStopsGrowingEndsAfterTheQuietTimeAndWaitingDoesNotBurnTheCPU() {
        let (_, s) = make("stop.bin", bytes: 100, quiet: 1.5)
        var buffer = [UInt8](repeating: 0, count: 4096)
        XCTAssertEqual(s.read(into: &buffer, capacity: 4096), 100)
        var before = rusage(); getrusage(RUSAGE_SELF, &before)
        let start = Date()
        XCTAssertEqual(s.read(into: &buffer, capacity: 4096), 0)
        let waited = Date().timeIntervalSince(start)
        var after = rusage(); getrusage(RUSAGE_SELF, &after)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        let cpu = (seconds(after.ru_utime) + seconds(after.ru_stime)) - (seconds(before.ru_utime) + seconds(before.ru_stime))
        print("X6 growth wait: \(waited) s waited, \(cpu) s of CPU, \(s.waits) waits")
        XCTAssertEqual(s.ending, .quiet)
        XCTAssertGreaterThan(waited, 1.4)
        XCTAssertLessThan(cpu / waited, 0.02, "waiting at the end of a file used \(cpu / waited * 100) % of a core")
    }

    func testAFileDeletedWhileFollowedDrainsWhatWasWrittenThenEnds() {
        let (url, s) = make("gone.bin", bytes: 20_000, quiet: 1.0)
        try! FileManager.default.removeItem(at: url)
        let r = drain(s)
        XCTAssertEqual(r.bytes, 20_000)
        XCTAssertLessThan(r.seconds, 4)
    }

    func testARotatedFileDrainsTheOldOneAndNeverMixesInTheNewOne() {
        let (url, s) = make("rot.bin", bytes: 30_000, quiet: 2.0)
        try! FileManager.default.moveItem(at: url, to: dir.appendingPathComponent("rot.bin.1"))
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 9, count: 50_000))
        var buffer = [UInt8](repeating: 0, count: 4096)
        var total = 0
        while true { let n = s.read(into: &buffer, capacity: 4096); if n <= 0 { break }; XCTAssertTrue(buffer[0..<n].allSatisfy { $0 == 7 }, "bytes of the new file leaked in"); total += n }
        XCTAssertEqual(total, 30_000)
        XCTAssertEqual(s.ending, .replaced)
    }

    func testAFileCutShorterEndsAtOnce() {
        let (url, s) = make("cut.bin", bytes: 50_000, quiet: 5)
        var buffer = [UInt8](repeating: 0, count: 4096)
        XCTAssertGreaterThan(s.read(into: &buffer, capacity: 4096), 0)
        truncate(url.path, 10_000)
        let r = drain(s, limit: 10)
        XCTAssertEqual(s.ending, .truncated)
        XCTAssertLessThan(r.seconds, 2, "a cut file does not wait out the quiet time")
    }

    func testCancelingWhileWaitingReturnsAtOnce() {
        let url = dir.appendingPathComponent("cancel.bin")
        FileManager.default.createFile(atPath: url.path, contents: Data(count: 10))
        let token = IOInterruptToken()
        let s = GrowingFileSource(path: url.path, interrupt: token, quietSeconds: 30)!
        var buffer = [UInt8](repeating: 0, count: 64)
        _ = s.read(into: &buffer, capacity: 64)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { token.cancel() }
        let start = Date()
        XCTAssertEqual(s.read(into: &buffer, capacity: 64), DiscStreamResult.interrupted)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testHostileSeekOffsetsNeverTrap() throws {
        let (_, s) = make("seek.bin", bytes: 5000, quiet: 1)
        var buffer = [UInt8](repeating: 0, count: 100)
        _ = s.read(into: &buffer, capacity: 100)
        for whence in [SEEK_SET, SEEK_CUR, SEEK_END] {
            for offset in [Int64.max, Int64.min, Int64.max - 1, Int64.min + 1, -1, 0, 1 << 62] {
                _ = s.seek(offset: offset, whence: whence)
            }
        }
        // The same for the Video CD sector source.
        let sector = dir.appendingPathComponent("AVSEQ01.DAT")
        var data = Data()
        for _ in 0..<4 {
            var raw = [UInt8](repeating: 0, count: 2352)
            for (i, b) in VCDSectors.syncPattern.enumerated() { raw[i] = b }
            raw[15] = 2; raw[18] = 0x20; raw[22] = 0x20
            data.append(contentsOf: raw)
        }
        try data.write(to: sector)
        let v = try XCTUnwrap(VCDSectorSource(url: sector, interrupt: IOInterruptToken()))
        _ = v.read(into: &buffer, capacity: 100)
        for whence in [SEEK_SET, SEEK_CUR, SEEK_END] {
            for offset in [Int64.max, Int64.min, Int64.max - 1, Int64.min + 1, -1, 0, 1 << 62] {
                let at = v.seek(offset: offset, whence: whence)
                XCTAssertTrue(at >= 0 && at <= v.totalBytes, "seek landed at \(at)")
            }
        }
    }
}
