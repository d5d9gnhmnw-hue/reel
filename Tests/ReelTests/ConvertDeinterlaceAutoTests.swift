import XCTest
@testable import Reel

/// Lane Z, item 1: Convert deinterlaces an interlaced source by itself ("Automatic"), leaves a progressive one alone even when its header says
/// interlaced, and keeps the owner's word when the choice is Always or Never.
@MainActor
final class ConvertDeinterlaceAutoTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }

    private func plan(_ name: String, _ edit: (inout ConvertRequest) -> Void) throws -> ConvertPlan {
        let source = fixture(name)
        var request = ConvertRequest(source: source, destination: URL(fileURLWithPath: "/tmp/z-none.mp4"), preset: .appleH264)
        edit(&request)
        return ConvertPlanner.plan(info: try MediaProbe.probe(source), request: request, sourceBytes: nil)
    }

    func testTheDetectorReadsThePicturesNotTheHeader() throws {
        let interlaced = try XCTUnwrap(InterlaceDetector.detect(info: try MediaProbe.probe(fixture("interlaced-mpeg2-tff.ts"))))
        XCTAssertTrue(interlaced.interlaced, interlaced.text)
        // The header of this file says top field first; every picture says progressive.
        let liar = try XCTUnwrap(InterlaceDetector.detect(info: try MediaProbe.probe(fixture("progressive-tagged-interlaced.mkv"))))
        XCTAssertFalse(liar.interlaced, liar.text)
        XCTAssertGreaterThan(liar.framesChecked, 0)
        let plain = try XCTUnwrap(InterlaceDetector.detect(info: try MediaProbe.probe(fixture("pattern-h264-aac.mp4"))))
        XCTAssertFalse(plain.interlaced)
    }

    func testAutomaticDeinterlacesOnlyWhatIsInterlaced() throws {
        let yes = try plan("interlaced-mpeg2-tff.ts") { $0.deinterlaceAutomatic = true }
        XCTAssertTrue(yes.notes.contains { $0.contains("deinterlaced") && $0.contains("Automatic") }, "\(yes.notes)")
        XCTAssertTrue(yes.videoEncode?.deinterlace == true)
        let no = try plan("progressive-tagged-interlaced.mkv") { $0.deinterlaceAutomatic = true }
        XCTAssertTrue(no.notes.contains { $0.contains("not interlaced") }, "\(no.notes)")
        XCTAssertFalse(no.videoEncode?.deinterlace == true)
    }

    func testTheOwnersWordBeatsTheDetector() throws {
        let never = try plan("interlaced-mpeg2-tff.ts") { $0.deinterlaceAutomatic = false; $0.deinterlace = false }
        XCTAssertFalse(never.videoEncode?.deinterlace == true)
        let always = try plan("pattern-h264-aac.mp4") { $0.deinterlace = true }
        XCTAssertTrue(always.videoEncode?.deinterlace == true)
    }

    func testTheSheetDefaultsToAutomaticAndHandsItOverOnlyForPresetsThatReencode() {
        let model = ConvertSheetModel(mode: .convert, source: URL(fileURLWithPath: "/tmp/none.mp4"), context: ConvertSheetModel.Context(), defaults: ExportPreferences(defaults: MemoryDefaults()))
        model.preset = .appleHEVC
        var r = model.request(destination: URL(fileURLWithPath: "/tmp/out.mp4"))
        XCTAssertTrue(r.deinterlaceAutomatic); XCTAssertFalse(r.deinterlace)
        model.deinterlaceMode = .off
        r = model.request(destination: URL(fileURLWithPath: "/tmp/out.mp4"))
        XCTAssertFalse(r.deinterlaceAutomatic); XCTAssertFalse(r.deinterlace)
        model.preset = .keepQuality
        model.deinterlaceMode = .automatic
        r = model.request(destination: URL(fileURLWithPath: "/tmp/out.mp4"))
        XCTAssertFalse(r.deinterlaceAutomatic, "Keep Quality never touches the picture")
    }

    /// A real conversion with nothing but the default: the combing is gone.
    func testAnAutomaticConversionRemovesTheCombing() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg needed")
        let source = fixture("interlaced-mpeg2-tff.ts")
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("z-auto-\(UUID().uuidString.prefix(6)).mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        var request = ConvertRequest(source: source, destination: out, preset: .appleH264)
        request.deinterlaceAutomatic = true
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        _ = try MediaConverter(request: request, info: info, plan: plan).run()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-i", out.path, "-vf", "idet", "-an", "-f", "null", "-"]
        let err = Pipe(); p.standardError = err; p.standardOutput = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let line = try XCTUnwrap(text.split(separator: "\n").last { $0.contains("Multi frame detection") })
        let n = line.split(separator: " ").compactMap { Int($0) }
        XCTAssertGreaterThanOrEqual(n.count, 3)
        let total = Double(n.reduce(0, +))
        XCTAssertLessThan(Double(n[0] + n[1]) / max(total, 1), 0.2, String(line))
    }

    /// Found while capturing the Convert sheet for an interlaced file: the sheet re-plans on every redraw on the main thread, and the plan
    /// used to decode pictures right there to find out whether the file is interlaced. That belongs to the probe, off the main thread.
    func testTheSheetNeverDecodesPicturesOnTheMainThreadToPlan() async throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("d1-\(UUID().uuidString).mkv")
        try FileManager.default.copyItem(at: fixture("interlaced-h264-1080i.mkv"), to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let info = try MediaProbe.probe(copy)
        var request = ConvertRequest(source: copy, destination: URL(fileURLWithPath: "/tmp/z-none.mp4"), preset: .appleH264)
        request.deinterlaceAutomatic = true
        request.interlaceFromCacheOnly = true
        let started = Date()
        let early = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5, "planning for the sheet must not decode pictures")
        XCTAssertFalse(early.notes.contains { $0.contains("Automatic") }, "nothing is known about the pictures before the probe: \(early.notes)")
        // The sheet's probe finds it off the main thread, and the next plan reads it.
        let model = ConvertSheetModel(mode: .convert, source: copy)
        await model.probe()
        let late = try XCTUnwrap(model.currentPlan)
        XCTAssertTrue(late.notes.contains { $0.contains("interlaced") && $0.contains("Automatic") }, "the probe finds it: \(late.notes)")
    }
}
