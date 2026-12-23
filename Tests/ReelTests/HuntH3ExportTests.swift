import XCTest
@testable import Reel

/// Hunt H3: Export Captions on a six-hour video, and exports whose original disappears part way.
final class HuntH3ExportTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("h3export") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// The caption fixture `loops` times over, with its timeline stretched by `stretch` (nothing is re-encoded).
    private func captioned(loops: Int, stretch: Double, name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        var args = ["-itsscale", String(stretch), "-stream_loop", String(loops - 1), "-i", X5.fixture("cc-h264.ts").path, "-map", "0:v", "-c", "copy"]
        args += ["-y", url.path]
        try X5.ffmpeg(args)
        return url
    }

    private func footprint() -> Int {
        var info = rusage_info_v2()
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0) } }
        return Int(info.ri_phys_footprint)
    }

    func testASixHourCaptionedVideoExportsEveryCueAtItsOwnTime() throws {
        let loops = 180, stretch = 21_600 / (180 * 5.026333)
        let one = try captioned(loops: 1, stretch: stretch, name: "one.mkv", in: scratch)
        let long = try captioned(loops: loops, stretch: stretch, name: "long.mkv", in: scratch)
        let info = try MediaProbe.probe(long)
        XCTAssertEqual(info.duration, 21_600, accuracy: 400)
        let base = CaptionExport.entries(from: try CaptionExport.collect(url: one, source: .channel(.cc(1))))
        XCTAssertFalse(base.isEmpty)
        let before = footprint()
        let began = Date()
        let cues = try CaptionExport.collect(url: long, source: .channel(.cc(1)))
        let list = CaptionExport.entries(from: cues)
        let target = scratch.appendingPathComponent("long.srt")
        let written = try CaptionExport.export(url: long, source: .channel(.cc(1)), to: target)
        let took = Date().timeIntervalSince(began)
        print(String(format: "H3 6h captions: %.0f s of video, %d entries, two reads in %.1f s, footprint grew %d MB, last at %.1f", info.duration, written, took, (footprint() - before) >> 20, list.last?.start ?? -1))
        XCTAssertEqual(written, list.count)
        XCTAssertEqual(Double(list.count), Double(base.count * loops), accuracy: Double(loops), "cues per loop")
        let period = info.duration / Double(loops)
        let last = try XCTUnwrap(base.last), lastLong = try XCTUnwrap(list.last)
        XCTAssertEqual(lastLong.text, last.text)
        XCTAssertEqual(lastLong.start, last.start + period * Double(loops - 1), accuracy: 2 * stretch / 30 + 1, "a late caption drifted")
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("05:5"), "times reach the last hour")
        XCTAssertLessThan(took, 120)
    }

    // MARK: The original goes away

    private func volume() throws -> X5SmallVolume {
        let made = X5SmallVolume(megabytes: 128, in: scratch, label: "H3Gone")
        try reelSkipUnless(made != nil, "hdiutil could not make or attach an image here")
        let v = made!
        addTeardownBlock { v.detach() }
        return v
    }

    private func pull(_ v: X5SmallVolume) { X5SmallVolume.run("/usr/bin/hdiutil", ["detach", v.mount.path, "-force", "-quiet"]) }

    func testACaptionExportWhoseDiskIsPulledSaysSoAndLeavesTheOldFile() throws {
        let v = try volume()
        let video = try captioned(loops: 120, stretch: 1, name: "gone.mkv", in: v.mount)
        let target = scratch.appendingPathComponent("captions.srt")
        try Data("old".utf8).write(to: target)
        var pulled = false
        var outcome = "threw"
        do {
            let n = try CaptionExport.export(url: video, source: .channel(.cc(1)), to: target, progress: { fraction in
                if !pulled, fraction > 0.2 { pulled = true; self.pull(v) }
            })
            outcome = "saved \(n) entries"
        } catch { print("H3 pulled captions: \(error.localizedDescription)") }
        XCTAssertTrue(pulled, "the disk was never pulled")
        XCTAssertEqual(outcome, "threw", "a cut-off export looked finished")
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
    }

    func testAConversionWhoseDiskIsPulledFailsAndSavesNothing() throws {
        let v = try volume()
        let video = v.mount.appendingPathComponent("gone.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=20", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", video.path])
        var request = ConvertRequest(source: video, destination: scratch.appendingPathComponent("short.mkv"), preset: .keepQuality)
        request.container = .matroska
        let info = try MediaProbe.probe(video)
        let converter = MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
        converter.stageHook = { if $0 == .midway { self.pull(v) } }
        XCTAssertThrowsError(try converter.run(), "a cut-off conversion looked finished")
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(atPath: scratch.path)).filter { $0.contains("short") }, [])
    }

    func testAGifWhoseDiskIsPulledIsNotSavedShort() throws {
        let v = try volume()
        let video = v.mount.appendingPathComponent("gone.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=20", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", video.path])
        let target = scratch.appendingPathComponent("short.gif")
        var options = GifExporter.Options()
        options.width = 320; options.start = 0; options.end = 20
        let exporter = GifExporter(source: video, destination: target, options: options)
        let pulled = StubServer.Counter()
        // The second pass: the palette is made, the pictures are being written.
        exporter.onProgress = { fraction in if fraction > 0.6, pulled.value == 0 { _ = pulled.next(); self.pull(v) } }
        var outcome = "threw"
        do { let r = try exporter.run(); outcome = "saved \(r.frames) pictures" } catch { print("H3 pulled gif: \(error.localizedDescription)") }
        XCTAssertEqual(pulled.value, 1, "the disk was never pulled")
        if outcome != "threw" { XCTAssertEqual(outcome, "saved 300 pictures", "a cut-off GIF looked finished") }
        else { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
    }
}
