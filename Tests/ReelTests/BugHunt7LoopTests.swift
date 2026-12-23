import AppKit
import AVFoundation
import XCTest
@testable import Reel

/// The A–B loop and whole-file loop checks of round 7. They live in their own classes (a parallel `./test.sh` gives each
/// class its own process) because each runs for several seconds of real playback.
@MainActor
class BugHunt7LoopBase: XCTestCase {
    fileprivate func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    fileprivate func ffmpeg(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "ffmpeg \(args.joined(separator: " "))")
    }

    fileprivate func generated(_ name: String, size: String = "320x180", seconds: Double = 6, extra: [String] = [], vf: String? = nil) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var args = ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"]
        if let vf { args += ["-vf", vf] }
        args += ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac"]
        args += extra + ["-t", "\(seconds)", url.path]
        try ffmpeg(args)
        return url
    }

    fileprivate func prefs(_ mode: EngineSelector.Mode) -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.engineMode = mode
        p.resumePlayback = false
        return p
    }

    fileprivate func ready(_ url: URL, _ mode: EngineSelector.Mode) -> PlayerModel {
        let model = PlayerModel(preferences: prefs(mode))
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        return model
    }

    /// Counts backward jumps of the clock over `seconds`.
    fileprivate func countWraps(_ model: PlayerModel, seconds: Double, stopAfter: Int = .max) -> (wraps: Int, maxTime: Double) {
        var previous = model.currentTime, wraps = 0, maxTime = 0.0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, wraps < stopAfter {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let now = model.currentTime
            if now < previous - 0.4 { wraps += 1 }
            previous = now
            maxTime = max(maxTime, now)
        }
        return (wraps, maxTime)
    }
}

/// A–B loop in a file with 30 s between keyframes.
@MainActor
final class BugHunt7LoopTests: BugHunt7LoopBase {
    func testLoopOnLongGOPKeepsWrapping() throws {
        let url = try generated("longgop.mkv", size: "1280x720", seconds: 30, extra: ["-g", "900", "-keyint_min", "900"])
        let model = ready(url, .extended)
        XCTAssertEqual(model.status, .ready)
        model.seek(to: 24); spin(2)
        model.setLoopStart()
        model.seek(to: 25); spin(1)
        model.setLoopEnd()
        XCTAssertTrue(model.abLoop.isActive)
        model.seek(to: 24.2); spin(1)
        model.play()
        var previous = model.currentTime, wraps = 0, jumps = 0
        var lastJump = model.abLoop.lastJump
        let end = Date().addingTimeInterval(9)
        while Date() < end, wraps < 3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let now = model.currentTime
            if now < previous - 0.4 { wraps += 1 }
            previous = now
            if model.abLoop.lastJump != lastJump { jumps += 1; lastJump = model.abLoop.lastJump }
        }
        XCTAssertGreaterThanOrEqual(wraps, 2, "a 1 s loop in a file with 30 s between keyframes keeps wrapping")
        XCTAssertLessThanOrEqual(jumps, wraps + 1, "one seek per wrap")
        model.shutdown()
    }
}

/// B at the end of the file.
@MainActor
final class BugHunt7LoopEndTests: BugHunt7LoopBase {
    func testLoopWithEndAtTheEndOfTheFile() throws {
        for (mode, name) in [(EngineSelector.Mode.native, "hunt7-end.mp4"), (.extended, "hunt7-end.mkv")] {
            let url = try generated(name, seconds: 6)
            let model = ready(url, mode)
            model.seek(to: 3); spin(1)
            model.setLoopStart()
            model.seek(to: model.duration); spin(1)
            model.setLoopEnd()
            XCTAssertTrue(model.abLoop.isActive, "\(mode)")
            model.seek(to: 4); spin(1)
            model.play()
            var low = 99.0, wraps = 0, previous = model.currentTime, sawPaused = false
            var end = Date().addingTimeInterval(9)
            var stopping = false
            while Date() < end {
                spin(0.02)
                let now = model.currentTime
                if now < previous - 0.4 { wraps += 1 }
                // Two wraps are what the test needs; watch the second one for another 0.8 s, then stop.
                if wraps >= 2, !stopping { stopping = true; end = min(end, Date().addingTimeInterval(0.8)) }
                if wraps > 0 { low = min(low, now); if !model.isPlaying { sawPaused = true } }
                previous = now
            }
            XCTAssertGreaterThanOrEqual(wraps, 2, "\(mode): B at the end of the file must wrap every time")
            XCTAssertGreaterThanOrEqual(low, 2.8, "\(mode): a wrap must land on A (3 s), not on the start of the file")
            XCTAssertFalse(sawPaused, "\(mode): the Pause button must not show Play while the loop keeps playing")
            model.shutdown()
        }
    }
}

/// The loop at 4x.
@MainActor
final class BugHunt7LoopRateTests: BugHunt7LoopBase {
    func testLoopAtFourTimesSpeed() throws {
        for (mode, name) in [(EngineSelector.Mode.native, "hunt7-rate.mp4"), (.extended, "hunt7-rate.mkv")] {
            let url = try generated(name, seconds: 12)
            let model = ready(url, mode)
            model.seek(to: 2); spin(1)
            model.setLoopStart()
            model.seek(to: 4); spin(1)
            model.setLoopEnd()
            model.seek(to: 2.2); spin(1)
            model.rate = 4
            model.play()
            let r = countWraps(model, seconds: 4, stopAfter: 4)
            XCTAssertGreaterThanOrEqual(r.wraps, 2, "\(mode) at 4x")
            XCTAssertLessThan(r.maxTime, 5.2, "\(mode) ran past B at 4x")
            model.shutdown()
        }
    }
}

/// Whole-file loop keeps showing Pause.
@MainActor
final class BugHunt7LoopWholeFileTests: BugHunt7LoopBase {
    func testWholeFileLoopKeepsShowingPlaying() throws {
        for (mode, name) in [(EngineSelector.Mode.native, "hunt7-end.mp4"), (.extended, "hunt7-end.mkv")] {
            let model = ready(try generated(name, seconds: 6), mode)
            model.toggleLoop()
            XCTAssertTrue(model.loopEnabled)
            model.seek(to: 4.5); spin(1)
            model.play()
            let r = countWraps(model, seconds: 4, stopAfter: 1)
            XCTAssertGreaterThanOrEqual(r.wraps, 1, "\(mode)")
            spin(1)
            XCTAssertTrue(model.isPlaying, "\(mode): looping the whole file must keep the Pause state")
            model.shutdown()
        }
    }
}
