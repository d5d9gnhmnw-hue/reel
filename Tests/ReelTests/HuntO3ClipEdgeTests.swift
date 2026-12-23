import XCTest
@testable import Reel

/// Lane O3, check of the lane: a wild picture time, the length check of a sound-only cut, very low picture rates, and a file that grew.
@MainActor
final class HuntO3ClipEdgeTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("o3edge") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func pictures(_ url: URL) throws -> Int {
        let d = try Demuxer(url: url)
        let index = try XCTUnwrap(d.info.primaryVideo?.index)
        var n = 0
        while true {
            guard case .packet(let p) = d.readPacket() else { return n }
            if p.streamIndex == index { n += 1 }
        }
    }

    private func clip(_ source: URL, to: Double, out: String, container: OutputContainer) throws -> (plan: ConvertPlan, request: ConvertRequest, info: MediaInfo, url: URL) {
        var r = ConvertRequest(source: source, destination: scratch.appendingPathComponent(out), preset: .keepQuality)
        r.container = container
        r.to = to; r.isClip = true
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        return (plan, r, info, try MediaConverter(request: r, info: info, plan: plan).run().url)
    }

    func testOnePictureWithAWildTimeDoesNotEndThePictureOfTheClip() throws {
        let source = scratch.appendingPathComponent("damaged.ts")
        let clean = scratch.appendingPathComponent("clean.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-f", "lavfi", "-i", "sine=d=12", "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", clean.path])
        try X5.ffmpeg(["-i", clean.path, "-c", "copy", "-bsf:v", "setts=pts=if(eq(N\\,60)\\,PTS+810000\\,PTS)", "-y", source.path])
        let made = try clip(source, to: 8, out: "clip.mkv", container: .matroska)
        let n = try pictures(made.url)
        XCTAssertGreaterThanOrEqual(n, 190, "the picture of the clip ends at the damaged one")
    }

    func testAPictureASecondKeepsTheLastPicturesOfAClip() throws {
        let source = scratch.appendingPathComponent("slow.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=1:duration=30", "-c:v", "libx264", "-bf", "3", "-x264-params", "b-adapt=0:keyint=20:min-keyint=20:scenecut=0", "-pix_fmt", "yuv420p", "-y", source.path])
        let made = try clip(source, to: 14.5, out: "clip.mp4", container: .mp4)
        XCTAssertGreaterThanOrEqual(try pictures(made.url), 15)
    }

    private func lengthCheck(_ source: URL, to: Double, output: URL, container: OutputContainer) throws -> ConvertVerify.Check {
        var r = ConvertRequest(source: source, destination: output, preset: .keepQuality)
        r.container = container
        r.to = to; r.isClip = true
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        return try XCTUnwrap(ConvertVerify.verify(plan: plan, source: info, request: r, output: output).first { $0.name == "Length" })
    }

    func testASoundOnlyCutThatIsFarTooShortFailsTheLengthCheck() throws {
        let source = scratch.appendingPathComponent("long.m4a"), short = scratch.appendingPathComponent("short.m4a")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=40", "-c:a", "aac", "-y", source.path])
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=23", "-c:a", "aac", "-y", short.path])
        let check = try lengthCheck(source, to: 30, output: short, container: .ipod)
        XCTAssertFalse(check.passed, check.detail)
    }

    func testACopiedPictureCutThatIsTooShortFailsTheLengthCheck() throws {
        let source = scratch.appendingPathComponent("v.mp4"), short = scratch.appendingPathComponent("short.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", source.path])
        try X5.ffmpeg(["-i", source.path, "-t", "7.8", "-c", "copy", "-bsf:v", "noise=drop=gte(n\\,195)", "-y", short.path])
        let check = try lengthCheck(source, to: 8, output: short, container: .mp4)
        XCTAssertFalse(check.passed, check.detail)
    }

    func testAFileThatWentOnPastItsReportedEndIsRecordedToWhereThePlayerIs() {
        XCTAssertEqual(RecordingRegistry.clipEnd(from: 10, position: 90, furthest: 90, reachedEnd: 60), 90)
        XCTAssertEqual(RecordingRegistry.clipEnd(from: 10, position: 3, furthest: 60, reachedEnd: 60), 60)
    }

    func testDeepReorderingAndTheLengthCheck() throws {
        for (codec, extra) in [("libx264", { (b: Int) in ["-bf", "\(b)", "-x264-params", "b-adapt=0:keyint=250:min-keyint=250:scenecut=0"] }),
                               ("libx265", { (b: Int) in ["-x265-params", "bframes=\(b):b-adapt=0:keyint=250:min-keyint=250:scenecut=0:log-level=none"] })] {
            for b in codec == "libx264" ? [3, 8, 16] : [3, 4] {
                let source = scratch.appendingPathComponent("\(codec)-\(b).mkv")
                try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=10", "-c:v", codec, "-preset", "ultrafast"] + extra(b) + ["-pix_fmt", "yuv420p", "-y", source.path])
                var worst = 0.0, failed: [String] = []
                for step in 0..<20 {
                    let to = 5 + Double(step) * 0.04
                    var r = ConvertRequest(source: source, destination: scratch.appendingPathComponent("c-\(codec)-\(b)-\(step).mkv"), preset: .keepQuality)
                    r.container = .matroska; r.to = to; r.isClip = true
                    let info = try MediaProbe.probe(source)
                    let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
                    let result = try MediaConverter(request: r, info: info, plan: plan).run()
                    let checks = ConvertVerify.verify(plan: plan, source: info, request: r, output: result.url, measuredSeconds: result.mediaSeconds)
                    let out = try MediaProbe.probe(result.url)
                    worst = max(worst, out.duration - to)
                    for c in checks where !c.passed { failed.append("to \(String(format: "%.2f", to)): \(c.name) \(c.detail)") }
                }
                XCTAssertEqual(failed, [], "\(codec) with \(b) B-pictures")
                XCTAssertLessThanOrEqual(worst, Double(b) / 25 + 0.01)
            }
        }
    }
}
