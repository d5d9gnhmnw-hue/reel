import XCTest
@testable import Reel

/// Convert next to VLC's: the Opus audio preset, a picture-rate cap, HDR converted to standard range on request, and deinterlacing while converting.
final class ConvertRoundupTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }

    private func run(_ source: URL, preset: ConvertPreset, container: OutputContainer = .mp4, _ edit: (inout ConvertRequest) -> Void = { _ in }) throws -> (url: URL, result: ConvertResult, plan: ConvertPlan) {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let out = Fixtures.dir.appendingPathComponent("round-\(UUID().uuidString.prefix(6)).\(preset.isAudioOnly ? (preset == .audioOpus ? "opus" : "m4a") : container.fileExtension)")
        var request = ConvertRequest(source: source, destination: out, preset: preset)
        request.container = container
        edit(&request)
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, plan.blocker ?? "")
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        return (out, result, plan)
    }

    private func ffmpeg(_ args: [String]) throws -> (out: Data, err: String) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-y"] + args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (data, text)
    }

    // MARK: Opus

    func testTheOpusPresetMakesAnOpusFileAndTheEncoderIsLinked() throws {
        let (url, result, plan) = try run(fixture("tone.flac"), preset: .audioOpus)
        XCTAssertEqual(plan.container, .opus)
        XCTAssertTrue(plan.tracks.contains { $0.actionDescription.lowercased().contains("opus") }, "\(plan.tracks.map(\.actionDescription))")
        _ = result
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.audioStreams.first?.codecName, "opus")
        XCTAssertLessThanOrEqual(info.audioStreams.first?.channels ?? 9, 2)
        XCTAssertEqual(info.duration, try MediaProbe.probe(fixture("tone.flac")).duration, accuracy: 0.2)
        XCTAssertTrue(ConvertPreset.audioOpus.isAudioOnly)
        XCTAssertEqual(ConvertPreset.named("opus"), .audioOpus)
    }

    func testOpusIsOfferedInTheSheetAndAudioExtraction() {
        XCTAssertTrue(ConvertSheetModel.Mode.convert.presets.contains(.audioOpus))
        XCTAssertTrue(ConvertSheetModel.Mode.extractAudio.presets.contains(.audioOpus))
    }

    // MARK: Frame-rate cap

    func testASixtyPicturesASecondFileCanBeCappedAtThirty() throws {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let src = Fixtures.dir.appendingPathComponent("round-60fps.mp4")
        if !FileManager.default.fileExists(atPath: src.path) {
            _ = try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=60:duration=3", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30", src.path])
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: src.path), "fixture could not be made")
        let (url, _, plan) = try run(src, preset: .appleH264) { $0.maxFrameRate = 30 }
        XCTAssertTrue(plan.notes.contains { $0.contains("limited to 30 pictures a second") }, "\(plan.notes)")
        let v = try XCTUnwrap(try MediaProbe.probe(url).primaryVideo)
        XCTAssertEqual(v.frameRate, 30, accuracy: 0.6)
        let frames = try ffmpeg(["-i", url.path, "-map", "0:v", "-c", "copy", "-f", "null", "-"]).err
        XCTAssertTrue(frames.contains("frame="), frames)
        let (url2, _, plan2) = try run(src, preset: .appleH264) { $0.maxFrameRate = 120 }
        XCTAssertFalse(plan2.notes.contains { $0.contains("pictures a second") }, "a cap above the file's rate changes nothing")
        XCTAssertEqual(try XCTUnwrap(try MediaProbe.probe(url2).primaryVideo).frameRate, 60, accuracy: 0.6)
    }

    // MARK: HDR on request

    func testHDRIsConvertedToStandardRangeOnRequest() throws {
        let src = fixture("hdr10-pq.mp4")
        let kept = try run(src, preset: .appleHEVC)
        let mapped = try run(src, preset: .appleHEVC) { $0.hdrHandling = .toneMap }
        XCTAssertTrue(try XCTUnwrap(try MediaProbe.probe(kept.url).primaryVideo).isHDR, "automatic keeps HDR in HEVC")
        let v = try XCTUnwrap(try MediaProbe.probe(mapped.url).primaryVideo)
        XCTAssertFalse(v.isHDR, "tone mapped to standard range")
        XCTAssertEqual(v.bitDepth, 8)
        XCTAssertTrue(mapped.plan.notes.contains { $0.contains("converted to standard range on request") }, "\(mapped.plan.notes)")
        XCTAssertFalse(mapped.plan.notes.contains { $0.hasPrefix("HDR is kept") })
    }

    // MARK: Deinterlacing

    func testDeinterlacingWhileConvertingRemovesTheCombing() throws {
        let src = fixture("interlaced-mpeg2-tff.ts")
        let plain = try run(src, preset: .appleH264)
        let clean = try run(src, preset: .appleH264) { $0.deinterlace = true }
        func interlacedShare(_ url: URL) throws -> Double {
            let report = try ffmpeg(["-i", url.path, "-vf", "idet", "-an", "-f", "null", "-"]).err
            // "Multi frame detection: TFF: 120 BFF: 0 Progressive: 3 Undetermined: 1"
            guard let line = report.split(separator: "\n").last(where: { $0.contains("Multi frame detection") }) else { return -1 }
            let numbers = line.split(separator: " ").compactMap { Int($0) }
            guard numbers.count >= 3 else { return -1 }
            let total = Double(numbers.reduce(0, +))
            return total > 0 ? Double(numbers[0] + numbers[1]) / total : -1
        }
        let before = try interlacedShare(plain.url), after = try interlacedShare(clean.url)
        print("DEINTERLACE interlaced share of frames: plain \(before), deinterlaced \(after) · \(clean.result.pathDescription)")
        XCTAssertGreaterThan(before, 0.5, "the fixture is interlaced and stays so without the switch")
        XCTAssertLessThan(after, 0.2)
        XCTAssertTrue(clean.plan.notes.contains { $0.contains("deinterlaced") })
    }

    // MARK: The sheet

    @MainActor
    func testTheSheetHandsTheNewChoicesOverOnlyForPresetsThatReencode() {
        let model = ConvertSheetModel(mode: .convert, source: URL(fileURLWithPath: "/tmp/none.mp4"), context: ConvertSheetModel.Context(), defaults: ExportPreferences(defaults: MemoryDefaults()))
        model.maxFrameRate = 30; model.toneMapHDR = true; model.deinterlace = true
        model.preset = .appleHEVC
        var r = model.request(destination: URL(fileURLWithPath: "/tmp/out.mp4"))
        XCTAssertEqual(r.maxFrameRate, 30); XCTAssertEqual(r.hdrHandling, .toneMap); XCTAssertTrue(r.deinterlace)
        model.preset = .keepQuality
        r = model.request(destination: URL(fileURLWithPath: "/tmp/out.mp4"))
        XCTAssertNil(r.maxFrameRate); XCTAssertEqual(r.hdrHandling, .automatic); XCTAssertFalse(r.deinterlace, "Keep Quality never touches the picture")
    }
}
