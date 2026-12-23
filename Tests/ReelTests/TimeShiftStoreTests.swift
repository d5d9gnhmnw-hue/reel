import XCTest
@testable import Reel

/// The rewind buffer's storage: span and byte caps, whole-group eviction, memory then disk, a disk that fills up, a seek storm at the cap.
final class TimeShiftStoreTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-shift-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
    }

    override func tearDownWithError() throws {
        TimeShiftFolders.baseOverride = nil
        try? FileManager.default.removeItem(at: base)
    }

    /// A packet whose payload says which packet it is, so a read can be checked byte for byte.
    static func record(_ n: Int, perSecond: Int = 25, gop: Int = 25, bytes: Int = 400) -> ShiftRecord {
        var payload = Data(count: bytes)
        payload.withUnsafeMutableBytes { $0.storeBytes(of: Int64(n), as: Int64.self) }
        for i in 8..<bytes { payload[i] = UInt8(truncatingIfNeeded: n &+ i) }
        let t = Double(n) / Double(perSecond)
        return ShiftRecord(streamIndex: 0, pts: Int64(n), dts: Int64(n), duration: 1, flags: n % gop == 0 ? 1 : 0, payload: payload, time: t, isAnchor: n % gop == 0)
    }

    static func number(_ record: ShiftRecord) -> Int { Int(record.payload.withUnsafeBytes { $0.load(as: Int64.self) }) }

    private func store(seconds: Double = 60, bytes: Int64 = 1 << 30, hot: Double = 2, segment: Int64 = 64 << 10, io: ShiftDiskIO = .real, disk: Bool = true) -> TimeShiftStore {
        TimeShiftStore(folder: disk ? TimeShiftFolders.makeRunFolder() : nil, maxSeconds: seconds, maxBytes: bytes, hotSeconds: hot, segmentBytes: segment, io: io)
    }

    private func fill(_ s: TimeShiftStore, count: Int) { for n in 0..<count { s.append(Self.record(n)) } }

    func testReadsBackEveryPacketFromMemoryAndFromDisk() throws {
        let s = store()
        fill(s, count: 500)                       // 20 s: the older part is on disk, the newest 2 s in memory
        let r = s.readout()
        XCTAssertGreaterThan(r.diskBytes, 0)
        XCTAssertGreaterThan(r.memoryBytes, 0)
        XCTAssertLessThan(r.memoryBytes, r.bytesHeld / 2, "only the hot window stays in memory")
        for n in stride(from: 0, to: 500, by: 7) {
            guard case .record(let rec) = s.fetch(n, timeout: 0) else { return XCTFail("packet \(n) missing") }
            XCTAssertEqual(Self.number(rec), n)
            XCTAssertEqual(rec.payload, Self.record(n).payload, "byte for byte")
        }
        s.close()
    }

    func testTheSpanCapDropsWholeGroupsAndTheStartIsAPictureToStartFrom() throws {
        let s = store(seconds: 10)
        fill(s, count: 25 * 40)                   // 40 s into a 10 s buffer
        let r = s.readout()
        XCTAssertGreaterThanOrEqual(r.seconds, 10)
        XCTAssertLessThan(r.seconds, 12.1, "10 s plus at most the group that straddles the cap")
        let first = try XCTUnwrap(s.oldestAnchor())
        XCTAssertEqual(first % 25, 0, "the buffer starts on a key picture")
        XCTAssertEqual(s.bounds.first, first, "nothing before the first anchor is kept")
        guard case .lost = s.fetch(first - 1, timeout: 0) else { return XCTFail("an old packet must be reported as dropped") }
        s.close()
    }

    func testTheByteCapHolds() throws {
        let s = store(seconds: 3600, bytes: 200_000)
        fill(s, count: 25 * 60)                   // 600 KB offered
        let r = s.readout()
        XCTAssertLessThanOrEqual(r.bytesHeld, 200_000 + 25 * 400, "at most the cap plus one group")
        XCTAssertGreaterThan(r.evictedPackets, 0)
        s.close()
    }

    func testSegmentFilesAreRemovedAsTheStartMovesOn() throws {
        let folder = try XCTUnwrap(TimeShiftFolders.makeRunFolder())
        let s = TimeShiftStore(folder: folder, maxSeconds: 6, maxBytes: 1 << 30, hotSeconds: 1, segmentBytes: 8_000)
        fill(s, count: 25 * 60)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertLessThan(names.count, 12, "about 8 s of 10 KB/s data in 8 KB segments, not all 60 s: \(names.count) files")
        XCTAssertGreaterThan(names.count, 0)
        s.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "closing removes the folder")
    }

    func testAClockJumpStartsANewEpochAndNeverJoinsTheOldPartToTheNew() throws {
        let s = store()
        fill(s, count: 100)
        for n in 0..<50 {
            var r = Self.record(n + 100_000)
            r.time = 5000 + Double(n) / 25
            r.isAnchor = n % 25 == 0
            s.append(r)
        }
        let r = s.readout()
        XCTAssertEqual(r.epochs, 1)
        XCTAssertGreaterThanOrEqual(r.startTime, 5000, "the old part is gone")
        XCTAssertNil(s.time(ofSeq: 3))
        s.close()
    }

    func testADiskThatFillsUpKeepsTheBufferGoingInMemoryWithAShorterReach() throws {
        var budget = 30_000          // bytes the pretend disk accepts
        let io = ShiftDiskIO(create: { _ in 99 }, write: { _, data, _ in if budget >= data.count { budget -= data.count; return true } else { return false } },
                             read: { _, size, _ in Data(count: size) }, close: { _ in }, remove: { _ in })
        let s = TimeShiftStore(folder: TimeShiftFolders.makeRunFolder(), maxSeconds: 3600, maxBytes: 1 << 30, hotSeconds: 1, segmentBytes: 1 << 20, memoryOnlyLimit: 100_000, io: io)
        fill(s, count: 25 * 60)
        let r = s.readout()
        XCTAssertTrue(r.diskFailed)
        XCTAssertLessThanOrEqual(r.memoryBytes, 100_000 + 25 * 400, "memory stays bounded when the disk refuses")
        XCTAssertGreaterThan(r.seconds, 3, "the newest part is still there")
        XCTAssertNotNil(s.newestAnchor())
        guard case .record = s.fetch(s.bounds.end - 1, timeout: 0) else { return XCTFail("the newest packet must be readable") }
        s.close()
    }

    func testASeekStormAtTheCapNeverReturnsTheWrongPacketOrCrashes() throws {
        let s = store(seconds: 6, hot: 1, segment: 20_000)
        let writer = Thread { for n in 0..<(25 * 90) { s.append(Self.record(n)); if n % 50 == 0 { usleep(1000) } } }
        let failures = NSLock(); var bad = 0, reads = 0
        let group = DispatchGroup()
        writer.start()
        for worker in 0..<4 {
            group.enter()
            DispatchQueue.global().async {
                var rng = SystemRandomNumberGenerator()
                let end = Date().addingTimeInterval(4)
                while Date() < end {
                    let target = Double.random(in: 0...90, using: &rng)
                    guard let seq = s.anchor(atOrBefore: target) else { continue }
                    var at = seq
                    for _ in 0..<60 {
                        switch s.fetch(at, timeout: 0) {
                        case .record(let r):
                            failures.lock(); reads += 1; if Self.number(r) != at || r.payload != Self.record(at).payload { bad += 1 }; failures.unlock()
                            at += 1
                        case .lost(let first): at = first
                        default: break
                        }
                    }
                }
                _ = worker
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(bad, 0, "a read always returns exactly the packet asked for (\(reads) reads)")
        XCTAssertGreaterThan(reads, 1000)
        s.close()
    }

    func testReadersWaitForNewPacketsAndWakeWhenTheyArrive() throws {
        let s = store()
        let got = expectation(description: "a late packet is delivered")
        DispatchQueue.global().async {
            if case .record(let r) = s.fetch(0, timeout: 5) { XCTAssertEqual(Self.number(r), 0); got.fulfill() }
        }
        Thread.sleep(forTimeInterval: 0.2)
        s.append(Self.record(0))
        wait(for: [got], timeout: 5)
        s.end(code: 0)
        guard case .ended(let code) = s.fetch(1, timeout: 1) else { return XCTFail("the end must be reported") }
        XCTAssertEqual(code, 0)
        s.close()
    }

    func testClosingWakesWaitingReaders() throws {
        let s = store()
        let woke = expectation(description: "closed")
        DispatchQueue.global().async { if case .closed = s.fetch(0, timeout: 30) { woke.fulfill() } }
        Thread.sleep(forTimeInterval: 0.2)
        s.close()
        wait(for: [woke], timeout: 5)
    }

    // MARK: Folders

    func testRunFoldersAreSweptWhenTheirProcessIsGoneAndRemovedAtQuit() throws {
        let mine = try XCTUnwrap(TimeShiftFolders.makeRunFolder())
        // A process that has exited: its folder is a crash leftover.
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/true"); try p.run(); p.waitUntilExit()
        let stale = TimeShiftFolders.base.appendingPathComponent("run-\(p.processIdentifier)-deadbeef")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data(count: 10).write(to: stale.appendingPathComponent("seg-000001.bin"))
        let foreign = TimeShiftFolders.base.appendingPathComponent("not-ours")        // never touched
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        XCTAssertEqual(TimeShiftFolders.sweepStale(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path), "a running process's folder stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
        let mode = (try FileManager.default.attributesOfItem(atPath: mine.path)[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(mode & 0o077, 0, "the folder is private to the owner")
        TimeShiftFolders.removeAllMine()
        XCTAssertFalse(FileManager.default.fileExists(atPath: mine.path))
    }

    func testAFolderOlderThanTwoDaysGoesEvenIfItsPidIsAlive() throws {
        let old = TimeShiftFolders.base.appendingPathComponent("run-1-aaaaaaaa")      // pid 1 is always alive
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        XCTAssertEqual(TimeShiftFolders.sweepStale(), 0, "recent: kept")
        XCTAssertEqual(TimeShiftFolders.sweepStale(now: Date().addingTimeInterval(3 * 86_400)), 1)
    }

    func testTheChoiceDefaultsToFiveMinutesAndStoresOffAndTheOthers() {
        let settings = TimeShiftSettings(defaults: MemoryDefaults())
        XCTAssertEqual(settings.choice, .five)
        for c in TimeShiftChoice.allCases { settings.choice = c; XCTAssertEqual(settings.choice, c) }
        XCTAssertEqual(TimeShiftSettings.byteCap(freeBytes: 100 << 30), 2 << 30)
        XCTAssertEqual(TimeShiftSettings.byteCap(freeBytes: 400 << 20), 256 << 20)
    }
}
