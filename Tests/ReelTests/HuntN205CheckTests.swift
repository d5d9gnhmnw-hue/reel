import AVFoundation
import XCTest
@testable import Reel

/// Next and Previous Frame, what the check of N205 found: Play after steps, pictures that stand for seconds, a new run at the picture stepped to,
/// the last pictures of a Dolby Vision film.
@MainActor
final class HuntN205CheckTests: XCTestCase {
    private var scratch: URL!
    private var windows: [NSWindow] = []
    override func setUpWithError() throws { scratch = try X5.scratch("n205check") }
    override func tearDownWithError() throws {
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = []
        try? FileManager.default.removeItem(at: scratch)
    }

    private nonisolated static let h264 = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p"]
    private func make(_ name: String, rate: String = "25", seconds: Int = 8, sound: [String] = ["-c:a", "aac"], soundSeconds: Int? = nil, filter: String = "",
                      video: [String] = HuntN205CheckTests.h264) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        var args = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(rate):duration=\(seconds)", "-f", "lavfi", "-i", "sine=frequency=440:duration=\(soundSeconds ?? seconds)",
                    "-vf", N205.numbering + filter]
        if !filter.isEmpty { args += ["-fps_mode", "passthrough", "-enc_time_base", "1/1000"] }
        // (Sound and pictures beside each other in the file, as a recorder writes them: the encoder holds none back.)
        try X5.ffmpeg(args + video + sound + ["-max_interleave_delta", "0", "-y", url.path])
        return url
    }

    /// Four seconds at 25 a second; the picture of number 49 stands for `gap` seconds more.
    private func still(_ name: String, gap: Int) throws -> URL {
        let webm = name.hasSuffix("webm")
        return try make(name, seconds: 4, sound: ["-c:a", webm ? "libopus" : "aac"], soundSeconds: 4 + gap, filter: ",settb=1/1000,setpts='N*40+if(lt(N,50),0,\(gap)*1000)'",
                        video: webm ? ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "1M", "-g", "48"] : Self.h264)
    }

    private func go(_ e: HybridEngine, to seconds: Double) {
        e.seek(to: seconds)
        K6.spin(3) { e.lastSeekFirstFrameMs != nil }
        K6.spin(0.5)
    }

    private func settle(_ e: HybridEngine, _ number: Int, _ limit: Double = 3) { K6.spin(limit) { N205.shown(e) == number } }

    /// The film goes on at once after any number of presses (it stood as long as the steps were, 2.4 s after 60, because the sound had to come after).
    func testPlayAfterStepsStartsAtOnce() throws {
        for (name, sound) in [("aac.mkv", "aac"), ("ac3.ts", "ac3"), ("eac3.mkv", "eac3")] {
            let e = try N205.open(make(name, seconds: 14, sound: ["-c:a", sound]), windows: &windows)
            defer { e.shutdown() }
            for steps in [1, 12, 25, 60, -5] {
                go(e, to: 5)
                for _ in 0..<abs(steps) { e.stepFrame(forward: steps > 0); K6.spin(0.03) }
                K6.spin(0.4)
                let at = e.currentTime, began = Date()
                e.play()
                K6.spin(4) { e.currentTime > at + 0.005 }
                let stood = Date().timeIntervalSince(began) - (e.currentTime - at)
                print("N205 check: \(name) after \(steps) presses stood \(String(format: "%.0f", stood * 1000)) ms")
                XCTAssertLessThan(stood, 0.4, "\(name) after \(steps) presses")
                XCTAssertLessThan(e.firstAudioTimestamp ?? 99, at + 0.05, "\(name) after \(steps) presses: silent at first")
                K6.spin(0.3)
                XCTAssertEqual(e.statistics().audioUnderruns ?? 0, 0, "\(name) after \(steps) presses")
                e.pause()
                K6.spin(0.1)
            }
        }
    }

    /// Another sound track (or a sound delay, or Play after steps) begins a new run at the picture shown: it stays.
    func testANewRunAtThePictureSteppedToKeepsIt() throws {
        for (name, rate) in [("r.mp4", "24000/1001"), ("r60.mp4", "60000/1001"), ("r.mkv", "24000/1001"), ("r25.mp4", "25")] {
            let e = try N205.open(make(name, rate: rate), windows: &windows)
            defer { e.shutdown() }
            go(e, to: 1)
            let from = try XCTUnwrap(N205.shown(e))
            for i in 1...8 {
                e.stepFrame(forward: true)
                settle(e, from + i)
                K6.spin(0.1)
                e.selectAudioTrack(e.selectedAudioTrackID)
                K6.spin(0.35)
                XCTAssertEqual(N205.shown(e), from + i, "\(name)")
                if N205.shown(e) != from + i { break }
            }
        }
    }

    /// A slide, a still screen: Next goes over it, however long it stands, from pictures before it and from inside it.
    func testNextGoesOverAPictureThatStandsForSeconds() throws {
        for (name, gap) in [("s3.mkv", 3), ("s8.mkv", 8), ("s20.mkv", 20), ("s8.webm", 8)] {
            let e = try N205.open(still(name, gap: gap), windows: &windows)
            defer { e.shutdown() }
            var wrong: [String] = []
            for i in 1...55 {
                e.stepFrame(forward: true)
                settle(e, i, 6)
                if N205.shown(e) != i { wrong.append("press \(i): \(N205.shown(e) ?? -1) at \(e.currentTime)"); break }
            }
            XCTAssertEqual(wrong, [], name)
            go(e, to: 2.4)
            e.stepFrame(forward: true)
            settle(e, 50, 6)
            XCTAssertEqual(N205.shown(e), 50, "\(name) from inside the still")
            e.stepFrame(forward: false)
            settle(e, 49, 6)
            XCTAssertEqual(N205.shown(e), 49, "\(name) back into it")
        }
    }

    /// Slides with sound: Previous shows the slide before, and Play from there has its sound at once (it was silent until the next slide).
    func testPreviousOverSlidesThenPlayHasSoundAtOnce() throws {
        for (name, every, key) in [("slides1.mkv", 1.0, "1"), ("slides5.mkv", 5.0, "1"), ("slides5g.mkv", 5.0, "48")] {
            let e = try N205.open(make(name, rate: "1", seconds: 9, soundSeconds: Int(9 * every), filter: ",settb=1/1000,setpts='N*\(Int(every * 1000))'",
                                       video: ["-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-g", key, "-pix_fmt", "yuv420p"]), windows: &windows)
            defer { e.shutdown() }
            go(e, to: every * 6 + 0.01)
            for i in 1...4 {
                e.stepFrame(forward: false)
                settle(e, 6 - i, 5)
                XCTAssertEqual(N205.shown(e), 6 - i, "\(name) press \(i)")
            }
            K6.spin(0.3)
            let at = e.currentTime
            XCTAssertEqual(at, every * 2, accuracy: 0.001, name)
            e.play()
            K6.spin(0.8)
            XCTAssertLessThan(e.firstAudioTimestamp ?? 99, at + 0.05, "\(name): silent at first")
            XCTAssertGreaterThan(e.currentTime, at + 0.3, name)
            e.pause()
        }
    }

    /// Sound that plays later than the picture lies further back in the file: the reading stopped behind it after some 20 presses.
    func testStepsWithASoundDelay() throws {
        let e = try N205.open(make("delay.mkv", seconds: 14), windows: &windows)
        defer { e.shutdown() }
        for delay in [2.0, 5.0, -2.0] {
            e.audioDelay = delay
            go(e, to: 8.01)
            for i in 1...30 {
                e.stepFrame(forward: true)
                settle(e, 200 + i)
                XCTAssertEqual(N205.shown(e), 200 + i, "delay \(delay)")
                if N205.shown(e) != 200 + i { break }
            }
        }
    }

    /// Compressed pictures, handed to the layer in decoding order: every one, up to the last.
    func testDolbyVisionStepsToEveryPicture() throws {
        for name in ["dv-p81-rpu.mkv", "dv-p5-tagged.mkv"] {
            let e = try N205.open(X5.fixture(name), windows: &windows)
            defer { e.shutdown() }
            XCTAssertTrue(e.decoderDescription.contains("system Dolby Vision decoder"), e.decoderDescription)
            let at = { e.currentTime * 24 }
            for i in Array(1..<48) + (20..<47).reversed() {
                e.stepFrame(forward: Double(i) > at())
                K6.spin(2.5) { abs(at() - Double(i)) < 0.05 }
                XCTAssertEqual(at(), Double(i), accuracy: 0.05, name)
                if abs(at() - Double(i)) > 0.05 { break }
            }
        }
    }

    /// A press keeps the main thread for a moment only, so that a held key does not run on after it is let go (it took 42 ms, and a key gives one each 33).
    func testAHeldKeyDoesNotPileUp() throws {
        let e = try N205.open(make("held.mkv"), windows: &windows)
        defer { e.shutdown() }
        var cost: [Double] = []
        let began = Date()
        for i in 0..<90 {
            // As the keyboard does it: one each 33 ms, and those that came while the main thread was busy right after one another.
            let due = began.addingTimeInterval(Double(i) / 30)
            repeat { RunLoop.current.run(until: Date().addingTimeInterval(0.001)) } while Date() < due
            let start = DispatchTime.now().uptimeNanoseconds
            e.stepFrame(forward: true)
            cost.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let letGo = Date()
        settle(e, 90)
        let late = Date().timeIntervalSince(letGo)
        print("N205 check: 90 presses at 30 a second handled in \(String(format: "%.2f", letGo.timeIntervalSince(began))) s, the picture \(String(format: "%.2f", late)) s later, \(String(format: "%.1f", cost.sorted()[45])) ms each")
        XCTAssertEqual(N205.shown(e), 90)
        XCTAssertLessThan(cost.sorted()[45], 15)
    }
}
