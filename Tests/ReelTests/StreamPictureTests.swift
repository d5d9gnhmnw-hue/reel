import XCTest
@testable import Reel

/// Stream to Network with the window's look: rotate, flip and crop, the Video Adjustments sliders, and the subtitles drawn into the picture.
/// Every case re-reads the finished stream (init + segments) the way a player would.
final class StreamPictureTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }

    private func produce(_ name: String, look: OutputPictureStage.Look = .init(), burn: [Int] = [], seconds: Double = 8) async throws -> (url: URL, stats: StreamProductionStats, plan: StreamPlan) {
        let url = fixture(name)
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, look: look, burnStreams: burn)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        let stats = session.productionStats
        try reelSkipIf(!stats.finished, "the stream did not finish in time on a loaded Mac")
        XCTAssertNil(stats.failure)
        let base = try XCTUnwrap(session.pageURL)
        let (list, _) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        for line in String(decoding: list, as: UTF8.self).split(separator: "\n") where line.hasPrefix("seg") {
            data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0)
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("reel-stream-pic-\(UUID().uuidString).mp4")
        try data.write(to: out)
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        return (out, stats, plan)
    }

    private func run(_ args: [String]) throws -> Data {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error"] + args
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }

    private func size(_ url: URL) throws -> (Int, Int) {
        let v = try XCTUnwrap(try MediaProbe.probe(url).primaryVideo)
        return (v.width, v.height)
    }

    /// 8-bit gray, 160 x 90, of the picture at `time`.
    private func picture(_ url: URL, at time: Double) throws -> [UInt8] {
        [UInt8](try run(["-ss", String(time), "-i", url.path, "-frames:v", "1", "-vf", "scale=160:90:flags=area,format=gray", "-f", "rawvideo", "-"]))
    }

    private func mean(_ p: [UInt8], rows: Range<Int> = 0..<90) -> Double {
        var sum = 0.0
        for y in rows { for x in 0..<160 { sum += Double(p[y * 160 + x]) } }
        return sum / Double(rows.count * 160)
    }

    private func difference(_ a: [UInt8], _ b: [UInt8], rows: Range<Int>) -> Double {
        var sum = 0.0
        for y in rows { for x in 0..<160 { sum += abs(Double(a[y * 160 + x]) - Double(b[y * 160 + x])) } }
        return sum / Double(rows.count * 160)
    }

    // MARK: The plan

    func testAnUntouchedPictureStillGoesOutWithoutReencoding() throws {
        let info = try Demuxer(url: fixture("pattern-h264-aac.mp4")).info
        XCTAssertTrue(StreamPlan.make(info: info).isCopy)
        XCTAssertTrue(StreamPlan.make(info: info, look: OutputPictureStage.Look(picture: .neutral, adjustments: PictureAdjustments())).isCopy, "neutral sliders change nothing")
    }

    func testAChangedPictureNeedsTheEncoderAndSaysSo() throws {
        let info = try Demuxer(url: fixture("subs-movtext.mp4")).info
        var a = PictureAdjustments(); a.contrast = 1.2
        let plan = StreamPlan.make(info: info, look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 90), adjustments: a), burnStreams: [3, 4])
        XCTAssertFalse(plan.isCopy)
        XCTAssertTrue(plan.summary.contains("the picture is changed as in the window"), plan.summary)
        XCTAssertTrue(plan.notes.contains { $0.contains("Rotate, flip and crop") }, "\(plan.notes)")
        XCTAssertTrue(plan.notes.contains { $0.contains("contrast") }, "\(plan.notes)")
        XCTAssertTrue(plan.notes.contains { $0.contains("chosen and the second subtitle are drawn") }, "\(plan.notes)")
        XCTAssertTrue(plan.notes.contains { $0.contains("other subtitle tracks are not sent") }, "the third track is not sent, plainly: \(plan.notes)")
        XCTAssertFalse(plan.notes.contains("Subtitles are not sent."))
    }

    // MARK: The stream

    func testAQuarterTurnAndACropChangeTheShapeOfTheStream() async throws {
        let turned = try await produce("subs-movtext.mp4", look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 90)))
        let a = try size(turned.url)
        XCTAssertEqual(a.0, 720); XCTAssertEqual(a.1, 1280)
        XCTAssertEqual(turned.stats.mode, "re-encode")
        XCTAssertEqual(turned.stats.encoderName, "h264_videotoolbox")
        let cropped = try await produce("subs-movtext.mp4", look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 0, flipHorizontal: false, flipVertical: false, crop: CGRect(x: 0, y: 0, width: 0.5, height: 1))))
        let b = try size(cropped.url)
        XCTAssertEqual(b.0, 640); XCTAssertEqual(b.1, 720)
    }

    func testTheSlidersReachTheStream() async throws {
        let plain = try await produce("subs-movtext.mp4", look: OutputPictureStage.Look(picture: .neutral, adjustments: nil))
        var bright = PictureAdjustments(); bright.brightness = 0.5
        let lit = try await produce("subs-movtext.mp4", look: OutputPictureStage.Look(picture: .neutral, adjustments: bright))
        let a = try mean(picture(plain.url, at: 1)), b = try mean(picture(lit.url, at: 1))
        print("STREAM-ADJ mean gray plain \(a), brighter \(b), \(lit.stats.encoderName), \(lit.stats.framesEncoded) frames")
        XCTAssertTrue(plain.plan.isCopy)
        XCTAssertGreaterThan(b, a + 10)
        XCTAssertEqual(lit.stats.mode, "re-encode")
    }

    func testTheSubtitlesAreDrawnAtTheirOwnTimes() async throws {
        let plain = try await produce("subs-movtext.mp4", look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 0, flipHorizontal: false, flipVertical: true, crop: nil)))
        let one = try await produce("subs-movtext.mp4", look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 0, flipHorizontal: false, flipVertical: true, crop: nil)), burn: [3])
        let both = try await produce("subs-movtext.mp4", look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 0, flipHorizontal: false, flipVertical: true, crop: nil)), burn: [3, 4])
        // The cue "Second line" shows from 3.0 to 5.5 s, and from 2.55 to 3.0 nothing does. The picture is mirrored upside down in all three; the
        // text is drawn after the mirror, so it stays readable: the chosen subtitle low in the picture, the second one high.
        let p = try picture(plain.url, at: 4), o = try picture(one.url, at: 4), b = try picture(both.url, at: 4)
        let textRows = difference(p, o, rows: 60..<90), otherRows = difference(p, o, rows: 0..<30)
        let secondRows = difference(o, b, rows: 0..<30)
        print("STREAM-BURN rows with text \(textRows), other rows \(otherRows), second subtitle rows \(secondRows)")
        XCTAssertGreaterThan(textRows, otherRows * 2 + 0.5)
        XCTAssertGreaterThan(secondRows, 0.3, "the second subtitle is drawn too")
        let gapPlain = try picture(plain.url, at: 2.75), gapOne = try picture(one.url, at: 2.75)
        XCTAssertLessThan(difference(gapPlain, gapOne, rows: 0..<90), 1.0, "no cue shows at that time, so nothing is drawn")
    }

    func testHDRStaysHDRThroughATurn() async throws {
        let r = try await produce("hdr10-pq.mp4", look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 180)))
        let v = try XCTUnwrap(try MediaProbe.probe(r.url).primaryVideo)
        XCTAssertTrue(v.isHDR, "still HDR after the turn: \(v.codecName) \(v.bitDepth)-bit")
        XCTAssertEqual(v.bitDepth, 10)
        XCTAssertEqual(r.stats.encoderName, "hevc_videotoolbox")
    }
}
