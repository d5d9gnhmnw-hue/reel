import XCTest
@testable import Reel

/// How much a disk could free up is answered by a service of macOS, which can take ten seconds while Time Machine backs up. Asked on the main thread at every
/// open, it held up the whole window for as long (seen in the random-action soak of Dec 23 2026).
@MainActor
final class HuntM9FreeSpaceTests: XCTestCase {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        func up() { lock.lock(); asked += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return asked }
    }

    /// A film on a disk needs no rewind buffer: nothing is asked about the disk's free space when it opens.
    func testOpeningAFileAsksNothingAboutTheFreeSpace() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try Fixtures.make("m9-space.mkv", P8.film, seconds: 5)
        let usual = TimeShiftSettings.freeSpace, count = Count()
        defer { TimeShiftSettings.freeSpace = usual }
        TimeShiftSettings.freeSpace = { _ in count.up(); return 8 << 30 }
        let model = P8.model()
        await P8.open(film, in: model)
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(count.value, 0)
        model.close()
        XCTAssertNotNil(ShiftPolicy.fromSettings())
        XCTAssertGreaterThan(count.value, 0, "a stream still asks")
    }

    /// The figure is the space that is really free, which the file system knows at once.
    func testTheFreeSpaceIsTheOneTheFileSystemStates() throws {
        let folder = FileManager.default.temporaryDirectory
        var disk = statfs()
        XCTAssertEqual(statfs(folder.path, &disk), 0)
        let free = Double(disk.f_bavail) * Double(disk.f_bsize), told = Double(try XCTUnwrap(TimeShiftSettings.freeSpace(folder)))
        XCTAssertEqual(told, free, accuracy: max(1e9, free * 0.1))
    }

    /// Only a conversion, which runs in the background and may need all there is, asks the slow way.
    func testNothingElseAsksTheSlowWay() throws {
        let files = FileManager.default.enumerator(at: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel"), includingPropertiesForKeys: nil)!
        var asking: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            if try String(contentsOf: file, encoding: .utf8).contains("volumeAvailableCapacityForImportantUsage") { asking.append(file.lastPathComponent) }
        }
        XCTAssertEqual(asking, ["MediaConverter.swift"])
    }
}
