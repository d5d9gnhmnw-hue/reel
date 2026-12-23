import CryptoKit
import XCTest
@testable import Reel

/// Lane G (damage tolerance) meeting lane L (Edit Details, Library posters, the log window): a damaged file is refused for editing
/// with one plain sentence and is never altered; damage notices reach the log, a few lines at most however much is skipped.
final class IntegrationGLTests: XCTestCase {
    private func folder() throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("gl-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func leftovers(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.contains("reel-edit") }
    }

    /// The edit must refuse, say why in a plain sentence that ends with the promise, and leave the file byte for byte as it was.
    private func assertRefused(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try sha(url)
        XCTAssertThrowsError(try MetadataWriter.prepare(url: url, changes: [("title", "Changed")], cover: .keep), "\(url.lastPathComponent) must be refused", file: file, line: line) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.hasSuffix("The file was not changed."), "reason: \(text)", file: file, line: line)
            XCTAssertFalse(text.contains("Cannot allocate") || text.contains("Invalid data") || text.contains("libav"), "reason must be plain: \(text)", file: file, line: line)
        }
        XCTAssertEqual(try sha(url), before, "the original must be untouched", file: file, line: line)
        XCTAssertEqual(leftovers(url.deletingLastPathComponent()), [], file: file, line: line)
    }

    private func damaged(_ source: URL, as name: String, keep fraction: Double) throws -> URL {
        let url = try folder().appendingPathComponent(name)
        let data = try Data(contentsOf: source)
        try data.prefix(Int(Double(data.count) * fraction)).write(to: url)
        return url
    }

    func testFileCutShortIsRefusedWithAPlainReason() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let flac = try Fixtures.make("gl-cut.flac", ["-vn", "-c:a", "flac"], seconds: 8)
        try assertRefused(damaged(flac, as: "cut.flac", keep: 0.5))
        let mkv = try Fixtures.make("gl-cut.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "15", "-c:a", "aac", "-pix_fmt", "yuv420p"], seconds: 8)
        try assertRefused(damaged(mkv, as: "cut.mkv", keep: 0.5))
        let mp3 = try Fixtures.make("gl-cut.mp3", ["-vn", "-c:a", "libmp3lame"], seconds: 8)
        try assertRefused(damaged(mp3, as: "cut.mp3", keep: 0.5))
    }

    func testFileThatCannotBeReadIsRefusedWithAPlainReason() throws {
        let dir = try folder()
        let garbage = dir.appendingPathComponent("garbage.mkv")
        try Data((0..<4096).map { UInt8(($0 &* 31 &+ 7) & 0xFF) }).write(to: garbage)
        try assertRefused(garbage)
        let empty = dir.appendingPathComponent("empty.mp4")
        try Data().write(to: empty)
        try assertRefused(empty)
    }

    func testAHealthyFileIsStillEdited() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        for (name, args) in [("gl-ok.flac", ["-vn", "-c:a", "flac"]), ("gl-ok.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-pix_fmt", "yuv420p"]),
                             ("gl-ok.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-pix_fmt", "yuv420p"]), ("gl-ok.mp3", ["-vn", "-c:a", "libmp3lame"])] {
            let url = try folder().appendingPathComponent(name)
            try FileManager.default.copyItem(at: Fixtures.make(name, args, seconds: 8), to: url)
            let prepared = try MetadataWriter.prepare(url: url, changes: [("title", "Fine")], cover: .keep)
            try MetadataWriter.commit(prepared)
            XCTAssertEqual(MediaDetails.load(url)?.tag("title"), "Fine", name)
        }
    }

    // MARK: Log

    func testDamageNoticesReachTheLogAsWarningsAndCannotFloodIt() {
        let store = LogStore(capacity: 4000)
        let counter = DamageCounter(log: store)
        for _ in 0..<50_000 { counter.addVideo() }
        for _ in 0..<20_000 { counter.addAudio() }
        for _ in 0..<5_000 { counter.addRead() }
        let lines = store.snapshot()
        XCTAssertFalse(lines.isEmpty, "damage must be logged")
        XCTAssertTrue(lines.allSatisfy { $0.level == .warning }, "damage notices are warnings")
        XCTAssertLessThanOrEqual(lines.count, 40, "75,000 skips must stay a handful of lines, got \(lines.count)")
        XCTAssertTrue(lines.contains { $0.message.contains("picture") })
        XCTAssertTrue(lines.contains { $0.message.contains("sound") })
        XCTAssertTrue(lines.contains { $0.message.contains("unreadable") })
        XCTAssertTrue(lines.contains { $0.message.contains("10,000") || $0.message.contains("10000") }, "milestones carry the running total")
        XCTAssertTrue(lines.allSatisfy { !$0.message.contains("/") }, "no paths in damage lines")
    }

    func testManyDamagedFilesTogetherCannotFloodTheLogEither() {
        let store = LogStore(capacity: 4000)
        let gate = DamageLogGate()
        for _ in 0..<500 { DamageCounter(log: store, gate: gate).addVideo() }      // 500 files with one bad picture each
        XCTAssertLessThanOrEqual(store.count, 45, "500 damaged files made \(store.count) lines")
        XCTAssertTrue(store.snapshot().last?.message.contains("left out") == true, "the log says that notices were left out")
        // A new window opens the gate again.
        XCTAssertEqual(gate.admit(now: Date().addingTimeInterval(120)), .yes)
    }

    func testOneSkippedPictureLogsOneLine() {
        let store = LogStore(capacity: 100)
        let counter = DamageCounter(log: store)
        counter.addVideo()
        XCTAssertEqual(store.snapshot().count, 1)
        counter.setNote("The AVI index is damaged; playing without it (seeking is approximate)")
        XCTAssertEqual(store.snapshot().count, 2)
        XCTAssertEqual(store.snapshot().last?.level, .warning)
    }

    // MARK: Accessibility walk

    // The accessibility walk reads the tree from a second process (AccessibilityDump.childWalk).

    // MARK: Paused energy (the stall monitor)

    private final class Rate: @unchecked Sendable {
        private let lock = NSLock()
        private var rate: Double
        private var base = 0.0
        private var since = ProcessInfo.processInfo.systemUptime
        init(_ rate: Double) { self.rate = rate }
        var current: Double { lock.withLock { rate } }
        func read() -> Double { lock.withLock { base + (ProcessInfo.processInfo.systemUptime - since) * rate } }
        func set(_ new: Double) {
            lock.withLock {
                let now = ProcessInfo.processInfo.systemUptime
                base += (now - since) * rate; since = now; rate = new
            }
        }
    }

    private final class Fired: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    private func wait(_ seconds: Double, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Measured before the fix with `--corpus-one` on an extended-engine file: 20 wake-ups a second while paused (the monitor polled every
    /// 50 ms for ever). A paused renderer with nothing waiting needs no looking at.
    func testStallMonitorSleepsWhilePausedWithNothingWaitingAndWakesForWork() {
        let clock = Rate(0)
        let monitor = StallMonitor(window: 0.2, clock: { clock.read() }, rate: { clock.current })
        defer { monitor.stop() }
        wait(1) { monitor.isIdle }
        XCTAssertTrue(monitor.isIdle, "paused with nothing waiting must suspend the timer")
        // An enqueue that waits wakes it again.
        let fired = Fired()
        monitor.begin(presentation: -1000) { fired.set() }
        XCTAssertFalse(monitor.isIdle)
        // Play: a stalled enqueue is found promptly after the rate change is announced.
        clock.set(1)
        monitor.wake()
        wait(2) { fired.isSet }
        XCTAssertTrue(fired.isSet, "a stalled enqueue after play was not probed")
        // Nothing waiting and paused again: back to sleep.
        _ = monitor.end()
        clock.set(0)
        wait(1) { monitor.isIdle }
        XCTAssertTrue(monitor.isIdle)
    }

    func testStallMonitorKeepsWatchingWhileTheClockRuns() {
        let clock = Rate(1)
        let monitor = StallMonitor(window: 0.2, clock: { clock.read() }, rate: { clock.current })
        defer { monitor.stop() }
        wait(0.5) { monitor.isIdle }
        XCTAssertFalse(monitor.isIdle, "a playing renderer is never left unwatched")
    }

    /// Exact, per monitor (the process-wide `live` count cannot be exact, see the next test): a monitor that is suspended and then
    /// stopped has let go of its timer at once, and the monitor itself is freed when its owner lets it go.
    func testStoppedMonitorReleasesItsTimerEvenWhileSuspended() {
        weak var weakMonitor: StallMonitor?
        do {
            let clock = Rate(0)
            let monitor = StallMonitor(window: 0.2, clock: { clock.read() }, rate: { clock.current })
            weakMonitor = monitor
            wait(10) { monitor.isIdle }
            XCTAssertTrue(monitor.isIdle)
            XCTAssertFalse(monitor.hasReleasedItsTimer)
            monitor.stop()
            XCTAssertTrue(monitor.hasReleasedItsTimer, "stop() while the timer is suspended must still let the timer go")
        }
        // The timer's handler may still be on its way out, holding the monitor for a moment on its own queue: wait for that, not a fixed time.
        wait(10) { weakMonitor == nil }
        XCTAssertNil(weakMonitor, "the stopped monitor was freed with its owner")
    }

    /// Why the old strict equality on `StallMonitor.live` could fail once in a while: it counts every monitor of the process, so an
    /// engine from an earlier test that lets go of its own monitor between the two reads lowers the count by one.
    func testLiveCountMovesWhenANeighbourReleasesItsMonitor() {
        var neighbour: StallMonitor? = StallMonitor(window: 0.2, clock: { 0 })
        let before = StallMonitor.live.value
        neighbour = nil            // what an engine from the test before does, on its own queue, at any moment
        XCTAssertEqual(StallMonitor.live.value, before - 1)
        _ = neighbour
    }
}
