import AppKit
import Observation
import XCTest
@testable import Reel

/// Audit findings 17 (work while nothing changes) and 21 (file checks while a view is drawn).
@MainActor
final class HuntF2IdleTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private final class Count: @unchecked Sendable { var value = 0 }

    /// How many of `steps` changes of the clock make whoever read `read` draw again.
    private func redraws(_ model: PlayerModel, steps: Int, from start: Double, _ read: @escaping @MainActor () -> Void) -> Int {
        let count = Count()
        for i in 1...steps {
            withObservationTracking { read() } onChange: { count.value += 1 }
            model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: start + Double(i) / 30, duration: 600)
        }
        return count.value
    }

    func testTheMenusChapterAndBookmarkStateDoNotFollowEveryTickOfTheClock() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.chapters = [ChapterInfo(start: 0, end: 100, title: "A"), ChapterInfo(start: 100, end: 600, title: "B")]
        model.bookmarks = [Bookmark(time: 200, name: "x")]
        model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: 201, duration: 600)
        model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: 10, duration: 600)
        let chapters = redraws(model, steps: 90, from: 10) { _ = model.currentChapterIndex }
        model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: 201, duration: 600)
        let bookmark = redraws(model, steps: 90, from: 201) { _ = model.bookmarkAtPlayhead }
        print("F2 17: 90 clock ticks redraw the chapter rows \(chapters) times, the bookmarks menu \(bookmark) times")
        XCTAssertEqual(chapters, 0)
        XCTAssertLessThanOrEqual(bookmark, 0)
        // And they still change when they should.
        model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: 50, duration: 600)
        XCTAssertEqual(model.currentChapterIndex, 0)
        XCTAssertNil(model.bookmarkAtPlayhead)
        model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: 210, duration: 600)
        XCTAssertEqual(model.currentChapterIndex, 1)
        XCTAssertEqual(model.bookmarkAtPlayhead?.time, 200)
        model.isScrubbing = true
        model.scrubTime = 20
        XCTAssertEqual(model.currentChapterIndex, 0, "a drag is followed")
        XCTAssertNil(model.bookmarkAtPlayhead)
        model.isScrubbing = false
        XCTAssertEqual(model.currentChapterIndex, 1)
        model.bookmarks = []
        XCTAssertNil(model.bookmarkAtPlayhead)
        model.chapters = []
        XCTAssertNil(model.currentChapterIndex)
    }

    func testSyncedLyricsChangeOnlyWhenTheLineDoes() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.music.lyrics = Lyrics.parse("[00:01.00]one\n[00:20.00]two\n")
        model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: 5, duration: 600)
        let n = redraws(model, steps: 90, from: 5) { _ = model.lyricLine }
        print("F2 17: 90 clock ticks redraw the synced lyrics \(n) times")
        XCTAssertEqual(n, 0)
        model.showSampleReadouts(statistics: PlaybackStatistics(engine: .native), system: nil, time: 25, duration: 600)
        XCTAssertEqual(model.lyricLine, 1)
        model.music.lyrics = nil
        XCTAssertNil(model.lyricLine)
    }

    func testTheSleepTimerWakesOnceASecondUntilTheEndIsNear() {
        var clock = Date(timeIntervalSince1970: 1000)
        let window = EndOfPlaylistActionTests.Window()
        let timer = SleepTimer(now: { clock }, targets: { [window] })
        defer { timer.cancel() }
        timer.start(.minutes(15), in: window)
        XCTAssertEqual(timer.tickerInterval ?? 0, 1, accuracy: 0.001)
        clock += 15 * 60 - 65; timer.tick()
        XCTAssertEqual(timer.tickerInterval ?? 0, 1, accuracy: 0.001)
        clock += 4; timer.tick()
        XCTAssertEqual(timer.tickerInterval ?? 0, 0.1, accuracy: 0.001, "the warning and the fade need the fast timer")
        clock += 6; timer.tick()
        timer.keepWatching()
        timer.tick()
        XCTAssertEqual(timer.tickerInterval ?? 0, 1, accuracy: 0.001)
    }

    func testStatisticsAreNotSampledForAnEmptyWindow() {
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs)
        model.showsStatistics = true
        defer { model.showsStatistics = false }
        let first = model.statisticsSampleCount
        spin(2.2)
        print("F2 17: \(model.statisticsSampleCount - first) statistics samples in 2.2 s with nothing open")
        XCTAssertEqual(model.statisticsSampleCount, first)
    }

    func testTheDisplayWatcherStopsForACoveredWindow() throws {
        _ = NSApplication.shared
        func window(_ rect: NSRect, _ level: NSWindow.Level) -> NSWindow {
            let w = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.level = level
            w.orderFrontRegardless()
            return w
        }
        func pump(_ seconds: Double, until: () -> Bool = { false }) {
            let deadline = Date().addingTimeInterval(seconds)
            while !until(), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                if let e = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
            }
        }
        let below = window(NSRect(x: 300, y: 300, width: 200, height: 150), .floating)
        defer { below.close() }
        pump(3) { below.occlusionState.contains(.visible) }
        try reelSkipUnless(below.occlusionState.contains(.visible), "the window server reports no window as visible (locked screen) [once more alone: HuntF2IdleTests/testTheDisplayWatcherStopsForACoveredWindow]")
        let watcher = HDRDisplayWatcher(pollInterval: 0.05)
        watcher.attach(below)
        pump(0.5) { watcher.pollTicks >= 3 }
        XCTAssertGreaterThanOrEqual(watcher.pollTicks, 3, "it polls while the window can be seen")
        let above = window(NSRect(x: 250, y: 250, width: 320, height: 280), .statusBar)
        defer { above.close() }
        pump(5) { !below.occlusionState.contains(.visible) }
        try reelSkipUnless(!below.occlusionState.contains(.visible), "the window server did not report the cover [once more alone: HuntF2IdleTests/testTheDisplayWatcherStopsForACoveredWindow]")
        pump(0.3)
        let covered = watcher.pollTicks
        pump(1)
        print("F2 17: \(watcher.pollTicks - covered) display polls in 1 s behind another window (0.05 s interval)")
        XCTAssertEqual(watcher.pollTicks, covered, "no polling while covered")
        above.orderOut(nil)
        pump(5) { watcher.pollTicks >= covered + 3 }
        XCTAssertGreaterThanOrEqual(watcher.pollTicks, covered + 3, "it starts again when the window is uncovered")
    }

    // MARK: 21

    func testNoViewBodyAsksTheFileSystemAboutTheVideo() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Views")
        for name in ["PlayerRootView.swift", "MediaInfoView.swift", "StreamToNetworkSheet.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            for call in ["FileManager.default.fileExists", "resourceValues(forKeys", "DiscDetector.detect"] { XCTAssertFalse(text.contains(call), "\(name): \(call)") }
        }
    }
}
