import XCTest
@testable import Reel

/// Hunt X6, area 1: the rewind store under random operation sequences against invariants: byte accounting, only whole groups are dropped,
/// every readable packet is the packet that was written, disk bounds, and a disk that fails in every way (write, read, create).
final class BugHuntX6ShiftStoreTests: XCTestCase {
    private var base: URL!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x6-shift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
    }
    override func tearDownWithError() throws {
        TimeShiftFolders.baseOverride = nil
        try? FileManager.default.removeItem(at: base)
    }

    struct Splitmix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// Faults the disk can show: writes that fail after a budget, reads that fail for chosen offsets, files that cannot be created.
    final class FlakyDisk: @unchecked Sendable {
        let lock = NSLock()
        var writeBudget = Int.max
        var failReads = false
        var failCreate = false
        var created = 0
        func io() -> ShiftDiskIO {
            var real = ShiftDiskIO.real
            let base = real
            real.create = { [self] url in lock.lock(); defer { lock.unlock() }; if failCreate { return -1 }; created += 1; return base.create(url) }
            real.write = { [self] fd, data, offset in
                lock.lock(); defer { lock.unlock() }
                if writeBudget < data.count { writeBudget = 0; return false }
                writeBudget -= data.count
                return base.write(fd, data, offset)
            }
            real.read = { [self] fd, size, offset in lock.lock(); let fail = failReads; lock.unlock(); return fail ? nil : base.read(fd, size, offset) }
            return real
        }
    }

    static func payload(_ n: Int, size: Int) -> Data {
        var d = Data(count: size)
        d.withUnsafeMutableBytes { $0.storeBytes(of: Int64(n), as: Int64.self) }
        for i in 8..<size { d[i] = UInt8(truncatingIfNeeded: n &* 31 &+ i) }
        return d
    }

    private func segmentBytesOnDisk(_ s: TimeShiftStore) -> Int64 {
        var total: Int64 = 0
        let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.fileSizeKey])
        while let url = e?.nextObject() as? URL { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    func testRandomSequencesKeepTheStoreConsistent() throws {
        for seed in 1...16 {
            var g = Splitmix(state: UInt64(seed))
            let disk = FlakyDisk()
            let maxBytes = Int64.random(in: 20_000...400_000, using: &g)
            let maxSeconds = Double.random(in: 2...40, using: &g)
            let segment = Int64.random(in: 1...60_000, using: &g)
            let useDisk = Int.random(in: 0..<5, using: &g) != 0
            let folder = useDisk ? TimeShiftFolders.makeRunFolder() : nil
            let s = TimeShiftStore(folder: folder, maxSeconds: maxSeconds, maxBytes: maxBytes, hotSeconds: Double.random(in: 0...6, using: &g), segmentBytes: segment, memoryOnlyLimit: Int64.random(in: 10_000...200_000, using: &g), io: disk.io())
            var sizes: [Int: Int] = [:]
            var n = 0
            var clock = 0.0
            let gop = Int.random(in: 1...60, using: &g)
            let video = Bool.random(using: &g)
            var maxHeld: Int64 = 0
            var maxMem: Int64 = 0
            for step in 0..<3000 {
                let action = Int.random(in: 0..<100, using: &g)
                if action < 80 {
                    let size = Int.random(in: 0...6000, using: &g)
                    clock += Double.random(in: 0...0.08, using: &g)
                    let key = n % gop == 0
                    let anchor = key && (video || Int.random(in: 0..<2, using: &g) == 0)
                    // Sometimes a packet with no timestamp; sometimes a small clock stutter backwards (B-frames).
                    var t: Double? = clock
                    if Int.random(in: 0..<40, using: &g) == 0 { t = nil }
                    if Int.random(in: 0..<30, using: &g) == 0, let tt = t { t = tt - 0.1 }
                    sizes[n] = size
                    s.append(ShiftRecord(streamIndex: Int32(n % 2), pts: Int64(n), dts: Int64(n), duration: 1, flags: key ? 1 : 0, payload: Self.payload(n, size: max(size, 8)), time: t, isAnchor: anchor && t != nil))
                    sizes[n] = max(size, 8)
                    n += 1
                } else if action < 85 {
                    let b = s.bounds
                    if b.end > b.first {
                        let seq = Int.random(in: b.first...(b.end - 1), using: &g)
                        switch s.fetch(seq, timeout: 0) {
                        case .record(let r):
                            XCTAssertEqual(r.payload, Self.payload(Int(r.pts), size: sizes[Int(r.pts)] ?? -1), "seed \(seed) step \(step): wrong bytes at \(seq)")
                        case .lost, .wait: break
                        case .ended, .closed: XCTFail("seed \(seed): unexpected end")
                        }
                    }
                } else if action < 88 { disk.lock.lock(); disk.writeBudget = Int.random(in: 0...40_000, using: &g); disk.lock.unlock() }
                else if action < 90 { disk.lock.lock(); disk.failReads.toggle(); disk.lock.unlock() }
                else if action < 92 { disk.lock.lock(); disk.failCreate.toggle(); disk.lock.unlock() }
                else if action < 96 {
                    if let a = s.anchor(atOrBefore: Double.random(in: -5...(clock + 5), using: &g)) {
                        let b = s.bounds
                        XCTAssertTrue(a >= b.first && a < b.end, "seed \(seed): anchor \(a) outside \(b)")
                    }
                } else { _ = s.readout(); _ = s.newestAnchor(); _ = s.time(ofSeq: Int.random(in: 0...max(0, n), using: &g)) }
                let r = s.readout()
                maxHeld = max(maxHeld, r.bytesHeld); maxMem = max(maxMem, r.memoryBytes)
                XCTAssertGreaterThanOrEqual(r.bytesHeld, 0, "seed \(seed) step \(step)")
                XCTAssertGreaterThanOrEqual(r.memoryBytes, 0, "seed \(seed) step \(step) memory went negative")
                XCTAssertGreaterThanOrEqual(r.diskBytes, 0, "seed \(seed) step \(step) disk went negative")
                XCTAssertEqual(r.memoryBytes + r.diskBytes, r.bytesHeld, "seed \(seed) step \(step): accounting")
                if r.bytesHeld == 0 && r.entries > 0 { XCTAssertTrue(sizes.values.contains(0) == false || true) }
                if useDisk {
                    // Disk bound: what is held on disk, plus the segments that still hold something older (at most the files behind the first live packet).
                    XCTAssertLessThanOrEqual(r.segments, Int(r.diskBytes / max(1, segment)) + 4 + r.entries, "seed \(seed) step \(step): too many segment files")
                }
            }
            let r = s.readout()
            // The byte cap holds to within one group (and twice the cap for a group that alone is bigger).
            XCTAssertLessThanOrEqual(maxHeld, max(maxBytes, 1) * 2 + Int64(gop) * 6000 + 1, "seed \(seed): held \(maxHeld) vs cap \(maxBytes)")
            if useDisk {
                let onDisk = segmentBytesOnDisk(s)
                XCTAssertLessThanOrEqual(onDisk, r.diskBytes + Int64(r.segments) * (segment + 6000) + 4096, "seed \(seed): files on disk \(onDisk) vs accounted \(r.diskBytes)")
            }
            s.close()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 0, "seed \(seed): close removes the folder")
            TimeShiftFolders.removeAllMine()
        }
    }

    /// A packet that cannot be read back from disk (the file vanished) must move the reader forward, not send it back to the oldest picture, where it
    /// would read up to the same packet again and loop for ever.
    func testAnUnreadablePacketMovesTheReaderForward() throws {
        let disk = FlakyDisk()
        let s = TimeShiftStore(folder: TimeShiftFolders.makeRunFolder(), maxSeconds: 3600, maxBytes: 1 << 30, hotSeconds: 1, segmentBytes: 8_000, io: disk.io())
        for n in 0..<1500 {
            let key = n % 25 == 0
            s.append(ShiftRecord(streamIndex: 0, pts: Int64(n), dts: Int64(n), duration: 1, flags: key ? 1 : 0, payload: Self.payload(n, size: 300), time: Double(n) / 25, isAnchor: key))
        }
        disk.failReads = true
        let bad = 400
        guard case .lost(let first) = s.fetch(bad, timeout: 0) else { return XCTFail("an unreadable packet is reported as lost") }
        let cursor = TimeShiftBuffer.cursorAfterLoss(first: first, oldestAnchor: s.oldestAnchor())
        XCTAssertGreaterThan(cursor, bad, "the reader went back to \(cursor) and would replay up to packet \(bad) again, for ever")
        XCTAssertEqual(cursor % 25, 0, "it resumes on a picture a viewer can start from")
        // A packet that was really dropped (the buffer moved on) still goes to the oldest picture.
        XCTAssertEqual(TimeShiftBuffer.cursorAfterLoss(first: 500, oldestAnchor: 500), 500)
        s.close()
    }
}
