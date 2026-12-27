import XCTest
@testable import Reel

/// Lane FH2B: the file of unsent reports, damaged or foreign.
final class HuntFH2BOutboxTests: XCTestCase {
    private func peak() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss   // bytes on macOS
    }

    /// Something else wrote 1.5 GB where the unsent reports lie: the file is not taken into memory to find that out.
    func testAnEnormousFileOfUnsentReportsIsNotReadIntoMemory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fh2b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("unsent.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 3 << 29)   // sparse: no room on disk is used
        try handle.close()
        let before = peak()
        let outbox = PlexOutbox(folder: folder)
        XCTAssertEqual(outbox.all, [])
        XCTAssertLessThan(peak() - before, 200 << 20, "the whole file was read")
    }

    /// A file of ordinary size is still read.
    func testAnOrdinaryFileIsStillRead() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fh2b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = PlexOutbox(folder: folder)
        first.put(server: "s", item: "1", session: "a", state: "paused", place: 12, length: 100, when: Date(), ended: false, continuing: false)
        first.save()
        let second = PlexOutbox(folder: folder)
        XCTAssertEqual(second.all.map(\.place), [12])
        XCTAssertEqual(second.all.map(\.state), ["stopped"])
    }
}
