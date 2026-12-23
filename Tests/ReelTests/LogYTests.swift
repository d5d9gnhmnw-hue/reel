import XCTest
@testable import Reel

/// Lane Y: the log's subsystem filter, Export Log… with its header, time range and file-name choice.
final class LogYTests: XCTestCase {
    private func lines() -> [LogLine] {
        let store = LogStore(capacity: 200)
        let now = Date()
        store.record(.error, "Video", "Video renderer failed", at: now.addingTimeInterval(-7200))
        store.record(.warning, "FFmpeg/matroska,webm", "Read error in '/Users/someone/Movies/Secret Film.mkv' at 4012", at: now.addingTimeInterval(-1800))
        store.record(.info, "Engine", "Opened Holiday.mp4 with the extended engine", at: now.addingTimeInterval(-300))
        store.record(.warning, "Network", "Could not load https://user:pw@cdn.example.com/a/b.m3u8?token=SECRET123&x=1#frag now", at: now.addingTimeInterval(-60))
        store.record(.debug, "FFmpeg/h264", "nal_unit_type: 1", at: now.addingTimeInterval(-30))
        return store.snapshot()
    }

    func testSubsystemFamiliesAndFilter() {
        let all = lines()
        XCTAssertEqual(LogFormat.families(in: all), ["Engine", "FFmpeg", "Network", "Video"])
        XCTAssertEqual(LogFormat.filter(all, level: .debug, subsystem: "FFmpeg", query: "").count, 2)
        XCTAssertEqual(LogFormat.filter(all, level: .debug, subsystem: "FFmpeg/h264", query: "").count, 1)
        XCTAssertEqual(LogFormat.filter(all, level: .warning, subsystem: "FFmpeg", query: "").count, 1)
        XCTAssertEqual(LogFormat.filter(all, level: .debug, subsystem: "Engine", query: "holiday").count, 1)
        XCTAssertEqual(LogFormat.filter(all, level: .debug, subsystem: "Video", query: "holiday").count, 0)
        XCTAssertEqual(LogFormat.filter(all, level: .debug, subsystem: nil, query: "").count, 5)
    }

    func testExportKeepsFileNamesOutByDefaultAndRedactsAddressSecretsAlways() {
        let now = Date()
        let off = LogExport.text(lines: lines(), level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: false, header: "Reel diagnostics\nVersion 1", now: now)
        XCTAssertTrue(off.hasPrefix("Reel diagnostics\nVersion 1\n"))
        for secret in ["Secret Film", "Holiday", "/Users/someone", "SECRET123", "user:pw", "frag", "b.m3u8"] { XCTAssertFalse(off.contains(secret), "\(secret) leaked:\n\(off)") }
        XCTAssertTrue(off.contains("cdn.example.com"))
        XCTAssertTrue(off.contains("file names left out"))
        let on = LogExport.text(lines: lines(), level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: true, header: "H", now: now)
        XCTAssertTrue(on.contains("/Users/someone/Movies/Secret Film.mkv") && on.contains("Holiday.mp4"))
        XCTAssertTrue(on.contains("file names included"))
        // Tokens never survive, with or without file names.
        for secret in ["SECRET123", "user:pw", "#frag"] { XCTAssertFalse(on.contains(secret), "\(secret) leaked") }
        XCTAssertTrue(on.contains("https://cdn.example.com/a/b.m3u8…"))
    }

    func testExportTimeRangeLevelSubsystemAndSearch() {
        let now = Date()
        let hour = LogExport.text(lines: lines(), level: .debug, subsystem: nil, query: "", range: .lastHour, includeFileNames: false, header: "H", now: now)
        XCTAssertFalse(hour.contains("Video renderer failed"))
        XCTAssertTrue(hour.contains("3 lines") || hour.contains("4 lines"), hour)
        let ten = LogExport.text(lines: lines(), level: .debug, subsystem: nil, query: "", range: .lastTenMinutes, includeFileNames: false, header: "H", now: now)
        XCTAssertTrue(ten.contains("3 lines"), ten)
        XCTAssertFalse(ten.contains("Read error"))
        let one = LogExport.text(lines: lines(), level: .warning, subsystem: "FFmpeg", query: "read", range: .all, includeFileNames: false, header: "H", now: now)
        XCTAssertTrue(one.contains("1 lines, level Warnings, subsystem FFmpeg, search \"read\""), one)
    }

    func testExportOfAFloodStaysBounded() {
        let store = LogStore(capacity: 4000)
        for i in 0..<200_000 { store.record(.warning, "Flood", "line \(i) " + String(repeating: "x", count: 900)) }
        let all = store.snapshot()
        XCTAssertEqual(all.count, 4000)
        let started = Date()
        let text = LogExport.text(lines: all, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: false, header: "H", now: Date())
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertLessThan(text.utf8.count, 4000 * (LogStore.maxMessageLength + 80) + 2000)
    }

    @MainActor
    func testFollowAndSubsystemOnTheViewModel() {
        let store = LogStore(capacity: 50)
        store.record(.warning, "Video", "a")
        store.record(.warning, "Audio", "b")
        let model = LogViewModel(store: store, defaults: MemoryDefaults())
        model.refresh(force: true)
        XCTAssertEqual(model.subsystems, ["Audio", "Video"])
        XCTAssertTrue(model.follows)
        model.subsystem = "Audio"
        XCTAssertEqual(model.lines.map(\.message), ["b"])
        model.isPaused = true
        store.record(.warning, "Audio", "c")
        model.refresh(force: false)
        XCTAssertEqual(model.lines.map(\.message), ["b"], "paused: new lines do not move the list")
        model.isPaused = false
        XCTAssertEqual(model.lines.map(\.message), ["b", "c"])
    }
}
