import AVFoundation
import XCTest
@testable import Reel

/// Lane W205, the findings: what stands in the window after a jump into a picture that stands for long, at a resumed film, and after a click on a chapter.
@MainActor
final class HuntX205WindowTests: XCTestCase {
    private var scratch: URL!
    private var stages: [W205.Stage] = []
    override func setUpWithError() throws { scratch = try X5.scratch("w205") }
    override func tearDownWithError() throws {
        stages.forEach { $0.close() }; stages = []
        try? FileManager.default.removeItem(at: scratch)
    }
    private func stage(resume: Bool = false, _ prepare: (PlayerModel, Preferences) -> Void = { _, _ in }) -> W205.Stage {
        let s = W205.Stage(resume: resume, prepare); stages.append(s); return s
    }

    private static let numbered = "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'"

    /// 10 pictures a second from 0 to 2 s and from 12 to 14 s; a still from 2 to 12 s and from 14 s to the end. Sound to 30 s. The number is the picture's time in tenths.
    private func screenRecording(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        let codec = name.hasSuffix("webm") ? ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-c:a", "libopus"] : ["-c:v", "libx264", "-preset", "fast", "-bf", "0", "-c:a", "aac"]
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=14", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=30",
                       "-vf", Self.numbered + ",select='lt(t,2.05)+gte(t,11.95)'", "-fps_mode", "vfr", "-g", "20", "-max_interleave_delta", "0"] + codec + ["-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    /// Finding 1.
    func testAJumpIntoAStillShowsThePictureThatStandsThere() throws {
        for name in ["still.mkv", "still.webm", "still.ts"] {
            let url = try screenRecording(name), all = try W205.times(url).map { Int(($0.seconds * 10).rounded()) }
            func wanted(_ t: Double) -> Int { all.last { Double($0) / 10 <= t + 0.01 } ?? 0 }
            let s = stage()
            s.open(url, autoplay: false)
            var wrong = 0, line = ""
            for t in [0.55, 3.0, 1.05, 5.0, 13.05, 8.0, 1.05, 10.0, 0.55, 16.0, 1.05, 25.0, 1.05, 28.5] {
                s.model.seek(to: t); s.watch(2)
                let there = s.shown ?? -1
                if there != wanted(t) { wrong += 1 }
                line += " \(t):\(there)/\(wanted(t))"
            }
            print("W205 STILL \(name) paused, place:shown/wanted\(line), wrong \(wrong)")
            XCTAssertEqual(wrong, 0, "\(name): places where the paused window shows another picture")
        }
    }

    func testPlayingBeginsAtOnceInAStill() throws {
        for name in ["still.mkv", "still.webm"] {
            let url = try screenRecording(name)
            let s = stage()
            s.open(url, autoplay: true)
            var line = "", longest = 0.0, wrong = 0
            for (t, still) in [(1.0, 10), (4.0, 20), (1.0, 10), (15.0, 139), (1.0, 10), (6.0, 20)] {
                s.model.seek(to: t)
                let began = Date()
                s.watch(4) { s.engine!.clockRate > 0 && s.engine!.currentTime > t + 0.01 }
                let waited = Date().timeIntervalSince(began)
                s.watch(0.5); s.model.pause(); s.watch(0.2)
                let there = s.shown ?? -1
                if still != 10 { longest = max(longest, waited); if there != still { wrong += 1 } }
                line += String(format: " %.0f: began after %.2f s, then %d/%@", t, waited, there, still == 10 ? "10 to 20" : "\(still)")
                s.model.play(); s.watch(0.1)
            }
            print("W205 STILL \(name) playing\(line)")
            XCTAssertLessThan(longest, 0.6, "\(name): a jump into a still stands too long before it plays")
            XCTAssertEqual(wrong, 0, "\(name): half a second after the jump the old place's picture still stands")
        }
    }

    /// Finding 2.
    func testAResumedFilmDoesNotShowItsBeginning() throws {
        // A layer that was cleared goes on naming its old picture: a new layer for every film here.
        DisplayLayerPool.reuseEnabled = false
        defer { DisplayLayerPool.reuseEnabled = true }
        for (name, size, seconds) in [("small.mkv", "320x180", 30), ("full.mkv", "1920x1080", 40), ("big.mkv", "3840x2160", 40)] {
            let url = scratch.appendingPathComponent(name)
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=\(seconds)", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(seconds)", "-vf", Self.numbered + ",scale=\(size.replacingOccurrences(of: "x", with: ":")):flags=neighbor",
                           "-c:v", "libx264", "-preset", "ultrafast", "-g", "240", "-keyint_min", "240", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
            let place = 18.5
            var times: [Double] = []
            for autoplay in [true, false, true] {
                let s = stage(resume: true) { _, p in p.savePosition(place, for: url) }
                s.model.open(url, autoplay: autoplay)
                let began = Date()
                let seen = s.watch(4) { (s.shown ?? 0) == 444 || (s.engine?.clockRate ?? 0) > 0 && s.engine!.currentTime > 18 }
                let to = Date().timeIntervalSince(began)
                let from = seen.first { ($0.picture ?? 999) < 12 }?.at
                times.append(from.map { max(0, to - $0) } ?? 0)
                print("W205 RESUME \(name) \(autoplay ? "playing" : "paused"): \(W205.Stage.text(seen)) until \(String(format: "%.3f", to))")
                s.close(); stages.removeAll { $0 === s }
            }
            print("W205 RESUME \(name): the film's beginning stands for \(times.map { String(format: "%.3f", $0) }) s")
            XCTAssertEqual(times.max() ?? 0, 0, accuracy: 0.001, "\(name): the film's first pictures stand in the window before the place it goes on from")
        }
    }

    /// Finding 3: chapters begin where a picture begins, as on a disc; the file rounds picture times to milliseconds and chapter times to billionths.
    func testAChapterClickShowsTheSceneThatBegins() throws {
        for (rate, num, den) in [("24000/1001", 24000.0, 1001.0), ("25", 25, 1), ("30000/1001", 30000, 1001), ("60000/1001", 60000, 1001)] {
            let raw = scratch.appendingPathComponent("raw.mp4"), list = scratch.appendingPathComponent("ch.txt")
            let seconds = min(36, 1000 * den / num)
            let dice = K6.Dice(7)
            var starts: [Int] = [], k = 0
            while true { k += 12 + dice.next(24); if Double(k) * den / num > seconds - 1 { break }; starts.append(k) }
            try (";FFMETADATA1\n" + starts.map { "[CHAPTER]\nTIMEBASE=1/1000000000\nSTART=\(Int((Double($0) * den * 1e9 / num).rounded()))\nEND=\(Int((Double($0 + 12) * den * 1e9 / num).rounded()))\ntitle=S\($0)\n" }.joined()).write(to: list, atomically: true, encoding: .utf8)
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(rate):duration=\(seconds)", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(seconds)", "-vf", Self.numbered, "-c:v", "libx264", "-preset", "fast", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", raw.path])
            for ext in ["mkv", "mp4"] {
                let url = scratch.appendingPathComponent("chapters.\(ext)")
                try X5.ffmpeg(["-i", raw.path, "-f", "ffmetadata", "-i", list.path, "-map", "0:v", "-map", "0:a", "-map_chapters", "1", "-c", "copy", "-y", url.path])
                let all = try W205.times(url)
                let s = stage()
                s.open(url, autoplay: false)
                var early = 0, late = 0, line = ""
                for (i, c) in s.model.chapters.enumerated() {
                    guard let meant = c.title.flatMap({ Int($0.dropFirst()) }), i > 0 else { continue }   // FFmpeg moves an MP4's first chapter to 0
                    s.model.jumpToChapter(i); W205.settle(s.engine!)
                    let there = s.shown ?? -1
                    if there < meant { early += 1 } else if there > meant { late += 1 }
                    if there != meant, early + late < 5 { line += String(format: " S%d: chapter %.9f, picture %.9f, clock %.9f, shown %d;", meant, c.start, all[meant].seconds, s.engine!.currentTime, there) }
                }
                print("W205 CHAPTERS \(rate) \(ext): \(early) of \(s.model.chapters.count - 1) show the picture before, \(late) a later one.\(line)")
                XCTAssertEqual(early + late, 0, "\(rate) \(ext): chapters that show another scene's picture")
                s.close(); stages.removeAll { $0 === s }
            }
        }
    }
}
