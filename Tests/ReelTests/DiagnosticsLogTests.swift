import XCTest
@testable import Reel

final class LogStoreTests: XCTestCase {
    func testRingIsBoundedAndOrdered() {
        let store = LogStore(capacity: 50)
        for i in 0..<500 { store.record(.warning, "T", "line \(i)") }
        let lines = store.snapshot()
        XCTAssertEqual(lines.count, 50)
        XCTAssertEqual(lines.first?.message, "line 450")
        XCTAssertEqual(lines.last?.message, "line 499")
        XCTAssertEqual(store.dropped, 450)
        store.clear()
        XCTAssertEqual(store.count, 0)
        XCTAssertEqual(store.dropped, 0)
    }

    func testConcurrentRecording() {
        let store = LogStore(capacity: 100)
        DispatchQueue.concurrentPerform(iterations: 8) { t in for i in 0..<2000 { store.record(.info, "T\(t)", "m \(i)") } }
        XCTAssertEqual(store.count, 100)
        XCTAssertEqual(store.dropped, 16_000 - 100)
        let ids = store.snapshot().map(\.id)
        XCTAssertEqual(ids, ids.sorted())
    }

    func testLongMessagesAreCut() {
        let store = LogStore(capacity: 5)
        store.record(.error, "T", String(repeating: "x", count: 5000))
        XCTAssertLessThanOrEqual(store.snapshot()[0].message.count, LogStore.maxMessageLength + 1)
    }

    func testFilterByLevelAndSearch() {
        let store = LogStore(capacity: 10)
        store.record(.error, "Engine", "bad")
        store.record(.info, "Engine", "fine")
        store.record(.debug, "Net", "chatty")
        let all = store.snapshot()
        XCTAssertEqual(LogFormat.filter(all, level: .warning, query: "").count, 1)
        XCTAssertEqual(LogFormat.filter(all, level: .debug, query: "").count, 3)
        XCTAssertEqual(LogFormat.filter(all, level: .debug, query: "NET").count, 1)
        XCTAssertEqual(LogFormat.filter(all, level: .debug, query: "zzz").count, 0)
    }

    func testPathsReducedUnlessDebug() {
        let line = LogLine(id: 0, time: Date(), level: .error, subsystem: "T", message: "Could not open '/Users/someone/Movies/A Film.mkv' and /Volumes/X/dir/other.mp4 at ~/Desktop/c.mov")
        let reduced = LogFormat.message(of: line, level: .warning)
        XCTAssertEqual(reduced, "Could not open 'A Film.mkv' and other.mp4 at c.mov")
        XCTAssertFalse(reduced.contains("/Users"))
        XCTAssertTrue(LogFormat.message(of: line, level: .debug).contains("/Users/someone"))
    }

    func testWebAddressesLoseTheirPathAndQuery() {
        let reduced = LogRedaction.reducePaths("failed https://host.example/secret/path/video.mp4?token=abc123 here")
        XCTAssertEqual(reduced, "failed https://host.example/… here")
        XCTAssertEqual(LogRedaction.reducePaths("plain text without slashes"), "plain text without slashes")
        XCTAssertEqual(LogRedaction.reducePaths("a 16/9 ratio and 1/2"), "a 16/9 ratio and 1/2")
    }

    func testLevelMapping() {
        XCTAssertEqual(LogLevel.fromFFmpeg(16), .error)
        XCTAssertEqual(LogLevel.fromFFmpeg(24), .warning)
        XCTAssertEqual(LogLevel.fromFFmpeg(32), .info)
        XCTAssertEqual(LogLevel.fromFFmpeg(48), .debug)
    }

    func testSharedStoreReceivesAppNotices() {
        let before = LogStore.shared.generation
        Reel.NSLog("%@", "Reel: test notice from the log tests")
        XCTAssertGreaterThan(LogStore.shared.generation, before)
    }

    @MainActor
    func testDiagnosticReportHasNoFileNames() throws {
        let store = LogStore(capacity: 10)
        store.record(.error, "T", "x")
        let report = DiagnosticReport.text(preferences: Preferences(defaults: MemoryDefaults()), store: store)
        XCTAssertTrue(report.contains("Reel"))
        XCTAssertTrue(report.contains("FFmpeg"))
        XCTAssertFalse(report.contains(".mkv"))
        XCTAssertFalse(report.contains(NSHomeDirectory()))
    }

    @MainActor
    func testChangedSettingsAppearInReport() {
        let defaults = MemoryDefaults()
        let preferences = Preferences(defaults: defaults)
        let plain = DiagnosticReport.text(preferences: preferences, store: LogStore(capacity: 2))
        preferences.autoAdvance.toggle()
        let changed = DiagnosticReport.text(preferences: preferences, store: LogStore(capacity: 2))
        XCTAssertNotEqual(plain, changed)
    }
}
