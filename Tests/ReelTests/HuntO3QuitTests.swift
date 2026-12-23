import XCTest
@testable import Reel

/// Lane O3, check of the lane: Quit while a recording of a file is being saved, two recordings with one title, and the Conversions window.
@MainActor
final class HuntO3QuitTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!
    private var savedRunner: (@Sendable (ConversionJob.Snapshot, MediaConverter) throws -> ConvertResult)!
    private var replies: [Bool] = []

    private final class Count: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        scratch = try X5.scratch("o3quit")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ExportPreferences.shared.chooseRecordingFolder(folder)
        savedRunner = ConversionQueue.shared.runner
        replies = []
        closeConversionsWindow()
    }

    override func tearDownWithError() throws {
        ConversionQueue.shared.cancelAllAndWait()
        spin(1) { !ConversionQueue.shared.hasActive }
        ConversionQueue.shared.clearFinished()
        ConversionQueue.shared.runner = savedRunner
        closeConversionsWindow()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func closeConversionsWindow() { for w in NSApp.windows where w.title == "Conversions" { w.close() } }
    private var conversionsWindowIsUp: Bool { NSApp.windows.contains { $0.title == "Conversions" && $0.isVisible } }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func video(_ path: String, seconds: Int = 12) throws -> URL {
        let url = scratch.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }
    }

    private func recording(_ url: URL) throws -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(url)
        spin(15) { model.status == .ready && model.isPlaying }
        model.seek(to: 2)
        spin(5) { model.currentTime >= 2 && model.isPlaying }
        RecordingRegistry.shared.start(model)
        spin(5) { RecordingRegistry.shared.isRecording(model) }
        spin(2)
        return model
    }

    private func slowCopies(_ seconds: Double, started: Count) {
        ConversionQueue.shared.runner = { _, converter in
            started.add()
            Thread.sleep(forTimeInterval: seconds)
            return try converter.run()
        }
    }

    // MARK: Quit

    func testQuitWhileACopyRunsWaitsForItWithoutBlockingOrStartingAgain() throws {
        let started = Count()
        slowCopies(3, started: started)
        let model = try recording(try video("Film.mp4"))
        defer { model.shutdown() }
        RecordingRegistry.shared.stop(model)
        spin(3) { started.value == 1 }
        let job = try XCTUnwrap(ConversionQueue.shared.runningJob)
        QuitSaving.shared.reply = { self.replies.append($0) }
        let began = Date()
        let answer = AppDelegate().applicationShouldTerminate(NSApp)
        XCTAssertEqual(answer, .terminateLater)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "Quit must not block the main thread while the copy is made")
        XCTAssertFalse(job.interrupt.isCancelled, "a running copy goes on")
        let panel = try XCTUnwrap(QuitSaving.shared.panel)
        XCTAssertTrue(panel.isVisible)
        let size = panel.frame.size
        spin(0.5)
        XCTAssertEqual(panel.frame.size, size)
        XCTAssertEqual(replies, [])
        spin(30) { !self.replies.isEmpty }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(job.state, .finished)
        XCTAssertEqual(started.value, 1, "the copy was not started a second time")
        XCTAssertEqual(files.count, 1)
        XCTAssertNil(QuitSaving.shared.panel)
    }

    func testQuitDuringARecordingQueuesItAndLeavesWhenItIsSaved() throws {
        let started = Count()
        slowCopies(1.5, started: started)
        let model = try recording(try video("Film.mp4"))
        defer { model.shutdown() }
        QuitSaving.shared.reply = { self.replies.append($0) }
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertFalse(conversionsWindowIsUp)
        spin(30) { !self.replies.isEmpty }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(files.count, 1)
    }

    func testQuitNowLeavesAtOnceAndKeepReelOpenLetsTheCopyFinish() throws {
        let started = Count()
        slowCopies(2, started: started)
        let model = try recording(try video("Film.mp4"))
        defer { model.shutdown() }
        QuitSaving.shared.reply = { self.replies.append($0) }
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp), .terminateLater)
        QuitSaving.shared.keepOpen()
        XCTAssertEqual(replies, [false])
        XCTAssertNil(QuitSaving.shared.panel)
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp), .terminateLater)
        QuitSaving.shared.quitNow()
        XCTAssertEqual(replies, [false, true])
        XCTAssertEqual(files.count, 0)
    }

    func testAFailedCopyIsShownInsteadOfQuittingSilently() throws {
        ConversionQueue.shared.runner = { _, _ in Thread.sleep(forTimeInterval: 0.5); throw ConvertError.failed("the disk is full.") }
        let model = try recording(try video("Film.mp4"))
        defer { model.shutdown() }
        QuitSaving.shared.reply = { self.replies.append($0) }
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp), .terminateLater)
        spin(10) { QuitSaving.shared.failed }
        XCTAssertTrue(QuitSaving.shared.message.contains("the disk is full"), QuitSaving.shared.message)
        XCTAssertEqual(replies, [])
        QuitSaving.shared.quitNow()
        XCTAssertEqual(replies, [true])
    }

    func testAPausedCopyDoesNotHoldTheQuit() throws {
        let url = scratch.appendingPathComponent("Film.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p", "-y", url.path])
        ConversionQueue.shared.runner = { _, c in Thread.sleep(forTimeInterval: 1); return try c.run() }
        let preferences = Preferences(defaults: MemoryDefaults()); preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences); model.volume = 0
        defer { model.shutdown() }
        model.open(url)
        spin(15) { model.status == .ready && model.isPlaying }
        RecordingRegistry.shared.start(model)
        spin(5) { RecordingRegistry.shared.isRecording(model) }
        spin(2)
        RecordingRegistry.shared.stop(model)
        let job = try XCTUnwrap(ConversionQueue.shared.jobs.first)
        ConversionQueue.shared.pause(job)
        var replies: [Bool] = []
        QuitSaving.shared.reply = { replies.append($0) }
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp), .terminateLater)
        spin(12) { !replies.isEmpty }
        XCTAssertEqual(replies, [true], "a paused copy of a recording holds the quit for good")
        XCTAssertEqual(files.count, 1)
        QuitSaving.shared.quitNow()
        ConversionQueue.shared.cancelAllAndWait()
    }

    func testKeepReelOpenStartsTheOtherConversionsAgain() throws {
        let url = scratch.appendingPathComponent("Film.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p", "-y", url.path])
        ConversionQueue.shared.runner = { _, c in
            for _ in 0..<20 { if c.interrupt.isCancelled { throw ConvertError.cancelled }; Thread.sleep(forTimeInterval: 0.05) }
            return try c.run()
        }
        for name in ["one", "two"] {
            var r = ConvertRequest(source: url, destination: scratch.appendingPathComponent("\(name).mkv"), preset: .keepQuality); r.container = .matroska
            ConversionQueue.shared.enqueue(r, title: name)
        }
        let preferences = Preferences(defaults: MemoryDefaults()); preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences); model.volume = 0
        defer { model.shutdown() }
        ConversionQueue.shared.jobs.forEach { ConversionQueue.shared.pause($0) }
        model.open(url)
        spin(15) { model.status == .ready && model.isPlaying }
        RecordingRegistry.shared.start(model)
        spin(5) { RecordingRegistry.shared.isRecording(model) }
        spin(1.5)
        ConversionQueue.shared.jobs.forEach { ConversionQueue.shared.resume($0) }
        var replies: [Bool] = []
        QuitSaving.shared.reply = { replies.append($0) }
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp), .terminateLater)
        QuitSaving.shared.keepOpen()
        XCTAssertEqual(replies, [false])
        spin(20) { FileManager.default.fileExists(atPath: self.scratch.appendingPathComponent("two.mkv").path) && !ConversionQueue.shared.hasActive }
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("one.mkv").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("two.mkv").path))
        XCTAssertTrue(ConversionQueue.shared.jobs.allSatisfy { $0.state == .finished })
        XCTAssertEqual(files.count, 1, "the recording is saved too")
    }

    func testKeepReelOpenAfterAFailedCopyShowsWhereToRetryIt() throws {
        ConversionQueue.shared.runner = { _, _ in Thread.sleep(forTimeInterval: 0.5); throw ConvertError.failed("the disk is full.") }
        let model = try recording(try video("Film.mp4"))
        defer { model.shutdown() }
        QuitSaving.shared.reply = { self.replies.append($0) }
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApp), .terminateLater)
        spin(10) { QuitSaving.shared.failed }
        closeConversionsWindow()
        QuitSaving.shared.keepOpen()
        XCTAssertEqual(replies, [false])
        XCTAssertTrue(conversionsWindowIsUp, "its Retry button is the only way back to the failed copy")
    }

    // MARK: Quit by signal

    /// Source-order guard: background recordings are closed before the copies of recordings of files, which can take minutes.
    func testBackgroundRecordingsAreClosedBeforeTheCopiesAtQuit() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Debug/QuitReport.swift"), encoding: .utf8)
        let background = try XCTUnwrap(source.range(of: "BackgroundRecordings.shared.stopAllForQuit()"))
        let files = try XCTUnwrap(source.range(of: "RecordingRegistry.shared.stopAllForQuit()"))
        XCTAssertLessThan(background.lowerBound, files.lowerBound)
    }

    // MARK: Two recordings with one title

    func testTwoRecordingsWithOneTitleAreBothSavedBeforeExit() throws {
        let one = try recording(try video("s1/Episode 1.mp4"))
        let two = try recording(try video("s2/Episode 1.mp4"))
        defer { one.shutdown(); two.shutdown() }
        RecordingRegistry.shared.stopAllForQuit()
        XCTAssertEqual(files.count, 2, "\(files.map(\.lastPathComponent))")
    }

    // MARK: The Conversions window

    func testTheWindowOpensForStopButNotWhenThePlayerMovesOn() throws {
        let other = try video("Other.mp4")
        let model = try recording(try video("Film.mp4"))
        model.open(other)
        spin(2)
        XCTAssertFalse(conversionsWindowIsUp, "it comes up over the film that has just begun")
        spin(20) { !ConversionQueue.shared.hasActive }
        model.shutdown()
        let again = try recording(other)
        again.shutdown()
        spin(2)
        XCTAssertFalse(conversionsWindowIsUp, "closing the last window must not bring a new one")
        spin(20) { !ConversionQueue.shared.hasActive }
        let third = try recording(other)
        defer { third.shutdown() }
        RecordingRegistry.shared.stop(third)
        XCTAssertTrue(conversionsWindowIsUp)
    }

    func testACopyThatFailsAfterTheWindowClosedShowsTheWindow() throws {
        ConversionQueue.shared.runner = { _, _ in throw ConvertError.failed("the disk is full.") }
        let model = try recording(try video("Film.mp4"))
        model.shutdown()
        spin(5) { self.conversionsWindowIsUp }
        XCTAssertTrue(conversionsWindowIsUp)
    }
}
