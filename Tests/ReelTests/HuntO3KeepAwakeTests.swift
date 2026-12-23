import XCTest
@testable import Reel

/// Lane O3, audit finding 8: the Mac is kept awake while a recording, a conversion, a stream or a cast really runs, and at no other time.
@MainActor
final class HuntO3KeepAwakeTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = try X5.scratch("o3awake")
        ExportPreferences.shared.chooseRecordingFolder(scratch)
    }

    override func tearDownWithError() throws {
        ConversionQueue.shared.cancelAllAndWait()
        try? FileManager.default.removeItem(at: scratch)
    }

    private var held: Int { KeepAwake.shared.count }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(30)) }
    }

    private final class Calls: @unchecked Sendable { var begun = 0, ended = 0 }

    func testTheOwnerAsksOnceAndLetsGoOnce() {
        let calls = Calls()
        let owner = KeepAwake(begin: { calls.begun += 1; return NSObject() }, end: { _ in calls.ended += 1 })
        let a = owner.hold()
        var b: KeepAwake.Token? = owner.hold()
        XCTAssertNotNil(b)
        XCTAssertEqual([calls.begun, calls.ended, owner.count], [1, 0, 2])
        a.release(); a.release()
        XCTAssertEqual([calls.begun, calls.ended, owner.count], [1, 0, 1])
        b = nil   // a token that is let go releases too
        XCTAssertEqual([calls.begun, calls.ended, owner.count], [1, 1, 0])
        let c = owner.hold()
        XCTAssertEqual([calls.begun, calls.ended], [2, 1])
        c.release()
        XCTAssertEqual([calls.begun, calls.ended, owner.count], [2, 2, 0])
    }

    private func video(_ name: String = "v.mp4", seconds: Int = 8) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    private func convert(_ source: URL, preset: ConvertPreset = .appleH264) -> ConversionJob {
        var r = ConvertRequest(source: source, destination: scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(4)).mp4"), preset: preset)
        r.container = .mp4
        return ConversionQueue.shared.enqueue(r)
    }

    func testAConversionHoldsItAwakeOnlyWhileItRunsAndIsNotPaused() async throws {
        let source = try video(seconds: 40)
        XCTAssertEqual(held, 0)
        let job = convert(source)
        await spin(20) { job.progress.fraction > 0 || job.state.isFinal }
        ConversionQueue.shared.pause(job)
        XCTAssertEqual(job.state, .running, "the source is too short to pause in time")
        await spin(5) { self.held == 0 }
        XCTAssertEqual(held, 0, "a paused conversion must not keep the Mac awake")
        ConversionQueue.shared.resume(job)
        await spin(5) { self.held > 0 }
        XCTAssertEqual(held, 1, "a running conversion keeps the Mac awake")
        await spin(90) { job.state.isFinal }
        XCTAssertEqual(job.state, .finished)
        await spin(3) { self.held == 0 }
        XCTAssertEqual(held, 0)
    }

    func testACancelledAndAFailedConversionLetGo() async throws {
        let job = convert(try video(seconds: 40))
        await spin(20) { job.progress.fraction > 0 || job.state.isFinal }
        XCTAssertEqual(held, 1)
        ConversionQueue.shared.cancel(job)
        await spin(10) { job.state.isFinal }
        await spin(3) { self.held == 0 }
        XCTAssertEqual(held, 0)
        let bad = convert(scratch.appendingPathComponent("missing.mp4"))
        await spin(10) { bad.state.isFinal }
        XCTAssertEqual(held, 0)
    }

    func testACameraRecordingHoldsItAwake() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: true, title: "Test Camera", kind: .camera), request: LiveRequest(kind: .camera, title: "Test Camera"))
        await spin(8) { model.status == .ready && model.isPlaying }
        defer { model.shutdown() }
        XCTAssertEqual(held, 0, "watching a camera does not keep the Mac awake")
        RecordingRegistry.shared.start(model)
        XCTAssertEqual(held, 1)
        await spin(1.5)
        RecordingRegistry.shared.stop(model)
        await spin(10) { self.held == 0 }
        XCTAssertEqual(held, 0)
    }

    func testAStreamRecordingHoldsItAwake() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let ts = scratch.appendingPathComponent("a.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=8", "-c:v", "libx264", "-preset", "ultrafast", "-f", "mpegts", "-y", ts.path])
        let data = try Data(contentsOf: ts)
        server.route("/live.ts") { _, conn in
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            var offset = 0
            while offset < data.count {
                let end = min(data.count, offset + 4096)
                if !conn.send(data[offset..<end]) { break }
                offset = end
                Thread.sleep(forTimeInterval: 0.05)
            }
            conn.close()
        }
        let recorder = LiveRecorder(source: server.base("/live.ts"), folder: scratch, baseName: "rec")
        recorder.start()
        await spin(8) { self.held == 1 }
        XCTAssertEqual(held, 1)
        _ = recorder.stop(timeout: 12)
        await spin(3) { self.held == 0 }
        XCTAssertEqual(held, 0)
    }

    func testAStreamToTheNetworkHoldsItAwakeUntilItStops() async throws {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(try video(), autoplay: false)
        await spin(15) { model.status == .ready }
        defer { model.shutdown() }
        model.streamState.selectedAddress = "127.0.0.1"
        XCTAssertEqual(held, 0)
        await model.streamState.start(model: model)
        XCTAssertTrue(model.streamState.isActive, model.streamState.failure ?? "")
        XCTAssertEqual(held, 1, "a stream that is up keeps the Mac awake, also while the window is paused")
        model.streamState.stopSession()
        XCTAssertEqual(held, 0)
        await model.streamState.start(model: model)
        XCTAssertEqual(held, 1)
        model.shutdown()
        XCTAssertEqual(held, 0, "closing the window lets go")
    }
}
