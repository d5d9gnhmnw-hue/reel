import Foundation
import XCTest
@testable import Reel

/// Automation (U), rewind buffer and growing files (W), and the software picture path (Z) together, on loopback streams and generated files.
@MainActor
final class CombineJ3LiveTests: XCTestCase {
    private var server: StubServer!
    private var base: URL!
    private var scratch: URL!
    private var writers: [Process] = []

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j3-shift-\(UUID().uuidString)", isDirectory: true)
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j3-grow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
    }

    override func tearDown() {
        for w in writers where w.isRunning { w.terminate() }
        server?.stop()
        TimeShiftFolders.baseOverride = nil
        if let base { try? FileManager.default.removeItem(at: base) }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// For async tests: the main run loop must stay free for the player's own main-actor work, so wait with sleeps, never with a nested run loop.
    private func settle(_ seconds: Double, until: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func serve(pixelFormat: String, seconds: Double = 40) throws -> URL {
        let video = pixelFormat == "hevc12"
            ? ["-c:v", "libx265", "-x265-params", "log-level=none:keyint=25:min-keyint=25:scenecut=0", "-pix_fmt", "yuv444p12le"]
            : ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-pix_fmt", pixelFormat]
        let url = try Fixtures.make("j3-live-\(pixelFormat)-\(Int(seconds)).ts", video + [
"-c:a", "aac", "-b:a", "64k", "-f", "mpegts"], seconds: seconds)
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 1
        server = try StubServer()
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true
        b.chunk = 9400
        b.pace = 9400 / (Double(size) / seconds)
        server.serve("/live.ts", data: try Data(contentsOf: url), b)
        return server.base("/live.ts")
    }

    private func openModel(_ url: URL) -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        preferences.autoLoadSubtitles = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(url, autoplay: true)
        return model
    }

    /// A live stream with a rewind buffer answers position, length and seek like a file with a changing end, and a snapshot is refused in plain words.
    func testAutomationOnABufferedLiveStreamAnswersSanely() async throws {
        let model = openModel(try serve(pixelFormat: "yuv420p"))
        await settle(40) { model.status == .ready && model.displayTime > 2 }
        try reelSkipUnless(model.status == .ready, "the stream did not start (\(model.status), t=\(model.displayTime))")
        defer { model.shutdown() }
        let control = ExternalControl()
        control.frontModel = { model }
        let now = try XCTUnwrap(control.nowPlaying())
        XCTAssertTrue(now.isStream)
        XCTAssertGreaterThan(now.duration, 0)
        XCTAssertEqual(now.position, model.displayTime, accuracy: 1)
        XCTAssertFalse(now.title.contains("live.ts") || now.title.contains(":"), "only the host may be the title, never the path or port")
        XCTAssertTrue(control.seek(to: 1, via: .script).succeeded)
        XCTAssertTrue(control.skip(by: 1, via: .script).succeeded)
        XCTAssertFalse(control.seek(to: -5, via: .script).succeeded, "a negative time is a plain refusal")
        XCTAssertFalse(control.seek(to: 100_000, via: .script).succeeded, "past the end is a plain refusal")
        XCTAssertFalse(control.seek(to: .nan, via: .script).succeeded)
        XCTAssertTrue(control.pause(via: .script).succeeded)
        XCTAssertTrue(control.play(via: .script).succeeded)
        let (outcome, file) = await control.takeSnapshot(to: nil, via: .script)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertNil(file, "a stream has no file to take a picture from")
        XCTAssertFalse(outcome.message.contains("127.0.0.1"))
        XCTAssertTrue(control.stop(via: .script).succeeded)
    }

    /// The software picture path (4:4:4 here) runs on a time-shifted stream: pictures arrive, the statistics say which path, nothing shows the address.
    func testTheSoftwarePicturePathWorksOnATimeShiftedStream() throws {
        let model = openModel(try serve(pixelFormat: "hevc12"))
        spin(40) { model.status == .ready && model.displayTime > 2 }
        try reelSkipUnless(model.status == .ready, "the stream did not start (\(model.status), t=\(model.displayTime))")
        defer { model.shutdown() }
        XCTAssertNotNil(model.liveTimeline, "the stream is buffered")
        let stats = try XCTUnwrap(model.engine?.statistics())
        XCTAssertNotNil(stats.softwareConversion, "4:4:4 goes through the software converter: decoder \(stats.decoder ?? "?"), format \(stats.pixelFormat ?? "?")")
        XCTAssertGreaterThan(model.displayTime, 1.5, "pictures keep arriving")
        let rows = (model.engine?.sourceStatisticsRows ?? []).map(\.value) + [stats.softwareConversion ?? "", stats.softwareConversionWhy ?? ""]
        XCTAssertFalse(rows.contains { $0.contains("127.0.0.1") }, "an address in a statistics row")
    }

    func testTheSoftwarePicturePathWorksOnAGrowingFile() throws {
        let url = scratch.appendingPathComponent("grow444.ts")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-c:v", "libx265", "-x265-params", "log-level=none:keyint=25",
                       "-pix_fmt", "yuv444p12le", "-t", "12", "-flush_packets", "1", "-f", "mpegts", url.path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run(); writers.append(p)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) < 100_000 { Thread.sleep(forTimeInterval: 0.05) }
        let model = openModel(url)
        spin(40) { model.status == .ready && model.displayTime > 1 }
        try reelSkipUnless(model.status == .ready, "the file did not start")
        defer { model.shutdown() }
        XCTAssertEqual(model.liveTimeline?.kind, .growingFile)
        XCTAssertNotNil(try XCTUnwrap(model.engine?.statistics()).softwareConversion)
        // Automation on a growing file: position and seek answer; the length follows the file.
        let control = ExternalControl()
        control.frontModel = { model }
        XCTAssertGreaterThan(try XCTUnwrap(control.nowPlaying()).duration, 0)
        XCTAssertTrue(control.seek(to: 0.5, via: .script).succeeded)
        XCTAssertFalse(control.seek(to: 100_000, via: .script).succeeded)
    }

    /// Sending to a TV (Z) stops with the window, like the rewind buffer (W): closing the player ends the stream and the folder goes.
    func testShuttingTheWindowEndsAnyStreamAndTheBufferFolder() async throws {
        let model = openModel(try serve(pixelFormat: "yuv420p"))
        await settle(40) { model.status == .ready && model.displayTime > 1 }
        try reelSkipUnless(model.status == .ready, "the stream did not start (\(model.status), t=\(model.displayTime))")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 1)
        model.shutdown()
        await settle(1) { false }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 0)
        XCTAssertFalse(model.streamState.isActive)
        XCTAssertFalse(model.streamState.dlna.isActive)
        XCTAssertFalse(model.streamState.cast.isActive)
    }

    // MARK: Video Track and Program (V) on rewind-buffered and growing sources (W)

    private func twoTrackArgs() -> [String] {
        ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "smptebars=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
         "-map", "0:v", "-map", "1:v", "-map", "2:a", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "64k"]
    }

    func testChoosingAVideoTrackKeepsATimeShiftedStreamPlayingAndSeekable() async throws {
        let file = scratch.appendingPathComponent("two-tracks.ts")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + twoTrackArgs() + ["-t", "40", "-f", "mpegts", file.path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        try reelSkipUnless(p.terminationStatus == 0, "ffmpeg could not build the two-track stream")
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 1
        server = try StubServer()
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true; b.chunk = 9400; b.pace = 9400 / (Double(size) / 40)
        server.serve("/live.ts", data: try Data(contentsOf: file), b)
        let model = openModel(server.base("/live.ts"))
        await settle(40) { model.status == .ready && model.displayTime > 2 }
        try reelSkipUnless(model.status == .ready, "the stream did not start")
        defer { model.shutdown() }
        XCTAssertNotNil(model.liveTimeline)
        guard model.hasSeveralVideoTracks, model.videoTrackUnavailableReason == nil, let second = model.videoTracks.last, second.id != model.selectedVideoTrackID else {
            throw reelSkip("the engine did not offer two video tracks for this stream: \(model.videoTrackUnavailableReason ?? "no reason")")
        }
        let before = model.displayTime
        model.selectVideoTrack(second.id)
        await settle(20) { model.status == .ready && model.displayTime > before + 1.5 }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.selectedVideoTrackID, second.id)
        XCTAssertGreaterThan(model.displayTime, before + 1, "playback went on after the switch (from \(before) to \(model.displayTime))")
        model.seek(by: -1)
        await settle(10) { false }
        XCTAssertEqual(model.status, .ready, "a seek in the buffer still works after the switch")
    }
}
