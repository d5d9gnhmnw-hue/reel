import XCTest
@testable import Reel

/// Lane D204: a recording of a screen or window ends when sharing is stopped. A stand-in source that sends no picture, so nothing is encoded.
@MainActor
final class HuntD204SharingTests: XCTestCase {
    /// Says it is a screen, and nothing more; the test ends the sharing.
    private final class SilentScreen: LiveCaptureBackend, @unchecked Sendable {
        nonisolated(unsafe) weak var handler: LiveBackendHandler?
        func start(handler: LiveBackendHandler) async throws -> LiveStartInfo {
            self.handler = handler
            return LiveStartInfo(title: "Screen", kind: .screen, size: CGSize(width: 320, height: 180), formatText: "320 × 180", hasVideo: true, hasAudio: false, audioText: nil, playsAudio: false)
        }
        func stop() {}
        func setMonitor(volume: Float, muted: Bool) {}
    }

    private var scratch: URL!
    private var kept: URL?

    override func setUpWithError() throws {
        scratch = try X5.scratch("d204sharing")
        ExportPreferences.shared.chooseRecordingFolder(scratch)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func waitUntil(_ timeout: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testARecordingEndsWhenSharingIsStopped() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        let screen = SilentScreen()
        model.startLive(backend: screen, request: LiveRequest(kind: .screen, title: "Screen"))
        await waitUntil(8) { model.status == .ready && model.isPlaying }
        let registry = RecordingRegistry.shared
        registry.start(model)
        await waitUntil(8) { registry.isRecording(model) }
        XCTAssertTrue(registry.isRecording(model))
        // (Not by the once-a-second look on its own: it goes on while the screen is shared.)
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(registry.isRecording(model))
        screen.handler?.backend(didFail: LiveError.failed("Sharing stopped."))
        await waitUntil(5) { !registry.isRecording(model) }
        XCTAssertFalse(registry.isRecording(model), "still recording what is no longer shared")
        XCTAssertEqual(model.liveEngine?.isFinished, true)
    }
}
