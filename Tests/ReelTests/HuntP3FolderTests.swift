import XCTest
@testable import Reel

/// The recording folder: asked away from the main thread, never in the Trash.
@MainActor
final class HuntP3FolderTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = try X5.scratch("p3folder").standardizedFileURL.resolvingSymlinksInPath()
    }

    override func tearDown() {
        DriveQuestions.beforeLook = nil
        DriveQuestions.folderAsDrive = nil
        DriveQuestions.limit = 30
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func folder(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func preferences(_ chosen: URL) -> ExportPreferences {
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(chosen)
        return preferences
    }

    /// A drive that lets no question through until the returned block is called.
    private func silence(_ marker: String) -> () -> Void {
        let gate = DispatchSemaphore(value: 0)
        DriveQuestions.folderAsDrive = marker
        DriveQuestions.beforeLook = { url in
            if url.path.contains(marker) { _ = gate.wait(timeout: .now() + 20); gate.signal() }
        }
        return { gate.signal() }
    }

    func testSettingsNamesTheStoredPathAndFollowsARenameOnlyAfterRecordingAskedTheDrive() async throws {
        let first = try folder("first")
        let preferences = preferences(first)
        let second = scratch.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.moveItem(at: first, to: second)
        XCTAssertEqual(preferences.shownRecordingFolder.lastPathComponent, "first", "Settings must not resolve the bookmark")
        let used = try await preferences.preparedRecordingFolder()
        XCTAssertEqual(used.resolvingSymlinksInPath().path, second.path)
        XCTAssertEqual(preferences.shownRecordingFolder.lastPathComponent, "second")
    }

    func testAFolderPutInTheTrashIsMadeAgainAtItsOldPlace() async throws {
        let chosen = try folder("chosen")
        let preferences = preferences(chosen)
        let trash = try folder(".Trashes")
        try FileManager.default.moveItem(at: chosen, to: trash.appendingPathComponent("chosen"))
        let used = try await preferences.preparedRecordingFolder()
        XCTAssertEqual(used.resolvingSymlinksInPath().path, chosen.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: chosen.path))
        XCTAssertEqual(preferences.shownRecordingFolder.path, chosen.path, "a Trash path is never stored")
    }

    func testAFolderOnASilentDriveEndsInASentenceAndTheMainThreadGoesOn() async throws {
        let name = "p3silent-\(UUID().uuidString)"
        let preferences = preferences(try folder(name))
        let release = silence(name)
        defer { release() }
        DriveQuestions.limit = 1
        var ticks = 0
        let timer = Task { @MainActor in while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)); ticks += 1 } }
        defer { timer.cancel() }
        do {
            _ = try await preferences.preparedRecordingFolder()
            XCTFail("the drive never answered")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not answer"), error.localizedDescription)
        }
        XCTAssertGreaterThan(ticks, 5)
    }

    func testRecordOnACameraDoesNotWaitForASilentDriveAndStartsWhenItAnswers() async throws {
        let name = "p3camera-\(UUID().uuidString)"
        let registry = RecordingRegistry.shared
        let saved = registry.preferences
        registry.preferences = preferences(try folder(name))
        defer { registry.preferences = saved }
        let model = await openFake()
        defer { model.shutdown() }
        let release = silence(name)
        let pressed = Date()
        registry.start(model)
        XCTAssertLessThan(Date().timeIntervalSince(pressed), 2)
        XCTAssertFalse(registry.isRecording(model))
        release()
        await waitUntil(10) { registry.isRecording(model) }
        XCTAssertTrue(registry.isRecording(model))
        registry.stop(model)
    }

    func testACameraRecordingStopsAtTheTimeLimit() async throws {
        let registry = RecordingRegistry.shared
        let saved = registry.preferences
        registry.preferences = preferences(try folder("limit"))
        registry.preferences.recordStopMinutes = 15
        defer { registry.preferences = saved; registry.now = Date.init }
        let model = await openFake()
        defer { model.shutdown() }
        registry.lastRecording = nil
        registry.start(model)
        await waitUntil(10) { registry.isRecording(model) }
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertTrue(registry.isRecording(model), "not before the limit")
        registry.now = { Date().addingTimeInterval(16 * 60) }
        await waitUntil(6) { !registry.isRecording(model) }
        XCTAssertFalse(registry.isRecording(model))
        if registry.isRecording(model) { registry.stop(model) }
        await waitUntil(10) { registry.lastRecording != nil }
    }

    func testACopyIntoARecordingFolderThatIsGoneMakesItAgain() throws {
        let source = X5.fixture("pattern-mpeg2-mp2.ts")
        let gone = scratch.appendingPathComponent("gone", isDirectory: true)
        var request = ConvertRequest(source: source, destination: gone.appendingPathComponent("copy.mkv"), preset: .keepQuality)
        request.container = .matroska
        request.makesFolder = true
        let info = try MediaProbe.probe(source, sharesNetworkSession: false)
        let result = try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run()
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path))
    }

    private func openFake() async -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let backend = FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: false, title: "Test Camera", kind: .camera)
        model.startLive(backend: backend, request: LiveRequest(kind: .camera, title: "Test Camera"))
        await waitUntil(10) { model.status == .ready && model.isPlaying }
        return model
    }

    private func waitUntil(_ timeout: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }
}
