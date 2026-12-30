import AVFoundation
import CoreImage
import XCTest
@testable import Reel

/// Lane X205: the other ways to a chapter, the system's player, a still in a film with B pictures and a higher rate, and stepping from it.
@MainActor
final class HuntX205MoreTests: XCTestCase {
    private var scratch: URL!
    private var stages: [W205.Stage] = []
    override func setUpWithError() throws { scratch = try X5.scratch("x205") }
    override func tearDownWithError() throws {
        stages.forEach { $0.close() }; stages = []
        try? FileManager.default.removeItem(at: scratch)
    }
    private func stage(_ prepare: (PlayerModel, Preferences) -> Void = { _, _ in }) -> W205.Stage {
        let s = W205.Stage(prepare); stages.append(s); return s
    }
    private static let numbered = "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'"

    /// 30000/1001 pictures a second, chapters that begin at pictures 111 and 199 (an MKV keeps the picture up to half a millisecond after the chapter).
    private func chaptered(_ name: String, rate: (Double, Double) = (30000, 1001), starts: [(Int, String)] = [(0, "Scene"), (111, "Recap"), (199, "Main")]) throws -> URL {
        let raw = scratch.appendingPathComponent("raw.mp4"), list = scratch.appendingPathComponent("ch.txt"), url = scratch.appendingPathComponent(name)
        func ns(_ k: Int) -> Int { Int((Double(k) * rate.1 * 1e9 / rate.0).rounded()) }
        try (";FFMETADATA1\n" + starts.enumerated().map { i, s in "[CHAPTER]\nTIMEBASE=1/1000000000\nSTART=\(ns(s.0))\nEND=\(ns(i + 1 < starts.count ? starts[i + 1].0 : 360))\ntitle=\(s.1)\n" }.joined()).write(to: list, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(Int(rate.0))/\(Int(rate.1)):duration=\(360 * rate.1 / rate.0)", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(360 * rate.1 / rate.0)", "-vf", Self.numbered, "-c:v", "libx264", "-preset", "fast", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", raw.path])
        try X5.ffmpeg(["-i", raw.path, "-f", "ffmetadata", "-i", list.path, "-map", "0:v", "-map", "0:a", "-map_chapters", "1", "-c", "copy", "-y", url.path])
        return url
    }

    /// The keys for the next and the previous chapter, the chapter at 0, the time shown, and the skip pill with its way back.
    func testEveryWayToAChapter() throws {
        let url = try chaptered("skip.mkv")
        let s = stage { _, p in p.skipIntrosAutomatically = false }
        s.open(url, autoplay: false)
        let m = s.model
        XCTAssertEqual(m.chapters.count, 3)
        func there() -> Int { W205.settle(s.engine!); s.watch(0.1); return s.shown ?? -1 }
        m.nextChapter(); let one = there()
        m.nextChapter(); let two = there()
        m.previousChapter(); let back = there()
        m.previousChapter(); let first = there()
        let zero = m.currentTime
        XCTAssertEqual([one, two, back, first], [111, 199, 111, 0], "next, next, previous, previous")
        XCTAssertEqual(zero, 0, "the chapter at 0 stays 0")
        m.jumpToChapter(1); _ = there()
        XCTAssertEqual(TimeFormatting.clock(m.currentTime), TimeFormatting.clock(m.chapters[1].start))
        m.seek(to: 1); _ = there()
        m.refreshSkipMarkers()
        m.jumpToChapter(1); _ = there()
        m.refreshSkipMarkers()
        XCTAssertNotNil(m.skipOffer, "the recap is on offer")
        m.skipMarkerFromMenu()
        XCTAssertEqual(there(), 199, "Skip Recap shows the scene that follows")
    }

    /// Automatic skip while playing, then "Watch Recap": the recap's first picture, not the one before.
    func testWatchingASkippedRecapBeginsWithTheRecap() throws {
        let url = try chaptered("undo.mkv")
        let s = stage { _, p in p.skipIntrosAutomatically = true }
        s.open(url, autoplay: true)
        let m = s.model
        m.seek(to: 3.2)
        s.watch(6) { m.currentTime > 6.7 }
        m.pause(); s.watch(0.2)
        XCTAssertGreaterThan(m.currentTime, 6.63, "the recap was skipped")
        m.performSkipPill()
        W205.settle(s.engine!); s.watch(0.2)
        XCTAssertEqual(s.shown, 111, "Watch Recap, clock \(m.currentTime)")
    }

    /// The system's player (MP4 without this engine): the picture it has at the place after a click on a chapter.
    func testAChapterInTheSystemPlayer() throws {
        let images = CIContext()
        for (name, rate) in [("a.mp4", (30000.0, 1001.0)), ("b.mov", (60000.0, 1001.0)), ("c.mp4", (25.0, 1.0))] {
            let url = try chaptered(name, rate: rate, starts: [(0, "A"), (61, "B"), (111, "C"), (147, "D"), (175, "E"), (199, "F"), (230, "G"), (330, "H")])
            let s = stage { _, p in p.engineMode = .native }
            s.model.open(url, autoplay: false)
            s.watch(10) { s.model.status == .ready && s.model.chapters.count == 8 }
            let engine = try XCTUnwrap(s.model.engine as? NativeEngine)
            let item = try XCTUnwrap(engine.player.currentItem)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            item.add(output)
            s.watch(0.5)
            var wrong = 0, line = ""
            for (i, meant) in [61, 111, 147, 175, 199, 230, 330].enumerated() {
                s.model.jumpToChapter(i + 1)
                s.watch(0.4)
                var buffer: CVPixelBuffer?
                s.watch(3) { buffer = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil); return buffer != nil }
                let there = buffer.flatMap(W205.number) ?? -1
                if there != meant { wrong += 1; line += " \(meant):\(there) at \(item.currentTime().seconds)" }
            }
            print("X205 NATIVE \(name): \(wrong) of 7 wrong\(line)")
            XCTAssertEqual(wrong, 0, name)
            s.close(); stages.removeAll { $0 === s }
        }
    }

    /// 30 pictures a second from 0 to 8 s and from 14 to 20 s, a still between and after; sound to 30 s. Pictures held by the decoder (B pictures,
    /// threads) belong to the place. The number is the picture's place in the file.
    private func recording(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=20", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=30",
                       "-vf", Self.numbered + ",select='lt(t,8.01)+gte(t,13.99)'", "-fps_mode", "vfr", "-g", "60", "-bf", "3", "-b_strategy", "0", "-max_interleave_delta", "0",
                       "-c:v", "libx264", "-preset", "fast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    func testAStillInAFilmWithBPictures() throws {
        let url = try recording("bf.mkv"), times = try W205.times(url)
        let all = times.map { Int(($0.seconds * 30).rounded()) }
        func wanted(_ t: Double) -> Int { all.last { Double($0) / 30 <= t + 0.001 } ?? 0 }
        let s = stage()
        s.open(url, autoplay: false)
        var wrong = 0, line = ""
        for t in [1.0, 10.0, 2.0, 8.0, 15.0, 9.0, 1.0, 25.0, 3.0, 13.5] {
            s.model.seek(to: t); s.watch(1.5)
            let there = s.shown ?? -1
            if there != wanted(t) { wrong += 1 }
            line += " \(t):\(there)/\(wanted(t))"
        }
        print("X205 BF paused, place:shown/wanted\(line), wrong \(wrong)")
        XCTAssertEqual(wrong, 0)
        // Next and Previous Frame from the picture given out in the still.
        s.model.seek(to: 10); s.watch(1.5)
        s.model.stepFrame(forward: true); s.watch(2)
        XCTAssertEqual(s.shown, 420, "Next Frame from the still")
        s.model.stepFrame(forward: false); s.watch(2)
        XCTAssertEqual(s.shown, 240, "Previous Frame back into the still")
        s.model.stepFrame(forward: false); s.watch(2)
        XCTAssertEqual(s.shown, 239, "and one before")
        // Playing into the still: it begins at once, with that picture, and goes on to the next one in its time.
        s.model.seek(to: 12); let began = Date(); s.model.play()
        s.watch(4) { s.engine!.clockRate > 0 && s.engine!.currentTime > 12.05 }
        let waited = Date().timeIntervalSince(began)
        s.watch(0.3); s.model.pause(); s.watch(0.2)
        XCTAssertLessThan(waited, 0.8)
        XCTAssertEqual(s.shown, 240)
        s.model.play(); s.watch(4) { s.engine!.currentTime > 14.5 }; s.model.pause(); s.watch(0.2)
        XCTAssertEqual(s.shown, wanted(s.engine!.currentTime), "after the still, at \(s.engine!.currentTime)")
    }
}
