import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// SM210: Statistics in the system player, opened and closed over a playing film.
@MainActor
final class HuntSM210StatsTests: XCTestCase {
    private func film(_ name: String, fps: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir.appendingPathComponent("sm210s", isDirectory: true), withIntermediateDirectories: true)
        return try Fixtures.make("sm210s/" + name, ["-vf", "fps=\(fps),scale=1280:720,setsar=1", "-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-bf", "2", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 30)
    }

    /// The clock does not stand when the panel opens or closes (the fastest of several tries: another program's load can stop it too).
    func testOpeningAndClosingStatisticsDoesNotStopTheFilm() throws {
        let url = try film("stand.mp4", fps: "30")
        let r = U206Room(.automatic, frame: NSRect(x: 60, y: 140, width: 960, height: 540)); defer { r.end() }
        r.open(url); r.watch(1)
        let engine = try XCTUnwrap(r.native)
        var stops: [Double] = []
        for _ in 0..<6 {
            let clock = U206.Clock(engine)
            r.watch(0.3)
            r.model.toggleStatistics()
            r.watch(1.2)
            clock.stop()
            stops.append(clock.seams().map(\.stood).max() ?? 0)
        }
        U206.say("SM210 statistics on, off, ...: the clock stood " + stops.map { U206.ms($0) }.joined(separator: ", "))
        XCTAssertGreaterThan(engine.frameMeter.counter.readout.frames, 40, "and the pictures were counted")
        // Before: about 100 ms at every opening and 85 ms at every closing.
        XCTAssertLessThan(stops.sorted()[4], 0.045, "at most one of the six tries may be another program's doing")
    }

    /// Every picture is counted once, and none of a film that plays well is called dropped.
    func testThePicturesAreCountedAsTheFilmHasThem() throws {
        for (name, fps, rate) in [("c24.mp4", "24000/1001", 23.976), ("c30.mp4", "30", 30.0), ("c60.mp4", "60", 60.0)] {
            let r = U206Room(.automatic, frame: NSRect(x: 60, y: 140, width: 960, height: 540)); defer { r.end() }
            r.open(try film(name, fps: fps)); r.watch(1)
            let engine = try XCTUnwrap(r.native)
            r.model.toggleStatistics()
            r.watch(1.5)
            let from = engine.frameMeter.counter.readout, start = engine.currentTime
            r.watch(4)
            let to = engine.frameMeter.counter.readout, seconds = engine.currentTime - start
            let seen = Double(to.frames - from.frames), dropped = (to.dropped ?? 0) - (from.dropped ?? 0)
            U206.say("SM210 \(name): \(Int(seen)) pictures in \(String(format: "%.2f", seconds)) s of film, dropped \(dropped), not checked \(to.unchecked - from.unchecked)")
            XCTAssertNotNil(to.dropped, name)
            // A busy Mac can drop some; each dropped one is then missing from the pictures seen.
            XCTAssertEqual(seen + Double(dropped), seconds * rate, accuracy: rate * 0.25, name)
            XCTAssertLessThan(Double(dropped), seen * 0.1, name)
            XCTAssertNil(engine.statistics().lateFrames, "the layer does not say when a picture was due")
        }
    }

    /// The counting itself, with made-up times: the clock's few milliseconds are not lost pictures, and lost pictures are found.
    func testPicturesSeenOnTheLayerAreCountedAgainstTheFile() {
        struct Sixty: PictureTimes {
            func pictures(between first: Double, and second: Double) -> [Double]? {
                let a = Int((first * 60).rounded(.down)), b = Int((second * 60).rounded(.down))
                return b > a + 1 ? ((a + 1)..<b).map { Double($0) / 60 } : []
            }
        }
        func run(lost: Set<Int>, phase: Double, blind: Double = 0.004) -> FrameGapCounter.Readout {
            let counter = FrameGapCounter()
            counter.setFrameRate(60)
            counter.setPictureTimes(Sixty())
            var wobble = 0
            for n in 0..<600 where !lost.contains(n) {
                wobble = (wobble + 7) % 11
                counter.noteShown(clock: Double(n) / 60 + phase + Double(wobble - 5) / 1000, into: 1.0 / 120, rate: 1, blind: lost.contains(n - 1) ? max(blind, 1.0 / 60) : blind)
            }
            return counter.readout
        }
        // Wherever the screen's rhythm lies against the film's.
        for phase in stride(from: -0.008, through: 0.016, by: 0.001) {
            let whole = run(lost: [], phase: phase)
            XCTAssertLessThan(whole.dropped ?? -1, 3, "phase \(phase)")
            XCTAssertEqual(whole.frames, 600)
            let one = run(lost: [300], phase: phase).dropped ?? -1
            XCTAssertTrue((1...3).contains(one), "phase \(phase): one lost, counted \(one)")
            let many = run(lost: [100, 200, 201, 202, 300, 400, 401, 500], phase: phase).dropped ?? -1
            XCTAssertTrue((6...10).contains(many), "phase \(phase): eight lost, counted \(many)")
        }
    }

    /// Pictures that are lost again and again, from the start or after a long stretch of good play, are all counted (made-up times).
    func testLossesThatGoOnAreAllCounted() {
        struct Sixty: PictureTimes {
            func pictures(between first: Double, and second: Double) -> [Double]? {
                let a = Int((first * 60).rounded(.down)), b = Int((second * 60).rounded(.down))
                if b - a > 400 { return nil }   // as the real one answers
                return b > a + 1 ? ((a + 1)..<b).map { Double($0) / 60 } : []
            }
        }
        for (name, total, isLost) in [("half a second in every two", 1200, { n in n % 120 >= 60 && n % 120 < 90 && n % 3 != 0 } as (Int) -> Bool),
                                      ("every other picture", 1200, { n in n % 2 == 1 }),
                                      ("half a second after 16 s", 1200, { n in n >= 1000 && n < 1030 && n % 3 != 0 })] {
            let counter = FrameGapCounter()
            counter.setFrameRate(60)
            counter.setPictureTimes(Sixty())
            for n in 0..<total where !isLost(n) { counter.noteShown(clock: Double(n) / 60 + 0.003, into: 1.0 / 120, rate: 1, blind: 0.004) }
            let lost = (0..<total).filter(isLost).count, counted = counter.readout.dropped ?? -1
            XCTAssertEqual(Double(counted), Double(lost), accuracy: max(4, Double(lost) * 0.2), name)
        }
    }
}
