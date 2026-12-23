import XCTest
@testable import Reel

/// The Apple H.264 preset on a source whose pictures carry closed captions. The hardware H.264 encoder's own caption insertion made it stop with
/// "Invalid data found when processing input" for any such picture, at every size (the 160x90 caption fixtures were only the first ones noticed); with
/// the insertion off the file is written, and the captions are kept the way the caption rules already say hardware encoders keep them (a sidecar).
@MainActor
final class ConvertHardwareCaptionEncodeTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x10-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func testAppleH264ConvertsCaptionCarryingPicturesWithNothingElseSet() throws {
        let source = fixture("cc-708.ts")
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "fixture missing")
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("plain.mp4"), preset: .appleH264)
        request.container = .mp4
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        let result: ConvertResult
        do { result = try MediaConverter(request: request, info: info, plan: plan).run() }
        catch { return XCTFail("the hardware H.264 encoder stopped on a picture with captions: \(error)") }
        let converted = try MediaProbe.probe(result.url)
        XCTAssertEqual(converted.primaryVideo?.codecName, "h264")
        XCTAssertEqual(converted.primaryVideo?.width, 160)
        XCTAssertEqual(converted.duration, info.duration, accuracy: 0.5)
        let captions = ConvertCaptions.finish(info: info, convertPlan: plan, request: request, output: result.url)
        guard case .lostUseSidecar = captions.plan.outcome else { return XCTFail("this preset cannot carry the captions, so they go to a sidecar; outcome: \(captions.plan.outcome)") }
        XCTAssertNotNil(captions.sidecar, "the captions the encoder cannot carry go to a sidecar")
    }
}
