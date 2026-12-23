import XCTest
@testable import Reel

/// Lanes P8 and C7 together: a film that is still being written is waited for like one on a slow drive, as long as its writer goes on.
@MainActor
final class HuntP8WaitTests: XCTestCase {
    private var writer: Process?
    private var folder: URL?

    override func tearDown() async throws {
        if let writer, writer.isRunning { writer.terminate() }
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func watch(_ model: PlayerModel, _ seconds: Double, until: () -> Bool = { false }) async throws -> C7.Meter {
        let meter = C7.Meter(try XCTUnwrap(model.engine as? HybridEngine)), end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { meter.look(); try? await Task.sleep(for: .milliseconds(20)) }
        return meter
    }

    /// A download at half the speed of the film: playing catches up with it and stands now and then, but nothing of the film is lost, and it ends at its end.
    func testAFilmWaitsForItsDownload() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("p8-slow")
        self.folder = folder
        for ext in ["mp4", "ts"] {
            let whole = try Fixtures.make("p8-slow.\(ext)", P8.film + (ext == "mp4" ? ["-movflags", "+faststart"] : []), seconds: 40)
            let data = try Data(contentsOf: whole), url = folder.appendingPathComponent("download.\(ext)"), half = data.count / 2
            try data.prefix(half).write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.seekToEnd()
            let step = data.count / 800   // ten times a second: half the speed of the film
            let growing = Task.detached { () -> Int in
                var at = half
                while at < data.count, !Task.isCancelled { try? file.write(contentsOf: data[at..<min(data.count, at + step)]); at += step; try? await Task.sleep(for: .milliseconds(100)) }
                return min(at, data.count)
            }
            defer { growing.cancel() }
            let model = P8.model()
            defer { model.shutdown() }
            await P8.open(url, in: model)
            XCTAssertEqual(model.engineKind, .extended)
            model.seek(to: 14)
            await P8.wait(4) { model.currentTime > 14.5 }
            let meter = try await watch(model, 22)
            XCTAssertLessThan(meter.lostSound, 0.4, "\(ext): \(meter.line)")
            XCTAssertLessThan(meter.lostPicture, 0.4, "\(ext): \(meter.line)")
            XCTAssertGreaterThan(meter.stops, 0, "\(ext): it did not catch up, so nothing was tested: \(meter.line)")
            XCTAssertLessThan(meter.stops, 9, "\(ext): \(meter.line)")
            XCTAssertFalse(model.reachedEnd)
            // The rest arrives at once: the film goes on to its end.
            growing.cancel()
            try file.write(contentsOf: data[(await growing.value)...])
            await P8.wait(3) { model.duration > 39 }
            model.seek(to: 35)
            await P8.wait(14) { model.reachedEnd }
            XCTAssertTrue(model.reachedEnd, "\(ext): at \(model.currentTime) of \(model.duration)")
            XCTAssertEqual(model.currentTime, 40, accuracy: 0.7)
        }
    }

    /// At the end of a recording that goes on, playing stands once or twice and then stays a little behind; when the recorder stops, the film ends.
    func testAtTheEndOfARecordingNothingIsLost() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("p8-edge-wait")
        self.folder = folder
        for (ext, extra) in [("mp4", ["-f", "mp4", "-movflags", "frag_keyframe+empty_moov+default_base_moof"]), ("mkv", ["-f", "matroska"])] {
            let own = folder.appendingPathComponent(ext)   // (a folder of its own: the next film in it would open at the end)
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            let url = own.appendingPathComponent("recording.\(ext)"), p = Process()
            p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
            p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-re", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-vf", "noise=alls=30:allf=t",
                           "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-t", "60", "-flush_packets", "1"] + extra + [url.path]
            p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
            try p.run()
            writer = p
            await P8.wait(7) { false }
            let model = P8.model()
            defer { model.shutdown() }
            await P8.open(url, in: model)
            await P8.wait(5) { model.currentTime > 1 && model.canGoToLive }
            model.goToLive()
            await P8.wait(2) { false }
            let meter = try await watch(model, 12)
            XCTAssertLessThan(meter.lostSound, 0.4, "\(ext): \(meter.line)")
            XCTAssertLessThan(meter.lostPicture, 0.4, "\(ext): \(meter.line)")
            XCTAssertLessThan(meter.stops, 4, "\(ext): \(meter.line)")
            XCTAssertLessThan(model.duration - model.currentTime, 6, "\(ext): it stays near the end")
            XCTAssertFalse(model.reachedEnd)
            p.terminate(); p.waitUntilExit()
            let last = try await watch(model, 14) { model.reachedEnd }
            XCTAssertTrue(model.reachedEnd, "\(ext): the recorder has stopped: \(last.line), of \(model.duration)")
            XCTAssertEqual(model.currentTime, model.duration, accuracy: 0.5)
        }
    }
}
