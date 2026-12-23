import XCTest
@testable import Reel

/// A Chromecast is sent no picture larger or faster than Google says its model takes (developers.google.com/cast/docs/media).
final class HuntV6ReceiverTests: HuntV6Case {
    private func info(_ codec: String, _ width: Int, _ height: Int, _ fps: Double) -> MediaInfo {
        var info = try! MediaProbe.probe(X5.fixture("pattern-h264-aac.mp4"))
        let at = info.streams.firstIndex { $0.kind == .video }!
        info.streams[at].codecName = codec
        info.streams[at].width = width; info.streams[at].height = height; info.streams[at].frameRate = fps
        info.streams[at].pixelFormat = "yuv420p"
        return info
    }

    private func plan(_ model: String?, _ codec: String, _ width: Int, _ height: Int, _ fps: Double = 24) -> StreamPlan {
        let info = info(codec, width, height, fps)
        let profile = model.flatMap { CastReceiverProfile.profile(model: $0) }
        return StreamPlan.make(info: info, h264Only: profile?.assess(info).convertToH264 ?? false, receiver: profile)
    }

    private func assertConverted(_ plan: StreamPlan, to codec: StreamPlan.EncodedVideo, _ limit: CastReceiverProfile.Limit, _ what: String, line: UInt = #line) {
        guard case .encode(let made, _) = plan.video else { return XCTFail("\(what): copied", line: line) }
        XCTAssertEqual(made, codec, what, line: line)
        XCTAssertEqual(plan.limit, limit, what, line: line)
    }

    func testA4KFilmIsBroughtTo1080pForAChromecast() {
        assertConverted(plan("Chromecast", "h264", 3840, 2160), to: .h264, .fullHD60, "4K H.264")
        assertConverted(plan("Google Nest Hub", "h264", 1920, 1080), to: .h264, .hd60, "1080p on a Nest Hub")
        assertConverted(plan("Google Nest Hub Max", "h264", 1280, 720, 60), to: .h264, .hd30, "60 pictures on a Nest Hub Max")
        XCTAssertNotNil(CastReceiverProfile.profile(model: "Chromecast")?.assess(info("h264", 3840, 2160, 24)).warning)
    }

    func testAReceiverThatPlaysHEVCKeeps4K() {
        assertConverted(plan("Chromecast Ultra", "h264", 3840, 2160), to: .hevc, .uhd60, "4K H.264 on an Ultra")
        assertConverted(plan("Chromecast with Google TV", "h264", 3840, 2160, 60), to: .hevc, .uhd60, "4K60 H.264 on Google TV")
        XCTAssertEqual(plan("Chromecast with Google TV", "h264", 3840, 2160, 30).video, .copy)
        XCTAssertEqual(plan("Google TV Streamer", "h264", 3840, 2160, 60).video, .copy)
        XCTAssertEqual(plan("Chromecast Ultra", "hevc", 3840, 2160, 60).video, .copy)
    }

    func testWhatFitsAndWhatIsUnknownStaysAsItWas() {
        for (width, height) in [(1920, 1080), (1920, 800), (1080, 1920)] { XCTAssertEqual(plan("Chromecast", "h264", width, height, 59.94).video, .copy, "\(width)x\(height)") }
        XCTAssertEqual(plan("Some New Stick", "h264", 3840, 2160, 120).video, .copy)
        XCTAssertEqual(plan(nil, "h264", 3840, 2160, 120).video, .copy)
        XCTAssertNil(CastReceiverProfile.profile(model: "Chromecast")?.assess(info("h264", 1920, 1080, 60)).warning)
    }

    func testTheStreamThatGoesOutIsTheSmallerOne() async throws {
        let big = try make("big.mp4", source: "testsrc2=size=2560x1440:rate=24", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"], seconds: 1)
        let facts = try facts(try await stream(big, receiver: "Chromecast").0)
        XCTAssertEqual(facts["width"], "1920"); XCTAssertEqual(facts["height"], "1080")
        XCTAssertEqual(facts["nb_read_frames"], "24")
    }

    func testAFasterPictureGoesOutAtTheReceiversRate() async throws {
        let fast = try make("fast.mp4", source: "testsrc2=size=640x360:rate=60", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"])
        let facts = try facts(try await stream(fast, receiver: "Google Nest Hub Max").0)
        XCTAssertEqual(Double(facts["nb_read_frames"] ?? "") ?? 0, 60, accuracy: 1)
        XCTAssertEqual(facts["width"], "640")
    }
}
