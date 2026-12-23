import Foundation
import XCTest
@testable import Reel

/// The system's file event stream holds the watcher it reports to: a report that has just started can never find it freed.
final class HuntP6WatcherTests: XCTestCase {
    func testARunningStreamKeepsItsWatcherAndStopLetsItGo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-p6-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var watcher: LibraryWatcher? = LibraryWatcher { _ in }
        weak let held = watcher
        watcher?.start(paths: [folder.path], latency: 0.1)
        XCTAssertEqual(watcher?.isRunning, true)
        watcher = nil
        XCTAssertNotNil(held, "the stream holds the object its callback reads")
        held?.stop()
        let end = Date().addingTimeInterval(5)
        while held != nil, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertNil(held, "nothing is kept after stop")
    }
}
