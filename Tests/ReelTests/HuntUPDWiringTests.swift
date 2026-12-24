import XCTest
@testable import Reel

/// Updates: what the updater asks the real player before it may restart Reel or put a window up. No Sparkle object is started.
@MainActor
final class HuntUPDWiringTests: XCTestCase {
    private var controller = UpdateController()
    private var models: [PlayerModel] = []

    override func setUpWithError() throws {
        _ = NSApplication.shared
        controller = UpdateController()
        models = []
        UpdateController.wire(controller) { [unowned self] in models }
        XCTAssertNil(controller.busy.reason, "something of an earlier test is still running")
        XCTAssertFalse(controller.isPlaying())
    }

    override func tearDownWithError() throws { models.forEach { $0.shutdown() } }

    private func model() -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let made = PlayerModel(preferences: preferences)
        made.volume = 0
        models.append(made)
        return made
    }

    private func spin(_ seconds: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func clip() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        return try Fixtures.make("huntupd.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
    }

    func testARecordingIsBusy() throws {
        let model = model()
        model.open(try clip(), autoplay: false)
        spin(20) { model.status == .ready }
        RecordingRegistry.shared.beginForSnapshot(model)
        defer { RecordingRegistry.shared.endForSnapshot(model) }
        XCTAssertEqual(controller.busy.reason, "is still recording")
    }

    func testAConversionIsBusy() throws {
        let queue = ConversionQueue.shared
        let saved = queue.runner
        let release = DispatchSemaphore(value: 0)
        queue.runner = { _, _ in release.wait(); throw ConvertError.failed("stopped by the test") }
        defer { queue.runner = saved; queue.clearFinished() }
        let source = try clip()
        let target = source.deletingLastPathComponent().appendingPathComponent("huntupd-out-\(UUID().uuidString).mp4")
        let job = queue.enqueue(ConvertRequest(source: source, destination: target))
        XCTAssertEqual(controller.busy.reason, "is still converting")
        release.signal()
        spin(10) { job.state.isFinal }
        XCTAssertNil(controller.busy.reason)
    }

    func testSavingDetailsIsBusy() {
        let batch = BatchWork(token: IOInterruptToken())
        XCTAssertEqual(controller.busy.reason, "is still saving changes to a file")
        batch.finished()
        XCTAssertNil(controller.busy.reason)
        let edit = EditWork()
        XCTAssertEqual(controller.busy.reason, "is still saving changes to a file")
        edit.end()
        XCTAssertNil(controller.busy.reason)
    }

    func testAnOpenSheetIsBusy() {
        model().isPresentingSheet = true
        XCTAssertEqual(controller.busy.reason, "has a dialog open that is not finished")
    }

    func testAStreamIsBusy() async throws {
        let model = model()
        model.open(try clip(), autoplay: false)
        await opened(model)
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model)
        XCTAssertEqual(controller.busy.reason, "is still casting or streaming")
        model.stopStreaming()
        XCTAssertNil(controller.busy.reason)
    }

    /// A film opened by double-clicking is still loading when the check at launch answers: no window may come over it.
    func testAFilmThatIsOpeningOrPlayingHoldsTheWindowBack() throws {
        let model = model()
        model.open(try clip())
        XCTAssertTrue(controller.isPlaying(), "still opening")
        XCTAssertFalse(controller.mayShowScheduled(immediateFocus: true))
        spin(20) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(controller.isPlaying())
        model.pause()
        spin(5) { !model.isPlaying }
        XCTAssertFalse(controller.isPlaying())
    }

    /// Sparkle's "Ready to Install" window cannot be closed and its button does nothing after a postponed press: it has to go.
    func testAPostponedInstallTakesSparklesWindowAway() {
        var order: [String] = [], installs = 0
        controller.tell = { _ in order.append("told") }
        controller.closeUpdateWindow = { _ in order.append("closed") }
        XCTAssertFalse(controller.postponeIfBusy {})
        XCTAssertEqual(order, [], "not busy: Sparkle goes on and keeps its window")
        model().isPresentingSheet = true
        XCTAssertTrue(controller.postponeIfBusy { installs += 1 })
        XCTAssertEqual(order, ["told", "closed"])
        models[0].isPresentingSheet = false
        controller.installWaitingUpdate()
        XCTAssertEqual(installs, 1)
    }

    func testABackgroundRecordingIsBusy() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.route("/show.ts") { _, _ in }   // never answers
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-huntupd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recordings = BackgroundRecordings.shared
        let saved = recordings.preferences
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(folder)
        recordings.preferences = preferences
        defer { recordings.stopAllForQuit(); recordings.preferences = saved }
        let why = await recordings.start(server.base("/show.ts"))
        XCTAssertNil(why)
        XCTAssertEqual(controller.busy.reason, "is still recording")
        recordings.stopAllForQuit()
        XCTAssertNil(controller.busy.reason)
    }

    func testARecordingBeingSavedAtQuitIsBusy() {
        let saving = QuitSaving.shared
        let savedReply = saving.reply
        saving.reply = { _ in }
        defer { saving.keepOpen(); saving.reply = savedReply }
        let source = URL(fileURLWithPath: "/dev/null")
        saving.wait(for: [ConversionJob(title: "test", request: ConvertRequest(source: source, destination: source))])   // never run
        XCTAssertTrue(controller.busy.isRecording())
        saving.keepOpen()
        XCTAssertFalse(controller.busy.isRecording())
    }

    /// For async tests: a spin of the run loop there keeps the main actor's own work waiting.
    private func opened(_ model: PlayerModel) async {
        let end = Date().addingTimeInterval(20)
        while model.status != .ready, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.status, .ready)
    }

    private func ready(_ url: URL) async throws -> PlayerModel {
        let made = model()
        made.open(url, autoplay: false)
        await opened(made)
        made.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        made.streamState.selectedAddress = "127.0.0.1"
        return made
    }

    /// A Chromecast that plays holds the window back, and stays busy while the next file's stream is not up yet.
    func testACastIsBusyAndAPlayingChromecastHoldsTheWindowBack() async throws {
        let receiver = try HuntO2CastStopTests.Receiver()
        await receiver.start()
        defer { receiver.end() }
        let model = try await ready(try clip())
        let cast = model.streamState.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: receiver.endpoint)])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        await cast.cast(model: model)
        defer { model.stopStreaming() }
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(controller.isPlaying(), "the TV plays")
        model.streamState.stopSession(keepingCast: true)   // between two files of a cast
        XCTAssertFalse(model.streamState.isActive)
        XCTAssertEqual(controller.busy.reason, "is still casting or streaming")
        model.stopStreaming()
        XCTAssertNil(controller.busy.reason)
        XCTAssertFalse(controller.isPlaying())
    }

    func testASendToATVIsBusyAndAPlayingTVHoldsTheWindowBack() async throws {
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = try await ready(try clip())
        let dlna = model.streamState.dlna
        dlna.apply([renderer.device])
        await dlna.send(model: model)
        defer { dlna.stop(streamState: model.streamState); model.stopStreaming() }
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(controller.isPlaying(), "the TV plays")
        model.streamState.stopSession(keepingCast: true)
        XCTAssertFalse(model.streamState.isActive)
        XCTAssertEqual(controller.busy.reason, "is still casting or streaming")
        dlna.stop(streamState: model.streamState)
        XCTAssertNil(controller.busy.reason)
        XCTAssertFalse(controller.isPlaying())
    }

    /// The Mac went to sleep over a playing film: it stands after the wake, so nothing holds the update window back.
    func testAFilmThatStandsAfterSleepDoesNotHoldTheWindowBack() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let url = try Fixtures.make("huntupd-sleep.mkv", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 8)
        let model = model()
        model.open(url)
        spin(20) { model.status == .ready && model.isPlaying }
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        engine.handleSystemWillSleep()
        spin(5) { !model.isPlaying }
        XCTAssertFalse(model.isPlaying)
        XCTAssertNotEqual(model.status, .loading)
        XCTAssertFalse(controller.isPlaying())
    }

    func testAClosedWindowShowsAWaitingUpdateOnceAndOnlyWhenNothingRuns() {
        var checks = 0, playing = false, busy = false
        controller.askSparkle = { _ in checks += 1 }
        controller.isPlaying = { playing }
        controller.busy.isConverting = { busy }
        controller.playerWindowClosed()
        XCTAssertEqual(checks, 0, "nothing waits")
        controller.noteWaiting("9.9")
        playing = true
        controller.playerWindowClosed()
        playing = false
        busy = true
        controller.playerWindowClosed()
        busy = false
        XCTAssertEqual(checks, 0)
        XCTAssertEqual(controller.waitingVersion, "9.9")
        controller.playerWindowClosed()
        XCTAssertEqual(checks, 1)
        XCTAssertNil(controller.waitingVersion)
        controller.noteWaiting("9.9")
        controller.playerWindowClosed()
        XCTAssertEqual(checks, 1, "once per launch")
    }

    func testClosingAPlayerWindowTellsTheUpdater() {
        let windows = WindowManager.shared
        let saved = windows.playerWindowClosedForUpdates
        defer { windows.playerWindowClosedForUpdates = saved }
        var told = 0
        windows.playerWindowClosedForUpdates = { told += 1 }
        windows.remove(PlayerWindowController(model: model()))
        spin(5) { told > 0 }
        XCTAssertEqual(told, 1)
    }

    func testAskingToInstallWhileBusySaysWhyAndKeepsTheUpdate() {
        var told: [String] = [], installs = 0
        controller.tell = { told.append($0) }
        model().isPresentingSheet = true
        XCTAssertTrue(controller.postponeIfBusy { installs += 1 })
        controller.installWaitingUpdate()
        XCTAssertEqual(told.count, 2)
        XCTAssertEqual(installs, 0)
        XCTAssertTrue(controller.isInstallWaiting)
        models[0].isPresentingSheet = false
        controller.installWaitingUpdate()
        XCTAssertEqual(installs, 1)
    }
}
