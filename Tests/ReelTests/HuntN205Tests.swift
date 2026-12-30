import AVFoundation
import XCTest
@testable import Reel

/// Next Frame and Previous Frame in the extended engine: one press, the next picture in the window, whatever the rate; the clock on that
/// picture, so that Save Frame gives it.
@MainActor
final class HuntN205Tests: XCTestCase {
    private var scratch: URL!
    private var windows: [NSWindow] = []
    override func setUpWithError() throws { scratch = try X5.scratch("n205") }
    override func tearDownWithError() throws {
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = []
        try? FileManager.default.removeItem(at: scratch)
    }

    struct Film { let name: String; let rate: String; var sound = true; var filter = ""; var seconds = 8 }

    private func make(_ film: Film) throws -> URL {
        let url = scratch.appendingPathComponent(film.name)
        let webm = url.pathExtension == "webm"
        var args = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(film.rate):duration=\(film.seconds)"]
        if film.sound { args += ["-f", "lavfi", "-i", "sine=frequency=440:duration=\(film.seconds)"] }
        args += ["-vf", N205.numbering + film.filter]
        if !film.filter.isEmpty { args += ["-fps_mode", "passthrough", "-enc_time_base", "1/1000"] }
        args += webm ? ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "1M", "-g", "48", "-c:a", "libopus"]
            : ["-c:v", "libx264", "-preset", "ultrafast", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p", "-c:a", "aac"]
        try X5.ffmpeg(args + ["-y", url.path])
        return url
    }

    private var films: [Film] {
        [Film(name: "a.mkv", rate: "25"), Film(name: "b.mkv", rate: "25", sound: false), Film(name: "c.ts", rate: "24000/1001"),
         Film(name: "d.mp4", rate: "60000/1001", sound: false), Film(name: "e.webm", rate: "10", seconds: 10), Film(name: "f.ts", rate: "60000/1001"),
         Film(name: "g.mp4", rate: "24000/1001"), Film(name: "h.mkv", rate: "25", filter: ",settb=1/1000,setpts='floor(N*40+mod(N*N*17,33))'")]
    }

    /// The picture's number in the window and in the frame Save Frame would write now.
    private func wait(_ e: HybridEngine, for number: Int, _ limit: Double = 1.5) {
        // Until the picture is there and nothing moves any more.
        var at = -1.0, since = Date()
        K6.spin(limit) {
            if e.currentTime != at { at = e.currentTime; since = Date() }
            return N205.shown(e) == number && Date().timeIntervalSince(since) > 0.12
        }
    }

    private func saved(_ e: HybridEngine, _ generator: FFmpegFrameGenerator) throws -> Int {
        try N205.number(generator.frame(FrameRequest(seconds: e.currentTime, exact: true)).image)
    }

    private func check(_ e: HybridEngine, _ generator: FFmpegFrameGenerator, wanted: Int, _ what: String, wrong: inout [String]) throws {
        wait(e, for: wanted)
        let shown = N205.shown(e) ?? -1, made = try saved(e, generator)
        if shown != wanted || made != wanted { wrong.append("\(what): wanted \(wanted), window \(shown), saved \(made), clock \(e.currentTime)") }
    }

    // MARK: one press, one picture

    func testFortyPressesOneAfterAnotherForwardAndBack() throws {
        for film in films {
            let url = try make(film), e = try N205.open(url, windows: &windows), generator = FFmpegFrameGenerator(url: url)
            defer { e.shutdown() }
            var wrong: [String] = []
            for i in 1...40 {
                e.stepFrame(forward: true)
                try check(e, generator, wanted: i, "Next \(i)", wrong: &wrong)
                if wrong.count > 3 { break }
            }
            XCTAssertEqual(wrong, [], "\(film.name) at \(film.rate) forward")
            guard wrong.isEmpty else { continue }
            for i in (0..<40).reversed() {
                e.stepFrame(forward: false)
                try check(e, generator, wanted: i, "Previous to \(i)", wrong: &wrong)
                if wrong.count > 3 { break }
            }
            XCTAssertEqual(wrong, [], "\(film.name) at \(film.rate) back")
            // Nothing before the first picture.
            e.stepFrame(forward: false)
            K6.spin(0.4)
            XCTAssertEqual(N205.shown(e), 0, "\(film.name): Previous at the start")
        }
    }

    func testAHeldKeyCountsEveryPressAndStopsWhenLetGo() throws {
        for film in films {
            let url = try make(film), e = try N205.open(url, windows: &windows), generator = FFmpegFrameGenerator(url: url)
            defer { e.shutdown() }
            var wrong: [String] = []
            for _ in 0..<40 { e.stepFrame(forward: true); K6.spin(0.05) }
            try check(e, generator, wanted: 40, "40 Next at 20 a second", wrong: &wrong)
            let at = e.currentTime
            K6.spin(0.4)
            if e.currentTime != at { wrong.append("still moving after the last press: \(at) to \(e.currentTime)") }
            for _ in 0..<30 { e.stepFrame(forward: false); K6.spin(0.033) }
            try check(e, generator, wanted: 10, "30 Previous at 30 a second", wrong: &wrong)
            // All at once, both ways.
            for _ in 0..<12 { e.stepFrame(forward: true) }
            for _ in 0..<5 { e.stepFrame(forward: false) }
            try check(e, generator, wanted: 17, "12 Next and 5 Previous at once", wrong: &wrong)
            XCTAssertEqual(wrong, [], "\(film.name) at \(film.rate)")
        }
    }

    // MARK: after stepping, and elsewhere in the film

    func testPlayingGoesOnFromThePictureSteppedTo() throws {
        for film in [films[0], films[2], films[1]] {
            let url = try make(film), e = try N205.open(url, windows: &windows)
            defer { e.shutdown() }
            for _ in 0..<30 { e.stepFrame(forward: true); K6.spin(0.05) }
            wait(e, for: 30)
            let from = e.currentTime
            e.play()
            var low = from, high = from
            K6.spin(1.2) { let t = e.currentTime; low = min(low, t); high = max(high, t); return false }
            XCTAssertGreaterThanOrEqual(low, from - 0.001, "\(film.name): jumped back")
            XCTAssertEqual(high - from, 1.2, accuracy: 0.45, "\(film.name): the clock")
            XCTAssertEqual(e.statistics().audioUnderruns ?? 0, 0, "\(film.name): sound ran dry")
            e.pause()
            K6.spin(0.3)
            let shown = try XCTUnwrap(N205.shown(e))
            XCTAssertGreaterThan(shown, 45, "\(film.name): the pictures went on")
            e.stepFrame(forward: true)
            wait(e, for: shown + 1)
            XCTAssertEqual(N205.shown(e), shown + 1, "\(film.name): Next after pausing")
        }
    }

    func testFromAPlaceInTheMiddleAndAtTheEnd() throws {
        for film in [films[0], films[2], films[4]] {
            let url = try make(film), e = try N205.open(url, windows: &windows), generator = FFmpegFrameGenerator(url: url)
            defer { e.shutdown() }
            var wrong: [String] = []
            e.seek(to: 3.21)
            K6.spin(5) { e.lastSeekFirstFrameMs != nil }
            K6.spin(0.3)
            var here = try XCTUnwrap(N205.shown(e), "\(film.name)")
            for i in 1...8 { e.stepFrame(forward: false); try check(e, generator, wanted: here - i, "Previous \(i) after a jump", wrong: &wrong) }
            here -= 8
            for i in 1...10 { e.stepFrame(forward: true); try check(e, generator, wanted: here + i, "Next \(i) after it", wrong: &wrong) }
            // The end: the last picture stays, and Previous Frame from there is one back.
            let last = Int((Double(film.seconds) * (film.rate == "10" ? 10 : film.rate == "25" ? 25 : 24000.0 / 1001)).rounded(.up)) - 1
            e.seek(to: e.duration - 0.6)
            K6.spin(5) { e.lastSeekFirstFrameMs != nil }
            K6.spin(0.3)
            for _ in 0..<40 { e.stepFrame(forward: true); K6.spin(0.05) }
            try check(e, generator, wanted: last, "past the end", wrong: &wrong)
            let at = e.currentTime
            e.stepFrame(forward: true)
            K6.spin(0.5)
            if e.currentTime != at { wrong.append("Next after the last picture moved \(at) to \(e.currentTime)") }
            e.stepFrame(forward: false)
            try check(e, generator, wanted: last - 1, "Previous from the end", wrong: &wrong)
            XCTAssertEqual(wrong, [], "\(film.name)")
        }
    }

    // MARK: the pause in the middle of playing

    func testAfterAPauseTheClockStandsOnThePictureShown() throws {
        for film in [films[0], films[6], films[3]] {
            var long = film; long.seconds = 20
            let url = try make(long), e = try N205.open(url, windows: &windows), generator = FFmpegFrameGenerator(url: url)
            defer { e.shutdown() }
            var wrong: [String] = []
            for i in 0..<24 {
                e.play()
                K6.spin(0.25 + Double(i % 7) * 0.0061)
                e.pause()
                K6.spin(0.2)
                let shown = N205.shown(e) ?? -1, made = try saved(e, generator)
                if shown != made { wrong.append("pause \(i): window \(shown), saved \(made), clock \(e.currentTime)") }
            }
            print("N205 pause \(film.name) \(film.rate): \(wrong.count) of 24 apart")
            XCTAssertEqual(wrong, [], "\(film.name) at \(film.rate)")
        }
    }
}
