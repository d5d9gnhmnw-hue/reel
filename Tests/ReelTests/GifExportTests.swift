import CFFmpeg
import ImageIO
import XCTest
@testable import Reel

/// File ▸ Export Animated GIF…: two-pass palette through the linked libavfilter, bounded range, three widths, three rates, plain refusals.
final class GifExportTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }
    private func scratch(_ name: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("gif-\(UUID().uuidString)-\(name)") }

    private func export(_ name: String, width: Int = 320, fps: Int = 10, from: Double = 0.5, to: Double = 4) throws -> (GifExporter.Result, URL) {
        let out = scratch("out.gif")
        var options = GifExporter.Options()
        options.width = width; options.frameRate = fps; options.start = from; options.end = to
        return (try GifExporter(source: fixture(name), destination: out, options: options).run(), out)
    }

    func testTheLinkedLibraryHasTheTwoPaletteFilters() {
        XCTAssertNotNil(avfilter_get_by_name("palettegen"))
        XCTAssertNotNil(avfilter_get_by_name("paletteuse"))
        XCTAssertNotNil(avcodec_find_encoder_by_name("gif"))
    }

    func testTheGIFHasTheRangeTheWidthTheRateAndLoopsForever() throws {
        let (result, url) = try export("pattern-h264-aac.mp4", width: 320, fps: 10, from: 0.5, to: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let facts = try XCTUnwrap(GifCheck.read(url))
        XCTAssertEqual(facts.width, 320)
        XCTAssertEqual(facts.height, 180)
        XCTAssertEqual(facts.frames, 35, accuracy: 2, "3.5 s at 10 pictures a second")
        XCTAssertEqual(facts.seconds, 3.5, accuracy: 0.25)
        XCTAssertTrue(facts.loops, "loops forever")
        XCTAssertEqual(result.frames, facts.frames)
        XCTAssertEqual(result.bytes, (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        // An independent reader agrees.
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), facts.frames)
        let first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(first.width, 320)
        print("GIF-EXPORT 320x180 10 fps 3.5 s: \(result.bytes) bytes, \(result.frames) frames, \(String(format: "%.1f", result.speed))x real time, hardware decode \(result.hardwareDecode)")
    }

    func testEveryWidthAndRateComesOutAsAsked() throws {
        for width in GifExporter.widths {
            for fps in GifExporter.frameRates {
                let (result, url) = try export("pattern-h264-aac.mp4", width: width, fps: fps, from: 1, to: 2)
                defer { try? FileManager.default.removeItem(at: url) }
                let facts = try XCTUnwrap(GifCheck.read(url), "\(width) \(fps)")
                XCTAssertEqual(facts.width, width)
                XCTAssertEqual(facts.frames, fps, accuracy: 2, "1 s at \(fps)")
                XCTAssertEqual(result.width, width)
            }
        }
    }

    func testTheSecondPassUsesAPaletteMadeFromTheClip() throws {
        // A clip of flat color bands needs very few distinct colors; a 256-color default palette would dither it. The GIF's global palette is used
        // by every frame, and the busy clip is far bigger than the flat one at the same size.
        let (flat, flatURL) = try export("bands-sdr.mp4", width: 320, fps: 10, from: 0, to: 3)
        let (busy, busyURL) = try export("pattern-h264-aac.mp4", width: 320, fps: 10, from: 0, to: 3)
        defer { try? FileManager.default.removeItem(at: flatURL); try? FileManager.default.removeItem(at: busyURL) }
        XCTAssertLessThan(flat.bytes * 5, busy.bytes)
        print("GIF-EXPORT sizes 320 wide, 10 fps, 3 s: flat bands \(flat.bytes) bytes, busy pattern \(busy.bytes) bytes")
        let estimate = GifExporter.estimatedBytes(width: 320, aspect: 16.0 / 9.0, frameRate: 10, seconds: 3)
        XCTAssertGreaterThan(estimate, flat.bytes)
        XCTAssertLessThan(Double(estimate), Double(busy.bytes) * 3, "the estimate is the right order of size for a busy clip")
        XCTAssertGreaterThan(Double(estimate), Double(busy.bytes) / 3)
    }

    func testTheRangeIsBoundedAtThirtySeconds() {
        var options = GifExporter.Options()
        options.start = 10; options.end = 100
        XCTAssertEqual(options.seconds, 30)
        options.end = 12
        XCTAssertEqual(options.seconds, 2)
        options.end = 5
        XCTAssertEqual(options.seconds, 0)
        XCTAssertEqual(GifExporter.widths, [320, 480, 640])
        XCTAssertEqual(GifExporter.frameRates, [10, 15, 24])
    }

    func testARangeLongerThanThirtySecondsOnlyExportsThirty() throws {
        // The fixture is 6 s long; the limit is checked through the options the exporter really runs with.
        let (result, url) = try export("pattern-h264-aac.mp4", width: 320, fps: 10, from: 0, to: 600)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(result.mediaSeconds, 30)
        XCTAssertEqual(result.frames, 60, accuracy: 3, "only the 6 s the file has")
    }

    func testAnHDRVideoIsRefusedPlainly() throws {
        let hdr = try MediaProbe.probe(fixture("hdr10-pq.mp4"))
        let why = try XCTUnwrap(GifExporter.refusal(info: hdr, rangeStart: 0, rangeEnd: 3))
        XCTAssertTrue(why.contains("HDR"), why)
        let sdr = try MediaProbe.probe(fixture("pattern-h264-aac.mp4"))
        XCTAssertNil(GifExporter.refusal(info: sdr, rangeStart: 0, rangeEnd: 3))
        XCTAssertEqual(GifExporter.refusal(info: sdr, rangeStart: nil, rangeEnd: nil), "Set an A–B range first (Playback ▸ A–B Loop).")
        XCTAssertEqual(GifExporter.refusal(info: sdr, rangeStart: 2, rangeEnd: 2.1), "Set an A–B range first (Playback ▸ A–B Loop).")
        XCTAssertEqual(GifExporter.refusal(info: nil, rangeStart: 0, rangeEnd: 3), "Open a video first.")
    }

    func testCancellingStopsTheExportAndLeavesNoFile() throws {
        let out = scratch("cancelled.gif")
        var options = GifExporter.Options()
        options.start = 0; options.end = 5
        let token = IOInterruptToken()
        token.cancel()
        XCTAssertThrowsError(try GifExporter(source: fixture("pattern-h264-aac.mp4"), destination: out, options: options, interrupt: token).run()) {
            XCTAssertEqual($0 as? ConvertError, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }

    func testAnUnreadableSourceFailsInPlainWordsAndLeavesNoFile() {
        let out = scratch("none.gif")
        var options = GifExporter.Options()
        options.end = 3
        XCTAssertThrowsError(try GifExporter(source: root.appendingPathComponent("Package.swift"), destination: out, options: options).run())
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }

    @MainActor
    func testTheMenuItemSaysWhyItIsOff() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(model.gifExportReason, MenuReasons.noVideo)
        model.open(fixture("pattern-h264-aac.mp4"))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(model.gifExportReason, "Set an A–B range first (Playback ▸ A–B Loop).")
        model.abLoop.a = 1
        model.abLoop.b = 4
        XCTAssertNil(model.gifExportReason)
        model.close()
        model.open(fixture("hdr10-pq.mp4"))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        model.abLoop.a = 1
        model.abLoop.b = 4
        XCTAssertTrue(model.gifExportReason?.contains("HDR") == true, model.gifExportReason ?? "nil")
        model.close()
    }

    @MainActor
    func testTheSheetShowsTheRangeTheLimitAndALiveEstimate() {
        let model = GifExportModel(source: fixture("pattern-h264-aac.mp4"), rangeStart: 10, rangeEnd: 70, aspect: 16.0 / 9.0)
        XCTAssertEqual(model.seconds, 30)
        XCTAssertTrue(model.rangeText.contains("the first 30 s are used"), model.rangeText)
        model.width = 320; model.frameRate = 10
        let small = model.estimateText
        model.width = 640; model.frameRate = 24
        XCTAssertNotEqual(small, model.estimateText, "the estimate follows the choices")
        XCTAssertEqual(model.height, 360)
        XCTAssertEqual(model.frames, 720)
        XCTAssertTrue(model.estimateText.contains("720 pictures"))
        XCTAssertEqual(model.suggestedName(), "pattern-h264-aac.gif")
    }

    @MainActor
    func testTheSheetModelExportsAndReportsAndTheStatisticsRowShowsWhileItRuns() async throws {
        let model = GifExportModel(source: fixture("pattern-h264-aac.mp4"), rangeStart: 0, rangeEnd: 5, aspect: 16.0 / 9.0)
        model.width = 640; model.frameRate = 24
        let out = scratch("sheet.gif")
        defer { try? FileManager.default.removeItem(at: out) }
        model.export(to: out)
        var sawRow: String?
        let deadline = Date().addingTimeInterval(60)
        while model.isRunning, Date() < deadline {
            if let text = ConversionActivity.shared.statisticsText { sawRow = text }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case .done(let text) = model.phase else { return XCTFail("\(model.phase)") }
        XCTAssertTrue(text.hasPrefix("Saved sheet.gif") || text.contains(".gif"), text)
        XCTAssertNotNil(model.savedURL)
        XCTAssertNil(ConversionActivity.shared.statisticsText, "the row is gone when the job is")
        print("GIF-EXPORT statistics row while running: \(sawRow ?? "never seen")")
        XCTAssertTrue(sawRow?.contains("real time") == true && sawRow?.contains("hardware: yes") == true, sawRow ?? "nil")
    }

    @MainActor
    func testTheConversionRowFormat() {
        let activity = ConversionActivity()
        XCTAssertNil(activity.statisticsText)
        let id = UUID()
        activity.begin(id: id, title: "Clip.mp4")
        XCTAssertEqual(activity.statisticsText, "Clip.mp4 · starting")
        activity.update(id: id, speed: 3.24, hardware: true, fraction: 0.2)
        XCTAssertEqual(activity.statisticsText, "Clip.mp4 · 3.2× real time · hardware: yes")
        activity.update(id: id, speed: 12, hardware: false, fraction: 0.5)
        XCTAssertEqual(activity.statisticsText, "Clip.mp4 · 12.0× real time · hardware: no")
        activity.update(id: id, speed: 40, hardware: nil, fraction: 0.9)
        XCTAssertEqual(activity.statisticsText, "Clip.mp4 · 40.0× real time")
        activity.end(id: id)
        XCTAssertNil(activity.statisticsText)
    }

    @MainActor
    func testARealConversionShowsTheRowWithHardwareYes() async throws {
        let queue = ConversionQueue()
        let out = scratch("conv.mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        var request = ConvertRequest(source: fixture("pattern-h264-aac.mp4"), destination: out, preset: .appleHEVC)
        request.quality = 0.6
        let job = queue.enqueue(request, title: "conv.mp4")
        var seen: String?
        let deadline = Date().addingTimeInterval(90)
        while job.state.isActive, Date() < deadline {
            if let text = ConversionActivity.shared.statisticsText, text.contains("real time") { seen = text }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(job.state, .finished)
        print("CONVERSION-ROW \(seen ?? "never seen")")
        let row = try XCTUnwrap(seen, "the row never carried a speed")
        XCTAssertTrue(row.contains("hardware: yes"), row)
        XCTAssertNil(ConversionActivity.shared.statisticsText)
    }
}
