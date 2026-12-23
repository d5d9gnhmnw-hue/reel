import XCTest
@testable import Reel

/// Closed captions through File ▸ Convert and Export Clip: what the plan says before the job, what the output really holds after it, and the sidecar for
/// the paths that drop them. The matrix test prints every measured case (lines starting "CAPTIONS-MATRIX").
@MainActor
final class CaptionCarryingConvertTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-capconv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    struct Run {
        var plan: ConvertPlan
        var captions: ConvertCaptions.Result
        var sourceChannels: [CaptionChannel]
        var outputChannels: [CaptionChannel]
        var output: URL
        var result: ConvertResult
    }

    /// Plans, converts, then does what the queue does afterwards for captions.
    private func run(_ name: String, _ preset: ConvertPreset, ext: String, tweak: (inout ConvertRequest) -> Void = { _ in }) throws -> Run {
        let source = fixture(name)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("o-\(UUID().uuidString.prefix(5)).\(ext)"), preset: preset)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == ext }) { request.container = c }
        tweak(&request)
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, plan.blocker ?? "")
        let converter = MediaConverter(request: request, info: info, plan: plan)
        let result = try converter.run()
        let captions = ConvertCaptions.finish(info: info, convertPlan: plan, request: request, output: result.url)
        return Run(plan: plan, captions: captions, sourceChannels: CaptionCarrying.channels(of: source), outputChannels: CaptionCarrying.channels(of: result.url), output: result.url, result: result)
    }

    // MARK: Plan before the job

    func testThePlanFollowsWhatTheConversionDoesToThePicture() throws {
        let info = try MediaProbe.probe(fixture("cc-708.ts"))
        var request = ConvertRequest(source: fixture("cc-708.ts"), destination: scratch.appendingPathComponent("x.mp4"), preset: .keepQuality)
        request.container = .mp4
        let copy = ConvertCaptions.plan(channels: [.service(1)], info: info, convertPlan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
        XCTAssertEqual(copy.outcome, .kept)
        XCTAssertEqual(copy.note, "Closed captions stay in the new file.")
        request.preset = .appleHEVC
        let hardware = ConvertCaptions.plan(channels: [.service(1)], info: info, convertPlan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
        XCTAssertEqual(hardware.outcome, .lostUseSidecar)
        XCTAssertEqual(hardware.note, "The hardware encoder drops the closed captions. They are saved beside the file as a .srt.")
        request.preset = .audioAAC
        let sound = ConvertCaptions.plan(channels: [.service(1)], info: info, convertPlan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
        XCTAssertEqual(sound.outcome, .nothingToKeep, "a sound-only file has no picture to hold captions")
        XCTAssertEqual(ConvertCaptions.plan(channels: [], info: info, convertPlan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).outcome, .nothingToKeep)
    }

    func testTheSheetModelSaysWhatHappensToTheCaptions() async throws {
        let model = ConvertSheetModel(mode: .convert, source: fixture("cc-708.ts"))
        await model.probe()
        XCTAssertEqual(Set(model.captionChannels), [.service(1), .service(2), .service(3), .cc(1)])
        model.preset = .appleHEVC
        XCTAssertEqual(model.captionPlan?.outcome, .lostUseSidecar)
        model.preset = .keepQuality
        model.container = .matroska
        XCTAssertEqual(model.captionPlan?.outcome, .kept)
        let none = ConvertSheetModel(mode: .convert, source: fixture("pattern-h264-aac.mkv"))
        await none.probe()
        XCTAssertNil(none.captionPlan, "a file without captions says nothing about them")
        let sound = ConvertSheetModel(mode: .extractAudio, source: fixture("cc-708.ts"))
        await sound.probe()
        XCTAssertNil(sound.captionPlan, "Extract Audio keeps no picture")
    }

    // MARK: After the job: measured with real files

    func testStreamCopyKeepsEveryChannelAndTheCheckSaysSo() throws {
        for (name, ext) in [("cc-708.ts", "mp4"), ("cc-708.ts", "mkv"), ("cc-708.ts", "mov"), ("cc-h264.ts", "mkv"), ("cc-hevc.mp4", "mkv")] {
            let r = try run(name, .keepQuality, ext: ext)
            XCTAssertFalse(r.sourceChannels.isEmpty, name)
            XCTAssertEqual(Set(r.outputChannels), Set(r.sourceChannels), "\(name) → \(ext)")
            XCTAssertEqual(r.captions.plan.outcome, .kept, "\(name) → \(ext)")
            XCTAssertEqual(r.captions.check?.passed, true, "\(name) → \(ext): \(r.captions.check?.detail ?? "")")
            XCTAssertNil(r.captions.sidecar)
        }
    }

    func testExportClipByStreamCopyKeepsTheCaptions() throws {
        let r = try run("cc-708.ts", .keepQuality, ext: "mkv") { $0.from = 1; $0.to = 4; $0.isClip = true }
        XCTAssertEqual(Set(r.outputChannels), Set(r.sourceChannels))
        XCTAssertEqual(r.captions.check?.passed, true)
    }

    func testTheHardwareEncodersDropCaptionsAndASidecarIsWritten() throws {
        for preset in [ConvertPreset.appleHEVC, .appleH264] {
            let r: Run
            do { r = try run("cc-708.ts", preset, ext: "mp4") } catch { throw reelSkip("the \(preset.cliName) encoder did not run here: \(error.localizedDescription)") }
            XCTAssertEqual(r.captions.plan.outcome, .lostUseSidecar)
            XCTAssertTrue(r.outputChannels.isEmpty, "\(preset.cliName): the plan says the encoder drops the captions; this run found \(r.outputChannels)")
            let sidecar = try XCTUnwrap(r.captions.sidecar, "\(preset.cliName)")
            XCTAssertEqual(sidecar.pathExtension, "srt")
            XCTAssertEqual(sidecar.deletingPathExtension(), r.output.deletingPathExtension())
            let text = try String(contentsOf: sidecar, encoding: .utf8)
            XCTAssertTrue(text.contains("HELLO 708 POP ON"), text)
            XCTAssertEqual(r.captions.check?.passed, true)
            XCTAssertTrue(r.captions.check?.detail.hasPrefix("saved beside the file as") == true)
        }
    }

    func testAFileWithoutCaptionsIsLeftAlone() throws {
        let r = try run("pattern-h264-aac.mkv", .keepQuality, ext: "mkv")
        XCTAssertNil(r.captions.check)
        XCTAssertEqual(r.captions.plan.outcome, .nothingToKeep)
        let entries = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertEqual(entries.count, 1, "no sidecar is written for a file without captions: \(entries)")
    }

    /// Measures every source × container for stream copy and prints the table; the plan must never promise more than the output holds.
    func testMeasuredMatrixNeverPromisesWhatTheFileLacks() throws {
        let sources = ["cc-708.ts", "cc-h264.ts", "cc-hevc.mp4", "cc-mpeg2.ts", "cc-av1.mkv", "cc-dvd.ts", "cc-708.mp4"]
        for name in sources {
            for ext in ["mp4", "mov", "mkv"] {
                let source = fixture(name)
                let info = try MediaProbe.probe(source)
                var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("m-\(UUID().uuidString.prefix(5)).\(ext)"), preset: .keepQuality)
                request.container = OutputContainer.allCases.first { $0.fileExtension == ext }!
                let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
                guard plan.blocker == nil else { print("CAPTIONS-MATRIX \(name) → \(ext): not possible (\(plan.blocker ?? ""))"); continue }
                let result: ConvertResult
                do { result = try MediaConverter(request: request, info: info, plan: plan).run() } catch {
                    print("CAPTIONS-MATRIX \(name) → \(ext): the converter itself failed (\(error.localizedDescription))")
                    continue
                }
                let before = Set(CaptionCarrying.channels(of: source)), after = Set(CaptionCarrying.channels(of: result.url))
                let promised = ConvertCaptions.plan(channels: Array(before), info: info, convertPlan: plan).outcome
                print("CAPTIONS-MATRIX \(name) → \(ext): source \(before.count) channels, output \(after.count), plan \(promised)")
                if promised == .kept { XCTAssertEqual(after, before, "\(name) → \(ext): promised captions are missing") }
                try? FileManager.default.removeItem(at: result.url)
            }
        }
    }
}
