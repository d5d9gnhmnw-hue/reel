import XCTest
@testable import Reel

/// Hunt X6, area 1: the rewind buffer on a disk that really fills up (a 6 MB disk image in the test's own scratch folder; detached afterwards).
final class BugHuntX6DiskFullTests: XCTestCase {
    private func run(_ args: [String]) -> (Int32, String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testAFullDiskKeepsTheBufferGoingInMemoryAndCleansUp() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("x6-small-disk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let image = base.appendingPathComponent("small.dmg"), mount = base.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let made = run(["create", "-size", "6m", "-fs", "HFS+", "-volname", "X6Small", "-ov", image.path])
        try reelSkipUnless(made.0 == 0, "cannot make a disk image here: \(made.1)")
        let attached = run(["attach", image.path, "-mountpoint", mount.path, "-nobrowse", "-noverify", "-noautoopen"])
        try reelSkipUnless(attached.0 == 0, "cannot attach: \(attached.1)")
        defer { _ = run(["detach", mount.path, "-force"]); try? FileManager.default.removeItem(at: base) }
        let folder = mount.appendingPathComponent("shift")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let store = TimeShiftStore(folder: folder, maxSeconds: 3600, maxBytes: 1 << 30, hotSeconds: 1, segmentBytes: 512 * 1024, memoryOnlyLimit: 12 << 20)
        let payload = Data(repeating: 0x5A, count: 100_000)
        let total = 400                                // 40 MB offered to a 6 MB disk
        for n in 0..<total {
            let key = n % 25 == 0
            store.append(ShiftRecord(streamIndex: 0, pts: Int64(n), dts: Int64(n), duration: 1, flags: key ? 1 : 0, payload: payload, time: Double(n) / 25, isAnchor: key))
        }
        let r = store.readout()
        print("X6 disk full: failed=\(r.diskFailed) held=\(r.bytesHeld) memory=\(r.memoryBytes) disk=\(r.diskBytes) entries=\(r.entries) evicted=\(r.evictedPackets)")
        XCTAssertTrue(r.diskFailed, "the full disk is reported")
        XCTAssertLessThanOrEqual(r.bytesHeld, (12 << 20) + r.diskBytes + 200_000, "the buffer outgrew its memory-only limit")
        XCTAssertGreaterThan(r.entries, 20, "almost nothing is left to rewind into")
        // The newest packet is readable and the oldest one that is left reads back intact.
        if case .record(let rec) = store.fetch(total - 1, timeout: 0) { XCTAssertEqual(rec.payload.count, payload.count) } else { XCTFail("newest packet unreadable") }
        if let oldest = store.oldestAnchor(), case .record(let rec) = store.fetch(oldest, timeout: 0) { XCTAssertEqual(rec.payload, payload) } else { XCTFail("oldest kept packet unreadable") }
        store.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "the folder is removed when the buffer closes")
    }
}
