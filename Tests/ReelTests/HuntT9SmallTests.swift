import XCTest
@testable import Reel

/// Lane T9: the small leftovers of the 1.0.8 check.
@MainActor
final class HuntT9StallTests: XCTestCase {
    private var folder: URL?

    override func tearDown() async throws {
        SleepTimer.shared.start(nil)
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// A film half downloaded, whose writer writes a little more and stops. `arm` runs with the film playing near the edge.
    private func stall(_ name: String, arm: (PlayerModel) -> Void, check: (PlayerModel) -> Void) async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch(name)
        self.folder = folder
        let whole = try Fixtures.make("ma-stall.mkv", P8.film, seconds: 60)
        let data = try Data(contentsOf: whole), url = folder.appendingPathComponent("film.mkv"), next = folder.appendingPathComponent("next.mkv")
        try FileManager.default.copyItem(at: whole, to: next)
        let half = data.count / 2
        try data.prefix(half).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        let writer = Task.detached {
            var at = half
            while at < half + data.count / 20, !Task.isCancelled {
                let end = at + max(1, data.count / 600)
                try? file.write(contentsOf: data[at..<end])
                at = end
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? file.close()
        }
        let model = P8.model()
        defer { writer.cancel(); model.shutdown() }
        await P8.open(url, in: model, playlist: Playlist.explicit([url, next]))
        XCTAssertEqual(model.engineKind, .extended)
        await writer.value
        await P8.wait(3) { model.duration < 45 }
        model.seek(to: model.duration - 4)
        await P8.wait(5) { model.currentTime > 25 }
        XCTAssertGreaterThan(model.currentTime, 25)
        arm(model)
        await P8.wait(20) { !model.playIsWanted || model.url != url }
        XCTAssertEqual(model.url, url, "the next film was opened")
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.reachedEnd)
        XCTAssertGreaterThan(model.preferences.savedPosition(for: url) ?? 0, 20, "its place")
        check(model)
    }

    func testTheSleepTimerAtTheEndOfTheVideoKeepsThePlaceOfAStalledDownload() async throws {
        try await stall("t9-sleep", arm: { SleepTimer.shared.start(.endOfVideo, in: $0) }) { _ in
            XCTAssertTrue(SleepTimer.shared.isEndOfVideo, "the video has not ended: the timer still waits for that")
        }
    }

    func testStopAfterCurrentKeepsThePlaceOfAStalledDownload() async throws {
        try await stall("t9-stopafter", arm: { $0.toggleStopAfterCurrent() }) { model in
            XCTAssertTrue(model.stopsAfterCurrent, "the video has not ended: the mark stays")
        }
    }

    /// The same with the list set to repeat one file, which does not apply to Stop After Current.
    func testStopAfterCurrentWithRepeatOneKeepsThePlaceToo() async throws {
        try await stall("t9-repeat", arm: { $0.playlist.repeatMode = .one; $0.toggleStopAfterCurrent() }) { _ in }
    }
}

/// The clock of the Mac can be set back; how long something has taken must not be measured with it. (A test cannot set the clock: this reads the source.)
final class HuntT9ClockTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Reel/\(path)"), encoding: .utf8)
    }

    private func part(of text: String, from: String, to: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: from), from), end = try XCTUnwrap(text.range(of: to, range: start.upperBound..<text.endIndex), to)
        return String(text[start.lowerBound..<end.lowerBound])
    }

    func testAStandAndAFullQueueAreNotMeasuredWithTheDate() throws {
        let engine = try source("Engine/HybridEngine.swift")
        let stands = try part(of: engine, from: "// MARK: - Waiting for the drive or the server", to: "/// Lets the renderers fill before")
        XCTAssertFalse(stands.contains("Date"), "a stand")
        let poll = try part(of: engine, from: "var settled:", to: "func poll()")
        XCTAssertFalse(poll.contains("Date"), "what canGoOn is given")
        let progress = try source("Engine/ReadProgress.swift")
        XCTAssertFalse(progress[try XCTUnwrap(progress.range(of: "struct FullQueueWatch")).lowerBound...].contains("Date"), "a full queue")
    }
}

@MainActor
final class HuntT9AlwaysNativeTests: HuntP7Base {
    /// "Always native" holds a film whose second language the system player does not offer; "Automatic" takes it to the extended engine as before.
    func testAlwaysNativeHoldsAFilmWithALanguageThatIsNotOffered() throws {
        let two = try sample("t9-two.mp4", Self.picture + Self.stereo(440) + Self.stereo(880) + ["-map", "0", "-map", "1", "-map", "2"] + Self.h264
            + ["-c:a", "aac", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu"])
        let url = try soundTracks(of: two, on: [true, false], groups: [0, 0], as: "t9-second-off.mp4")
        let automatic = play(url, until: 0.3)
        XCTAssertEqual(automatic.engineKind, .extended)
        automatic.shutdown()
        let fixed = play(url, .native, until: 0.3)
        XCTAssertEqual(fixed.engineKind, .native)
        XCTAssertEqual(fixed.status, .ready)
        XCTAssertGreaterThan(fixed.currentTime, 0.3)
    }
}

/// A disk that states 0 as its largest file has stated no limit.
final class HuntT9DiskTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("t9-disk") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    func testADiskThatStatesZeroDoesNotRefuseACopy() throws {
        let source = X5.fixture("pattern-h264-aac.mkv")
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("copy.mkv"), preset: .keepQuality)
        request.container = .matroska
        let info = try MediaProbe.forConverting(source)
        let converter = MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
        XCTAssertTrue(converter.plan.isPureCopy)
        converter.largestFileOverride = 0
        XCTAssertNoThrow(try converter.run())
    }

    func testADiskThatStatesZeroDoesNotSplitARecording() throws {
        let recorder = LiveRecorder(source: X5.fixture("pattern-mpeg2-mp2.ts"), folder: scratch, baseName: "show")
        recorder.largestFileOverride = 0
        recorder.start()
        let summary = try XCTUnwrap(recorder.waitUntilFinished(timeout: 30)).get()
        XCTAssertEqual(summary.parts.count, 1)
    }
}

/// Quit while the copy of a recording is still to be made.
@MainActor
final class HuntT9QuitCopyTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!
    private var film: URL!

    override func setUpWithError() throws {
        scratch = try X5.scratch("t9-quit")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        film = scratch.appendingPathComponent("episode.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=30", "-f", "lavfi", "-i", "sine=d=30",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", film.path])
        ExportPreferences.shared.chooseRecordingFolder(folder)
    }

    override func tearDownWithError() throws {
        ConversionQueue.shared.cancelAllAndWait()
        ConversionQueue.shared.clearFinished()
        try? FileManager.default.removeItem(at: scratch)
    }

    private var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func recordingModel() throws -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(film)
        spin(15) { model.status == .ready && model.isPlaying }
        RecordingRegistry.shared.start(model)
        spin(5) { RecordingRegistry.shared.isRecording(model) }
        XCTAssertTrue(RecordingRegistry.shared.isRecording(model))
        let from = model.currentTime
        spin(10) { model.currentTime > from + 1.5 }
        return model
    }

    /// Another recording of the same title ended in the same second and has the name: that file is not this copy.
    func testAFileOfTheSameNameIsNotTakenForTheCopy() throws {
        let model = try recordingModel()
        defer { model.shutdown() }
        // Something else is being converted, so that this recording's copy waits.
        let release = DispatchSemaphore(value: 0)
        let runner = ConversionQueue.shared.runner
        ConversionQueue.shared.runner = { _, _ in _ = release.wait(timeout: .now() + 30); throw ConvertError.cancelled }
        var blocker = ConvertRequest(source: film, destination: scratch.appendingPathComponent("blocker.mkv"), preset: .keepQuality)
        blocker.container = .matroska
        ConversionQueue.shared.enqueue(blocker, title: "blocker")
        ConversionQueue.shared.runner = runner
        defer { release.signal() }
        RecordingRegistry.shared.stop(model)
        let job = try XCTUnwrap(ConversionQueue.shared.jobs.first)
        XCTAssertEqual(job.state, .waiting)
        try Data("the other recording".utf8).write(to: job.request.destination)
        RecordingRegistry.shared.stopAllForQuit()
        XCTAssertEqual(files.count, 2, "\(files)")
        XCTAssertEqual(try Data(contentsOf: job.request.destination), Data("the other recording".utf8), "left as it was")
    }

    /// The copy was written and the queue has not heard of it yet: it is not made a second time.
    func testACopyThatWasJustWrittenIsNotMadeAgain() throws {
        let model = try recordingModel()
        defer { model.shutdown() }
        RecordingRegistry.shared.stop(model)
        let job = try XCTUnwrap(ConversionQueue.shared.jobs.first)
        // (The main thread stands still, so the job cannot report.)
        let end = Date().addingTimeInterval(20)
        while files.isEmpty, Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(job.state.isActive)
        Thread.sleep(forTimeInterval: 0.5)
        RecordingRegistry.shared.stopAllForQuit()
        XCTAssertEqual(files.count, 1, "\(files)")
    }
}
