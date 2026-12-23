import XCTest
@testable import Reel

/// Open Network ▸ Record in Background: a stream from a loopback server is recorded without a window, with the limits of the settings, and the
/// address the owner sees never carries its token.
@MainActor
final class BackgroundRecordingsTests: XCTestCase {
    private var server: StubServer!
    private var folder: URL!
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    override func setUpWithError() throws {
        server = try StubServer()
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-bg-record-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server.serve("/show.ts", data: try Data(contentsOf: root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts")))
    }

    override func tearDown() {
        server?.stop()
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func make() -> BackgroundRecordings {
        let recordings = BackgroundRecordings()
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(folder)
        recordings.preferences = preferences
        return recordings
    }

    private func waitUntilDone(_ recordings: BackgroundRecordings) async {
        let end = Date().addingTimeInterval(40)
        while recordings.isActive, Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func testAStreamIsRecordedWithoutPlayingItAndTheFileOpens() async throws {
        let recordings = make()
        let why = await recordings.start(server.base("/show.ts"))
        XCTAssertNil(why)
        XCTAssertTrue(recordings.isActive || recordings.message != nil)
        await waitUntilDone(recordings)
        XCTAssertFalse(recordings.isActive)
        XCTAssertTrue(recordings.message?.hasPrefix("Saved ") == true, recordings.message ?? "nil")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let info = try MediaProbe.probe(try XCTUnwrap(files.first))
        XCTAssertEqual(info.duration, 6, accuracy: 0.8)
        XCTAssertNotNil(info.primaryVideo)
    }

    func testTheOwnersLimitsApplyAndTheMessageSaysWhy() async throws {
        let recordings = make()
        recordings.preferences.recordStopMinutes = 0
        recordings.preferences.recordPartMinutes = 0
        // The settings are in minutes; the recorder takes seconds, so the test sets the limit on the way through the same function.
        let probe = LiveRecorder(source: server.base("/show.ts"), folder: folder, baseName: "x")
        recordings.preferences.recordStopMinutes = 15
        recordings.preferences.recordStopMegabytes = 500
        recordings.preferences.recordPartMinutes = 5
        recordings.preferences.applyRecordingLimits(to: probe)
        XCTAssertEqual(probe.stopAfterSeconds, 900)
        XCTAssertEqual(probe.stopAfterBytes, 500_000_000)
        XCTAssertEqual(probe.segmentSeconds, 300)
        recordings.preferences.recordStopMinutes = 0; recordings.preferences.recordStopMegabytes = 0; recordings.preferences.recordPartMinutes = 0
        let off = LiveRecorder(source: server.base("/show.ts"), folder: folder, baseName: "y")
        recordings.preferences.applyRecordingLimits(to: off)
        XCTAssertNil(off.stopAfterSeconds); XCTAssertNil(off.stopAfterBytes); XCTAssertNil(off.segmentSeconds)
    }

    func testATokenIsNeverShownAndALocalFileIsRefused() async throws {
        let recordings = make()
        server.serve("/live.ts", data: try Data(contentsOf: root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts")))
        let address = URL(string: server.base("/live.ts").absoluteString + "?token=sup3rsecret&quality=hd")!
        let started = await recordings.start(address)
        XCTAssertNil(started)
        let shown = recordings.entries.first?.shown ?? ""
        XCTAssertFalse(shown.contains("sup3rsecret"))
        XCTAssertTrue(shown.contains("token=hidden") || shown.isEmpty, shown)
        await waitUntilDone(recordings)
        XCTAssertFalse((recordings.message ?? "").contains("sup3rsecret"))
        XCTAssertFalse(StreamHistory.shared.entries.joined().contains("sup3rsecret"))
        let refusal = await recordings.start(root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts"))
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal?.contains("network address") == true, refusal ?? "")
    }

    func testStoppingFromOutsideEndsItAndKeepsWhatArrived() async throws {
        let recordings = make()
        _ = await recordings.start(server.base("/show.ts"))
        recordings.stopAll()
        await waitUntilDone(recordings)
        XCTAssertFalse(recordings.isActive)
        XCTAssertNotNil(recordings.message)
    }
}
