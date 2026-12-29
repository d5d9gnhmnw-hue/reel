import XCTest
@testable import Reel

/// Lane F204: two programs on clocks of their own, the second one's size hidden from the first look. Nothing is encoded but the source (libx264); the conversion copies.
final class HuntF204ProgramTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("f204programs")
    }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    func testTheProgramWhoseSizeWasHiddenIsConverted() throws {
        let file = scratch.appendingPathComponent("two.ts")
        var hidden = false
        for _ in 0..<40 where !hidden {
            try HuntY2Media.twoPrograms(at: file)
            hidden = try Demuxer(url: file).info.videoStreams.contains { $0.width == 0 }
        }
        try reelSkipUnless(hidden, "no file with a hidden size in 40 tries")
        let info = try MediaProbe.forConverting(file)
        XCTAssertEqual(info.videoStreams.map(\.width).sorted(), [320, 640])
        var request = ConvertRequest(source: file, destination: scratch.appendingPathComponent("out.mkv"), preset: .keepQuality)
        request.container = .matroska
        request.program = ShownProgram(program: 2)
        let plan = ConvertPlanner.plan(info: info, request: request)
        XCTAssertNil(plan.blocker)
        let result = try MediaConverter(request: request, info: info, plan: plan, interrupt: IOInterruptToken()).run()
        XCTAssertEqual(try MediaProbe.forConverting(result.url).videoStreams.map(\.width), [640])
    }
}
