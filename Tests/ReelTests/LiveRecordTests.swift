import AVFoundation
import XCTest
@testable import Reel

/// Playback ▸ Record with a live source (camera, capture card, microphone, screen): lane E's Record joined to lane H's `LiveFrameSink`.
/// The devices are fakes; the encoders and the movie file are the real ones.
@MainActor
final class LiveRecordTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-live-record-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        ExportPreferences.shared.chooseRecordingFolder(scratch)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func waitUntil(_ timeout: Double = 8, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func openFake(_ kind: LiveSourceKind, audio: Bool) async -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let backend = FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: audio, title: "Test Camera", kind: kind)
        model.startLive(backend: backend, request: LiveRequest(kind: kind, title: "Test Camera"))
        await waitUntil { model.status == .ready && model.isPlaying }
        return model
    }

    func testRecordIsOffUntilTheSourceHasStartedAndThenOn() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertNotNil(RecordingRegistry.shared.unavailableReason(for: model), "no source yet")
        let live = await openFake(.camera, audio: false)
        defer { live.shutdown() }
        XCTAssertNil(RecordingRegistry.shared.unavailableReason(for: live))
    }

    func testARecordedCameraWithSoundIsAPlayableMovieWithPictureAndSound() async throws {
        let model = await openFake(.camera, audio: true)
        defer { model.shutdown() }
        let registry = RecordingRegistry.shared
        registry.start(model)
        XCTAssertTrue(registry.isRecording(model))
        try await Task.sleep(for: .seconds(2.5))
        registry.stop(model)
        XCTAssertFalse(registry.isRecording(model))
        await waitUntil(10) { registry.lastRecording?.pathExtension == "mov" && FileManager.default.fileExists(atPath: registry.lastRecording?.path ?? "") }
        let file = try XCTUnwrap(registry.lastRecording)
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path, scratch.standardizedFileURL.path)
        let asset = AVURLAsset(url: file)
        let video = try await asset.loadTracks(withMediaType: .video)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(sound.count, 1, "the source has sound, so the movie does")
        let seconds = try await asset.load(.duration).seconds
        XCTAssertGreaterThan(seconds, 1.5)
        XCTAssertLessThan(seconds, 4.5)
        let size = try await video[0].load(.naturalSize)
        XCTAssertEqual(size.width, 320); XCTAssertEqual(size.height, 180)
        // Hardware encode: the movie's video is H.264 made by the system encoder.
        let formats = try await video[0].load(.formatDescriptions)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(formats[0]), kCMVideoCodecType_H264)
    }

    /// Pictures only: the recorder keeps up with 30 pictures a second from a small camera (the encoder is the system's hardware one).
    func testAPicturesOnlyRecordingKeepsUpWithTheCamera() async throws {
        let model = await openFake(.camera, audio: false)
        defer { model.shutdown() }
        let recorder = LiveFileRecorder(folder: scratch, baseName: "Keep up", audioOnly: false)
        try XCTUnwrap(model.liveEngine).addSink(recorder)
        try await Task.sleep(for: .seconds(2))
        model.liveEngine?.removeSink(recorder)
        XCTAssertGreaterThan(recorder.videoFrames, 45, "dropped \(recorder.droppedFrames)")
        recorder.stop { _ in }
    }

    func testARecordedMicrophoneIsASoundFile() async throws {
        let model = await openFake(.microphone, audio: true)
        defer { model.shutdown() }
        let registry = RecordingRegistry.shared
        registry.start(model)
        try await Task.sleep(for: .seconds(1.5))
        registry.stop(model)
        await waitUntil(10) { registry.lastRecording?.pathExtension == "m4a" && FileManager.default.fileExists(atPath: registry.lastRecording?.path ?? "") }
        let file = try XCTUnwrap(registry.lastRecording)
        let asset = AVURLAsset(url: file)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        let pictures = try await asset.loadTracks(withMediaType: .video)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(sound.count, 1)
        XCTAssertEqual(pictures.count, 0)
        XCTAssertGreaterThan(seconds, 0.8)
    }

    func testRecordingAndThenShuttingTheWindowDownNeverCrashesAndEndsTheRecording() async throws {
        let model = await openFake(.camera, audio: true)
        let registry = RecordingRegistry.shared
        registry.start(model)
        try await Task.sleep(for: .seconds(1))
        model.shutdown()
        await waitUntil(6) { !registry.isRecording(model) }
        XCTAssertFalse(registry.isRecording(model), "the registry's watchdog ends the recording of a closed source")
    }
}
