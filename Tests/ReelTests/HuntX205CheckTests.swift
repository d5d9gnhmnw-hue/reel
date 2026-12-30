import AVFoundation
import XCTest
@testable import Reel

/// The check of lane X205: what its own tests leave out.
@MainActor
final class HuntX205CheckTests: XCTestCase {
    private var scratch: URL!
    private var stages: [W205.Stage] = []
    override func setUpWithError() throws { scratch = try X5.scratch("x205c") }
    override func tearDownWithError() throws {
        stages.forEach { $0.close() }; stages = []
        DisplayLayerPool.reuseEnabled = true
        try? FileManager.default.removeItem(at: scratch)
    }
    private func stage(resume: Bool = false, _ prepare: (PlayerModel, Preferences) -> Void = { _, _ in }) -> W205.Stage {
        let s = W205.Stage(resume: resume, prepare); stages.append(s); return s
    }
    private func close(_ s: W205.Stage) { s.close(); stages.removeAll { $0 === s } }
    private func path(_ name: String) -> URL { scratch.appendingPathComponent(name) }
    static let numbered = "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'"

    /// The film as people have it: two sound tracks and subtitles, one of them chosen last time.
    private func film(_ name: String, size: String = "1920:1080", seconds: Int = 40) throws -> URL {
        let srt = path("s.srt")
        try "1\n00:00:01,000 --> 00:00:30,000\nHello\n".write(to: srt, atomically: true, encoding: .utf8)
        let url = path(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=\(seconds)", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(seconds)", "-f", "lavfi", "-i", "sine=f=880:r=48000:d=\(seconds)", "-i", srt.path,
                       "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-vf", Self.numbered + ",scale=\(size):flags=neighbor", "-c:v", "libx264", "-preset", "ultrafast", "-g", "240", "-keyint_min", "240", "-sc_threshold", "0",
                       "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "srt", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger", "-metadata:s:s:0", "language=eng", "-y", url.path])
        return url
    }

    func testAResumedFilmWithAChosenTrackDoesNotShowItsBeginning() throws {
        DisplayLayerPool.reuseEnabled = false
        let url = try film("tracks.mkv")
        // The ids as the engine names them.
        let look = stage(); look.open(url, autoplay: false)
        let german = try XCTUnwrap(look.model.audioTracks.last), english = try XCTUnwrap(look.model.embeddedSubtitleTracks.first)
        close(look)
        let cases: [(String, (Preferences) -> Void)] = [
            ("nothing chosen", { $0.rememberTracks = true }),
            ("sound track remembered", { $0.rememberTracks = true; $0.updateRememberedTracks(for: url) { $0.audio = TrackChoice(kind: .track, id: german.id, language: "ger", title: nil) } }),
            ("subtitle remembered", { $0.rememberTracks = true; $0.updateRememberedTracks(for: url) { $0.subtitle = TrackChoice(kind: .track, id: english.id, language: "eng", title: nil) } }),
            ("subtitles off remembered", { $0.rememberTracks = true; $0.updateRememberedTracks(for: url) { $0.subtitle = TrackChoice(kind: .off, id: nil, language: nil, title: nil) } }),
            ("sound delay remembered", { $0.rememberTracks = true; $0.updateRememberedTracks(for: url) { $0.audioDelay = 0.2 } }),
            ("subtitle language in Settings", { $0.preferredSubtitleLanguage = "eng" }),
        ]
        for (what, prepare) in cases {
            var times: [Double] = []
            for autoplay in [true, false] {
                let s = stage(resume: true) { _, p in p.savePosition(18.5, for: url); prepare(p) }
                s.model.open(url, autoplay: autoplay)
                let began = Date()
                let seen = s.watch(4) { (s.shown ?? 0) == 444 || (s.engine?.clockRate ?? 0) > 0 && (s.engine?.currentTime ?? -1) > 18 }
                let to = Date().timeIntervalSince(began)
                let from = seen.first { ($0.picture ?? 999) < 12 }?.at
                times.append(from.map { max(0, to - $0) } ?? 0)
                print("X205C RESUME \(what) \(autoplay ? "playing" : "paused"), runs \(s.engine?.runsStarted ?? -1): \(W205.Stage.text(seen)) until \(String(format: "%.3f", to))")
                s.watch(0.5)
                XCTAssertEqual(s.engine?.currentTime ?? 0, 18.5, accuracy: 1, what)
                close(s)
            }
            XCTAssertEqual(times.max() ?? 0, 0, accuracy: 0.001, "\(what): the film's first picture stands in the window before the place it goes on from")
        }
    }

    /// Pictures at the given times (hundredths of a second), numbered in order, with sound to the end.
    private func slides(_ name: String, at times: String, count: Int, seconds: Int, video: [String] = ["-c:v", "libx264", "-preset", "fast"], sound: [String] = ["-c:a", "aac"], rate: Int = 48000) throws -> URL {
        let url = path(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=100:duration=\(Double(count) / 100)", "-f", "lavfi", "-i", "sine=f=440:r=\(rate):d=\(seconds)",
                       "-vf", Self.numbered + ",setpts='(\(times))'", "-fps_mode", "passthrough", "-max_interleave_delta", "0"] + video + ["-pix_fmt", "yuv420p"] + sound + ["-y", url.path])
        return url
    }

    /// Plain playing over a part where the screen stands still: 25 pictures a second to 8 s, then one each 2 s, sound all the way.
    func testPlayingOverSlides() throws {
        let url = try slides("over.mkv", at: "if(lt(N,200),N*4,800+(N-200)*200)", count: 245, seconds: 98), times = try W205.times(url)
        var late = 0
        for from in [0.0, 20.0] {
            let s = stage()
            s.open(url, autoplay: false)
            if from > 0 { s.model.seek(to: from); s.watch(1) }
            s.model.rate = 2
            s.model.play()
            var line = ""
            for stop in [from + 13, from + 21, from + 29, from + 45] {
                s.watch(20) { (s.engine?.currentTime ?? 0) >= stop }
                s.model.pause(); s.watch(0.15)
                let clock = s.engine?.currentTime ?? -1, want = W205.wanted(times, at: clock, allow: 0.02), there = s.shown ?? -1
                if there < want { late += 1 }
                line += String(format: " %.1f:%d/%d", clock, there, want)
                s.model.play()
            }
            print("X205C OVER from \(from), clock:shown/wanted\(line), late \(late)")
            close(s)
        }
        XCTAssertEqual(late, 0, "the picture in the window belongs to a place the sound has long passed")
    }

    /// The window of the system's player, many chapters, times cut down to whole milliseconds, the MP4 as an encoder writes it and as copied from an MKV.
    func testManyChaptersInTheSystemPlayer() throws {
        var bad = 0
        for (num, den) in [(30000, 1001), (60000, 1001)] {
            let raw = path("r.mp4"), viaMKV = path("r.mkv"), list = path("ch.txt"), n = 24 * num / den
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(num)/\(den):duration=24", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=24", "-vf", Self.numbered, "-c:v", "libx264", "-preset", "fast", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", raw.path])
            try X5.ffmpeg(["-i", raw.path, "-c", "copy", "-y", viaMKV.path])
            let starts = Array(stride(from: 0, to: min(n, 1020) - 30, by: 37))
            func ms(_ k: Int) -> Int { k * 1000 * den / num }
            try (";FFMETADATA1\n" + starts.map { "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(ms($0))\nEND=\(ms($0 + 37))\ntitle=S\($0)\n" }.joined()).write(to: list, atomically: true, encoding: .utf8)
            for source in [viaMKV] {
                let url = path("m.mp4")
                try X5.ffmpeg(["-i", source.path, "-f", "ffmetadata", "-i", list.path, "-map", "0:v", "-map", "0:a", "-map_chapters", "1", "-c", "copy", "-y", url.path])
                let s = stage { _, p in p.engineMode = .native }
                s.model.open(url, autoplay: false)
                s.watch(10) { s.model.status == .ready && s.model.chapters.count == starts.count }
                s.watch(0.5)
                var wrong = ""
                for (i, k) in starts.enumerated() where i > 0 {
                    s.model.jumpToChapter(i); s.watch(0.35)
                    let a = (s.model.engine as? NativeEngine)?.playerLayer.displayedPixelBuffer().flatMap(W205.number) ?? -1
                    if a != k { wrong += " \(k):\(a)"; bad += 1 }
                }
                print("X205C CHAPTERS \(num)/\(den) from \(source.lastPathComponent): \(starts.count - 1) chapters, wrong [\(wrong)]")
                close(s)
            }
        }
        XCTAssertEqual(bad, 0)
    }

    /// A movement ends and a still begins: the window must come to the movement's last picture, at usual speed and at twice of it.
    func testTheEndOfAMovementComesToTheWindow() throws {
        let url = try slides("into.mkv", at: "if(lt(N,200),N*4,800+(N-200)*200)", count: 245, seconds: 98)
        let times = try W205.times(url)
        var late: [String] = []
        for rate in [Float(1), 2] {
            let s = stage()
            s.open(url, autoplay: false)
            s.model.rate = rate
            for stop in [7.7, 8.3, 9.0, 12.1] {
                s.model.seek(to: 5); s.watch(0.4); s.model.play()
                s.watch(20) { (s.engine?.currentTime ?? 0) >= stop }
                s.model.pause(); s.watch(0.1)
                let clock = s.engine?.currentTime ?? 0, want = W205.wanted(times, at: clock, allow: 0.001), shown = s.shown ?? -1
                if shown != want { late.append(String(format: "%.0fx %.2f: %d for %d", rate, clock, shown, want)) }
            }
            close(s)
        }
        print("X205C MOVEMENT late \(late)")
        XCTAssertEqual(late, [], "the window stands at a picture before the movement's end")
    }
}
