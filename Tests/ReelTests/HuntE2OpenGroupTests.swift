import CFFmpeg
import XCTest
@testable import Reel

/// Open groups of pictures: a new decoder that starts at a key picture cannot make the pictures that follow it in the file but are shown before it.
/// Whoever decodes from a jump leaves them out, whether the jump went through an index (MKV, MP4) or not (.ts).
final class HuntE2OpenGroupTests: XCTestCase {
    private static let h264 = ["-c:v", "libx264", "-preset", "fast", "-pix_fmt", "yuv420p", "-x264-params", "open-gop=1:b-adapt=0:bframes=3:scenecut=0:keyint=50:min-keyint=1"]
    private static let hevc = ["-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-x265-params", "open-gop=1:b-adapt=0:bframes=3:scenecut=0:keyint=50:min-keyint=50:log-level=error"]
    private static let cases: [(String, [String])] = [("a.mkv", h264), ("a.mp4", h264), ("a.ts", h264), ("b.mkv", hevc), ("b.mp4", hevc + ["-tag:v", "hvc1"]), ("b.ts", hevc)]
    private static var made: [String: URL] = [:]

    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures") }

    /// 30 s at 25 fps: a key picture every 2 s.
    private func file(_ name: String, _ video: [String]) throws -> URL {
        try Fixtures.make("e2-open-\(name)", ["-vf", "fps=25"] + video + ["-c:a", "aac"], seconds: 30)
    }

    private var scratch: URL { Fixtures.dir }

    /// After a jump: no picture of the key picture's group that is shown before it (only the converter and GIF export ask for that).
    func testAReaderThatDecodesIsNotHandedLeadingPictures() throws {
        for (name, video) in Self.cases {
            let url = try file(name, video)
            func shown(_ drops: Bool, _ target: Double) throws -> (key: Double, earliest: Double) {
                let demuxer = try Demuxer(url: url)
                demuxer.dropsLeadingPictures = drops
                let index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
                demuxer.setActiveStreams([index])
                try demuxer.seek(to: target)
                var key: Double?, earliest = Double.infinity, count = 0
                while count < 40, case .packet(let p) = demuxer.readPacket() {
                    guard p.streamIndex == index, let t = FFmpeg.seconds(p.pts, demuxer.timeBase(index)) else { continue }
                    if key == nil { XCTAssertTrue(p.isKeyframe, "\(name): starts on a picture that is not a key picture"); key = t }
                    count += 1
                    earliest = min(earliest, t)
                }
                return (try XCTUnwrap(key, name), earliest)
            }
            for target in [9.0, 15.3, 20.1] {
                let kept = try shown(true, target)
                XCTAssertGreaterThanOrEqual(kept.earliest, kept.key - 0.001, "\(name) at \(target): a picture shown before the key picture was handed on")
            }
        }
    }

    /// The player's window is left as it was: a jump in a file with an index hands its decoder every picture.
    func testThePlayersReaderKeepsTheLeadingPictures() throws {
        let url = try file("a.mkv", Self.h264)
        let demuxer = try Demuxer(url: url)
        let index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        demuxer.setActiveStreams([index])
        try demuxer.seek(to: 9)
        var key: Double?, earlier = 0, count = 0
        while count < 40, case .packet(let p) = demuxer.readPacket() {
            guard p.streamIndex == index, let t = FFmpeg.seconds(p.pts, demuxer.timeBase(index)) else { continue }
            if let key { if t < key - 0.001 { earlier += 1 } } else { key = t }
            count += 1
        }
        XCTAssertGreaterThan(earlier, 0, "the fixture has no leading pictures, or the window lost them")
    }

    func testAGIFFromTheMiddleIsMade() throws {
        for (name, video) in Self.cases {
            let url = try file(name, video)
            for start in [9.1, 15.3] {
                var options = GifExporter.Options()
                options.start = start; options.end = start + 2; options.width = 160; options.frameRate = 10
                let destination = scratch.appendingPathComponent("e2-\(name)-\(Int(start)).gif")
                do {
                    let result = try GifExporter(source: url, destination: destination, options: options).run()
                    XCTAssertEqual(result.frames, 20, accuracy: 1, "\(name) from \(start)")
                } catch { XCTFail("\(name) from \(start): \(error.localizedDescription)") }
                try? FileManager.default.removeItem(at: destination)
            }
        }
    }

    func testAReEncodedClipHasItsFirstPictures() throws {
        for (name, video) in Self.cases {
            let url = try file(name, video)
            var request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("e2-clip-\(name).mp4"), preset: .appleH264)
            request.container = .mp4
            request.from = 9.1; request.to = 13.1; request.isClip = true
            try? FileManager.default.removeItem(at: request.destination)
            let info = try MediaProbe.probe(url)
            let made = try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run().url
            let demuxer = try Demuxer(url: made)
            let index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
            var count = 0
            while case .packet(let p) = demuxer.readPacket() { if p.streamIndex == index { count += 1 } }
            XCTAssertEqual(count, 100, accuracy: 2, name)
        }
    }

    /// A guard: Save Frame copes through its software retry.
    func testASavedPictureIsTheOneAskedFor() throws {
        for (name, video) in Self.cases {
            let url = try file(name, video)
            // Around a key picture at 20 s: the pictures just before it belong to its group in the file.
            for time in [19.92, 20.0, 20.7] {
                let made = try FFmpegFrameGenerator(url: url).frame(FrameRequest(seconds: time, exact: true))
                XCTAssertEqual(try XCTUnwrap(made.time), time, accuracy: 0.05, "\(name) at \(time)")
            }
        }
    }

    /// A jump in a joined recording (by byte) starts on a key picture too.
    func testAJumpInAJoinedRecordingStartsOnAKeyPicture() throws {
        let url = try E1Joined.join("e2-open-joined.ts", [try E1Joined.part("e2-open-j1.ts", Self.h264, offset: 0, seconds: 8),
                                                           try E1Joined.part("e2-open-j2.ts", Self.h264, offset: 500, seconds: 8)])
        let demuxer = try Demuxer(url: url)
        demuxer.joinTimeline()
        let index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        for target in [3.0, 11.5, 14.0] {
            try demuxer.seek(to: target)
            var first: Bool?
            while first == nil, case .packet(let p) = demuxer.readPacket() { if p.streamIndex == index { first = p.isKeyframe } }
            XCTAssertEqual(first, true, "at \(target)")
        }
    }
}
