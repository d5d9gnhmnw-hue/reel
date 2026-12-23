import XCTest
@testable import Reel

/// Quit with several recordings: all are asked to end, then waited for together. A recorder slow to close is imitated by a stub in its last report.
@MainActor
final class HuntV6QuitTests: XCTestCase {
    private var server: StubServer!
    private var folder: URL!

    override func setUpWithError() throws {
        server = try StubServer()
        folder = try X5.scratch("v6quit")
        var behavior = StubServer.FileBehavior()
        behavior.contentType = "video/mp2t"; behavior.ranges = false; behavior.unknownLength = true
        behavior.stall = 20
        let data = try Data(contentsOf: X5.fixture("pattern-mpeg2-mp2.ts"))
        // Most of the recording arrives, then the sender says nothing: each recorder is still waiting when it is told to end.
        behavior.stallAfter = data.count - 500_000; behavior.chunk = 65_536
        for n in 1...3 { server.serve("/live\(n).ts", data: data, behavior) }
    }

    override func tearDown() {
        server?.stop()
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Three recordings under way, each of which takes `seconds` to close after it has been told to.
    private func recordings(closing seconds: Double) async throws -> BackgroundRecordings {
        let recordings = BackgroundRecordings()
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(folder)
        recordings.preferences = preferences
        for n in 1...3 {
            let why = await recordings.start(server.base("/live\(n).ts"))
            XCTAssertNil(why)
            let recorder = try XCTUnwrap(recordings.entries.last?.recorder)
            let report = recorder.onFinished
            recorder.onFinished = { result in Thread.sleep(forTimeInterval: seconds); report?(result) }
        }
        let end = Date().addingTimeInterval(20)
        while recordings.entries.contains(where: { $0.recorder.packetsWritten < 100 }), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(recordings.entries.count, 3, "all three are still under way")
        XCTAssertFalse(recordings.entries.contains { $0.recorder.packetsWritten < 100 }, "all three are writing")
        return recordings
    }

    private func finishedFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { !$0.lastPathComponent.hasPrefix(".") }
    }

    func testAllAreAskedBeforeAnyIsWaitedFor() async throws {
        let recordings = try await recordings(closing: 2)
        let began = Date()
        recordings.stopAllForQuit()
        XCTAssertLessThan(Date().timeIntervalSince(began), 4, "three that need 2 s each close side by side")
        let files = try finishedFiles()
        XCTAssertEqual(files.count, 3)
        for file in files { XCTAssertGreaterThan(try MediaProbe.probe(file).duration, 0.3, "\(file.lastPathComponent) has its ending") }
    }

    func testTheyShareOneLimit() async throws {
        let recordings = try await recordings(closing: 5)
        let began = Date()
        recordings.stopAllForQuit(timeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2.5)
        // Let the stubs run out before the folder goes.
        try await Task.sleep(for: .seconds(5))
    }
}
