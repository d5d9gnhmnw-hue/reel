import CFFmpeg
import XCTest
@testable import Reel

/// 2.0.5, where three lanes meet: a browser's recording names no rate. What is converted from it does not say 1000 a second either, a limit asked for holds,
/// and the check of its length takes a good file and refuses one that lost a second.
@MainActor
final class HuntM205RateTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("m205rate") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// Uneven times in milliseconds, the track's stated picture length taken out.
    private func browser(rate: Int) throws -> URL {
        let made = scratch.appendingPathComponent("made\(rate).mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(rate):duration=6", "-vf", "settb=1/1000,setpts='floor(N*1000/\(rate)+random(1)*\(400 / rate))'", "-fps_mode", "passthrough",
                       "-enc_time_base", "1/1000", "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-y", made.path])
        let file = try AdvO1Case.MKV(made)
        var bytes = file.data
        for tracks in file.all(0x1654_AE6B) { for t in file.kids(tracks) { for n in file.kids(t) where n.id == 0x23E383 {
            bytes[n.at] = 0xEC; bytes[n.at + 1] = 0x80 | UInt8(n.end - n.at - 2); for i in n.at + 2..<n.end { bytes[i] = 0 }
        } } }
        let url = scratch.appendingPathComponent("browser\(rate).mkv")
        try Data(bytes).write(to: url)
        return url
    }

    private func convert(_ url: URL, to name: String, limit: Double? = nil) throws -> (plan: ConvertPlan, request: ConvertRequest, source: MediaInfo, made: MediaInfo, seconds: Double?) {
        let info = try MediaProbe.probe(url)
        var request = ConvertRequest(source: url, destination: scratch.appendingPathComponent(name), preset: .appleHEVC)
        request.maxFrameRate = limit
        var plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        for i in plan.tracks.indices { if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = "libx264"; v.tenBit = false; plan.tracks[i].action = .encodeVideo(v) } }
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        return (plan, request, info, try MediaProbe.probe(result.url), result.mediaSeconds)
    }

    /// An encoder chooses the level a player must have by the rate it is told: 320 by 180 at 1000 a second asks for level 4, at 30 for 1.3.
    func testTheEncoderIsNotToldAThousand() throws {
        _ = try convert(browser(rate: 30), to: "a.mp4")
        let demuxer = try Demuxer(url: scratch.appendingPathComponent("a.mp4"))
        let index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        let level = try XCTUnwrap(demuxer.context.pointee.streams[index]).pointee.codecpar.pointee.level
        print("M205 the converted recording asks for level \(level)")
        XCTAssertLessThanOrEqual(level, 21)
    }

    func testALimitHoldsForARecordingThatStatesNoRate() throws {
        for limit in [20.0, 60.0] {
            let made = try convert(browser(rate: 30), to: "l\(Int(limit)).mp4", limit: limit)
            let rate = made.made.primaryVideo?.frameRate ?? -1
            print("M205 at most \(limit): \(rate), \(made.made.duration) s")
            XCTAssertEqual(rate, limit, accuracy: 0.5)
            XCTAssertEqual(made.made.duration, 6, accuracy: 0.12)
        }
    }

    func testTheLengthCheckTakesGoodFilesAndRefusesShortOnes() throws {
        for rate in [5, 10, 15, 30] {
            let url = try browser(rate: rate), name = "c\(rate).mp4"
            let made = try convert(url, to: name)
            func failed(_ output: URL, _ seconds: Double?) -> [String] {
                ConvertVerify.verify(plan: made.plan, source: made.source, request: made.request, output: output, measuredSeconds: seconds).filter { !$0.passed && $0.name == "Length" }.map(\.detail)
            }
            print("M205 \(rate) a second: source \(made.source.duration), made \(made.made.duration)")
            XCTAssertEqual(failed(scratch.appendingPathComponent(name), made.seconds), [], "\(rate) a second")
            let short = scratch.appendingPathComponent("short\(rate).mp4")
            try X5.ffmpeg(["-i", scratch.appendingPathComponent(name).path, "-t", "4.8", "-c:v", "libx264", "-preset", "ultrafast", "-y", short.path])
            XCTAssertEqual(failed(short, made.seconds).count, 1, "\(rate) a second, 1.2 s lost")
        }
    }
}
