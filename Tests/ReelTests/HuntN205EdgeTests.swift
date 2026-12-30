import AVFoundation
import XCTest
@testable import Reel

/// Next and Previous Frame where a film is not the plain case.
@MainActor
final class HuntN205EdgeTests: XCTestCase {
    private var scratch: URL!
    private var windows: [NSWindow] = []
    override func setUpWithError() throws { scratch = try X5.scratch("n205edge") }
    override func tearDownWithError() throws {
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = []
        try? FileManager.default.removeItem(at: scratch)
    }

    private func make(_ name: String, rate: String = "25", seconds: Int = 8, sound: [String]? = ["-c:a", "aac"], soundSeconds: Int? = nil,
                      video: [String] = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p"]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        var args = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(rate):duration=\(seconds)"]
        if sound != nil { args += ["-f", "lavfi", "-i", "sine=frequency=440:duration=\(soundSeconds ?? seconds)"] }
        args += ["-vf", N205.numbering] + video + (sound ?? [])
        try X5.ffmpeg(args + ["-y", url.path])
        return url
    }

    private func settle(_ e: HybridEngine, _ number: Int, _ limit: Double = 3) {
        var at = -1.0, since = Date()
        K6.spin(limit) {
            if e.currentTime != at { at = e.currentTime; since = Date() }
            return N205.shown(e) == number && Date().timeIntervalSince(since) > 0.12
        }
    }

    /// `count` presses, each checked in the window and against Save Frame's picture.
    private func walk(_ e: HybridEngine, _ url: URL, from: Int, count: Int, forward: Bool, _ name: String) throws {
        var wrong: [String] = []
        for i in 1...count {
            let wanted = forward ? from + i : from - i
            e.stepFrame(forward: forward)
            settle(e, wanted)
            let shown = N205.shown(e) ?? -1
            let made = try N205.number(FFmpegFrameGenerator(url: url).frame(FrameRequest(seconds: e.currentTime, exact: true)).image)
            if shown != wanted || made != wanted { wrong.append("press \(i): wanted \(wanted), window \(shown), saved \(made), clock \(e.currentTime)") }
            if wrong.count > 3 { break }
        }
        XCTAssertEqual(wrong, [], "\(name) \(forward ? "forward" : "back")")
    }

    func testSoundThatEndsBeforeThePictureAndDolbySoundAndOpenGroups() throws {
        for (name, sound, soundSeconds, video) in [
            ("short.mkv", ["-c:a", "aac"], 1, nil as [String]?),
            ("dolby.mkv", ["-c:a", "eac3"], 8, nil),
            ("ac3.ts", ["-c:a", "ac3"], 8, nil),
            ("open.ts", ["-c:a", "aac"], 8, ["-c:v", "libx264", "-preset", "fast", "-x264-params", "open-gop=1:keyint=24:bframes=3", "-pix_fmt", "yuv420p"]),
            ("vp9.webm", ["-c:a", "libopus"], 8, ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-pix_fmt", "yuv420p"]),
        ] {
            let url = try video.map { try make(name, sound: sound, soundSeconds: soundSeconds, video: $0) } ?? make(name, sound: sound, soundSeconds: soundSeconds)
            let e = try N205.open(url, windows: &windows)
            defer { e.shutdown() }
            try walk(e, url, from: 0, count: 40, forward: true, name)
            try walk(e, url, from: 40, count: 30, forward: false, name)
        }
    }

    /// Ten seconds between key pictures: the way back goes over one, and a held key does not fall behind for good.
    func testAFilmWithFarApartKeyPictures() throws {
        let url = try make("far.mkv", rate: "60", seconds: 14, video: ["-c:v", "libx264", "-preset", "ultrafast", "-g", "600", "-pix_fmt", "yuv420p"])
        let e = try N205.open(url, windows: &windows)
        defer { e.shutdown() }
        e.seek(to: 10.1)
        K6.spin(8) { e.lastSeekFirstFrameMs != nil }
        K6.spin(0.5)
        let from = try XCTUnwrap(N205.shown(e))
        XCTAssertEqual(from, 606)
        let began = Date()
        for _ in 0..<60 { e.stepFrame(forward: false); K6.spin(0.033) }
        settle(e, from - 60, 8)
        print("N205 far apart: 60 presses at 30 a second served \(String(format: "%.2f", Date().timeIntervalSince(began))) s after the first")
        XCTAssertEqual(N205.shown(e), from - 60)
        try walk(e, url, from: from - 60, count: 10, forward: true, "far.mkv after going back")
    }

    func testHDRPlayedByThisEngine() throws {
        let url = try make("hdr.mkv", rate: "24000/1001", video: ["-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
            "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:bframes=3:keyint=48:log-level=error"])
        let e = try N205.open(url, windows: &windows)
        defer { e.shutdown() }
        let at = { e.currentTime * 24000 / 1001 }
        for i in 1...30 {
            e.stepFrame(forward: true)
            K6.spin(2) { abs(at() - Double(i)) < 0.05 }
            XCTAssertEqual(at(), Double(i), accuracy: 0.05, "Next \(i)")
        }
        for i in (10..<30).reversed() {
            e.stepFrame(forward: false)
            K6.spin(3) { abs(at() - Double(i)) < 0.05 }
            XCTAssertEqual(at(), Double(i), accuracy: 0.05, "Previous to \(i)")
        }
    }

    /// Interlaced, shown as two pictures a frame: a press is one field, both ways.
    func testAStepOfAnInterlacedFilmIsOneField() throws {
        let url = try make("i.ts", rate: "50", video: ["-c:v", "libx264", "-preset", "fast", "-flags", "+ilme+ildct", "-x264-params", "tff=1", "-g", "48", "-pix_fmt", "yuv420p"])
        let e = try N205.open(url, windows: &windows)
        defer { e.shutdown() }
        var choice = DeinterlaceChoice()
        choice.mode = .on
        e.setDeinterlace(choice)
        K6.spin(1.5)
        e.seek(to: 2)
        K6.spin(8) { e.lastSeekFirstFrameMs != nil }
        K6.spin(0.5)
        var last = e.currentTime
        var steps: [Double] = []
        for forward in Array(repeating: true, count: 12) + Array(repeating: false, count: 12) {
            e.stepFrame(forward: forward)
            K6.spin(0.6) { abs(e.currentTime - last) > 0.001 }
            K6.spin(0.1)
            steps.append(e.currentTime - last)
            last = e.currentTime
        }
        print("N205 fields: double rate \(e.decodePathCounts?.decoder ?? "-") \(steps.map { String(format: "%.3f", $0) })")
        let field = 1.0 / 100
        for (i, step) in steps.enumerated() where i != 0 { XCTAssertEqual(step, i < 12 ? field : -field, accuracy: 0.002, "press \(i + 1)") }
    }

    /// The slider or a chapter right after Previous Frame: the presses not yet served are forgotten.
    func testAJumpRightAfterStepsBackGoesWhereItWasSentAndStays() throws {
        let url = try make("jump.mkv")
        let e = try N205.open(url, windows: &windows)
        defer { e.shutdown() }
        e.seek(to: 5)
        K6.spin(8) { e.lastSeekFirstFrameMs != nil }
        K6.spin(0.4)
        for _ in 0..<8 { e.stepFrame(forward: false) }
        e.seek(to: 2)
        XCTAssertEqual(e.currentTime, 2, accuracy: 0.001)
        K6.spin(2)
        XCTAssertEqual(e.currentTime, 2, accuracy: 0.001)
        XCTAssertEqual(N205.shown(e), 50)
    }

    func testVideoOffAndPlayWhileAStepBackIsOnItsWay() throws {
        let url = try make("off.mkv")
        let e = try N205.open(url, windows: &windows)
        defer { e.shutdown() }
        e.seek(to: 3)
        K6.spin(8) { e.lastSeekFirstFrameMs != nil }
        K6.spin(0.4)
        // Play pressed at once after Previous: it plays.
        for _ in 0..<3 { e.stepFrame(forward: false) }
        e.play()
        K6.spin(1.5)
        XCTAssertTrue(e.isPlaying)
        XCTAssertGreaterThan(e.currentTime, 3.6)
        e.pause()
        K6.spin(0.3)
        e.setVideoOff(true)
        K6.spin(1.5)
        let at = e.currentTime
        e.stepFrame(forward: true)
        K6.spin(0.5)
        XCTAssertEqual(e.currentTime - at, 0.04, accuracy: 0.005)
        e.stepFrame(forward: false)
        K6.spin(1)
        XCTAssertEqual(e.currentTime, at, accuracy: 0.005)
    }
}
