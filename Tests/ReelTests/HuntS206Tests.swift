import AppKit
import AVFoundation
import XCTest
@testable import Reel

/// Lane S206: other subtitles (or none) without a new run, and the line after a quick pause. Every film is made here or is a fixture.
@MainActor
final class HuntS206Tests: XCTestCase {
    private var scratch: URL!
    private var stages: [W205.Stage] = []
    private var engines: [HybridEngine] = []
    override func setUpWithError() throws { scratch = try X5.scratch("s206") }
    override func tearDownWithError() throws {
        HybridEngine.audioDecodeStall = nil
        SubtitlePreread.passEnded = nil
        Demuxer.beforeReadOf = nil
        engines.forEach { $0.shutdown() }; engines = []
        stages.forEach { $0.close() }; stages = []
        try? FileManager.default.removeItem(at: scratch)
    }
    private func stage() -> W205.Stage { let s = W205.Stage(); stages.append(s); return s }

    private func t(_ s: Double) -> String {
        let ms = Int((s * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
    private func srt(_ name: String, _ lines: [(Double, Double, String)]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try lines.enumerated().map { "\($0.offset + 1)\n\(t($0.element.0)) --> \(t($0.element.1))\n\($0.element.2)\n" }.joined(separator: "\n")
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    /// One line a second, from n.05 to n.95.
    private func lines(_ letter: String, _ count: Int) throws -> URL {
        try srt("\(letter).srt", (0..<count).map { (Double($0) + 0.05, Double($0) + 0.95, "\(letter)\($0)") })
    }

    /// 25 pictures a second, 10 s between key pictures, two subtitle tracks, sound.
    private func film(_ name: String, seconds: Int, size: String = "320x180") throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(seconds)",
                       "-i", try lines("E", seconds).path, "-i", try lines("G", seconds).path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-c:s", "srt",
                       "-max_interleave_delta", "0", "-c:v", "libx264", "-preset", "veryfast", "-bf", "3", "-g", "250", "-keyint_min", "250", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }
    private func said(_ s: W205.Stage) -> String { s.model.activeCues.map { ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "|") }

    // MARK: Finding 1

    /// The run's reader may be in the middle of a read when another track is chosen: a line of the old one that comes back with it goes nowhere.
    func testALineStillBeingReadDoesNotReachTheNewChoice() throws {
        // Fifty lines a second on each track, so the read that is held is often one of them.
        let many = try ["E", "G"].map { letter in try srt("many\(letter).srt", (0..<4500).map { (Double($0) / 50, Double($0) / 50 + 0.015, "\(letter)\($0)") }) }
        let url = scratch.appendingPathComponent("many.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=90", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=90", "-i", many[0].path, "-i", many[1].path,
                       "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-c:s", "srt", "-max_interleave_delta", "0",
                       "-c:v", "libx264", "-preset", "veryfast", "-g", "250", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        let e = try HybridEngine(url: url, options: EngineOptions())
        engines.append(e)
        e.volume = 0; e.load()
        let streams = try XCTUnwrap(e.info?.subtitleStreams.map(\.index))
        e.selectSubtitleTrack("s:\(streams[0])"); e.play()
        func spin(_ seconds: Double, until: () -> Bool = { false }) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, !until() { RunLoop.current.run(until: Date().addingTimeInterval(0.004)) }
        }
        spin(5) { e.clockRate > 0 }
        let main = e.demuxer
        var strange: [String] = []
        for i in 0..<12 {
            // (Past the place up to which the second reader of the choice before had the lines.)
            e.rate = 4; spin(1.3); e.rate = 1; spin(0.3)
            let arrived = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let once = NSLock()
            nonisolated(unsafe) var taken = false
            Demuxer.beforeReadOf = { demuxer in
                guard demuxer === main else { return }
                once.lock(); let first = !taken; taken = true; once.unlock()
                if first { arrived.signal(); _ = release.wait(timeout: .now() + 5) }
            }
            XCTAssertEqual(arrived.wait(timeout: .now() + 5), .success)
            let letter = i % 2 == 0 ? "G" : "E"
            e.selectSubtitleTrack("s:\(streams[i % 2 == 0 ? 1 : 0])")
            release.signal()
            spin(0.4)
            Demuxer.beforeReadOf = nil
            let old = try XCTUnwrap(e.embeddedSubtitles).all.filter { !($0.text ?? "").hasPrefix(letter) }
            if let first = old.first { strange.append("choice \(i): \(first.text ?? "") among the lines of \(letter)") }
        }
        XCTAssertEqual(strange, [])
    }

    /// Choosing other subtitles, or none, stops neither the picture nor the sound.
    func testChoosingSubtitlesDoesNotStopTheFilm() throws {
        let url = try film("film.mkv", seconds: 30), file = try lines("F", 30)
        let s = stage()
        s.open(url, autoplay: true)
        let m = s.model, own = m.subtitleTracks.map(\.id)
        XCTAssertEqual(own.count, 2)
        m.loadSubtitleFile(file, activate: false); s.watch(0.5)
        let ext = try XCTUnwrap(m.subtitleTracks.map(\.id).first { $0.hasPrefix("ext:") })
        m.selectSubtitleTrack(own[0]); s.watch(0.5)
        var stops: [String] = []
        for (what, id, letter) in [("off", nil, ""), ("the first", own[0], "E"), ("the other", own[1], "G"), ("a file", ext, "F"), ("off again", nil, ""), ("the other again", own[1], "G")] as [(String, String?, String)] {
            m.seek(to: 18.5); s.watch(5) { s.engine!.clockRate > 0 && s.engine!.currentTime > 19.0 }
            let runs = s.engine!.runsStarted, clock = W206.Clock(m.engine!)
            let chosen = Date()
            m.selectSubtitleTrack(id)
            let first = Int(m.engine!.currentTime)
            var after: Double?
            s.watch(1.2) {
                let now = m.engine!.currentTime, n = Int(now)
                if after == nil, !letter.isEmpty, said(s) == "\(letter)\(n)" { after = Date().timeIntervalSince(chosen) }
                return false
            }
            clock.stop()
            var right = false
            s.watch(1.5) { let now = m.engine!.currentTime, n = Int(now); if now - Double(n) > 0.3, now - Double(n) < 0.8 { right = said(s) == (letter.isEmpty ? "" : "\(letter)\(n)"); return true }; return false }
            XCTAssertTrue(right, "\(what): \"\(said(s))\" at \(m.engine!.currentTime)")
            let stood = clock.seams().map(\.stood).reduce(0, +)
            print("S206 FINDING 1, \(what): the clock stood \(W206.ms(stood)), \(s.engine!.runsStarted - runs) new runs, the line after \(after.map { W206.ms($0) } ?? "-") (chosen in second \(first))")
            if stood > 0.03 || s.engine!.runsStarted != runs { stops.append("\(what): \(W206.ms(stood))") }
        }
        m.seek(to: 25.4); s.watch(3) { said(s) == "G25" }
        XCTAssertEqual(said(s), "G25")
        XCTAssertEqual(stops, [], "changes that stopped picture and sound")
    }

    /// An .srt file chosen or turned off where the engine had no subtitle of its own: nothing happens in the engine, paused or not.
    func testAFileAloneAsksNothingOfTheEngine() throws {
        let url = try film("film.mkv", seconds: 20), file = try lines("F", 20)
        let s = stage()
        s.open(url, autoplay: true)
        let m = s.model
        m.selectSubtitleTrack(nil); s.watch(1)
        m.loadSubtitleFile(file, activate: false); s.watch(0.5)
        let ext = try XCTUnwrap(m.subtitleTracks.map(\.id).first { $0.hasPrefix("ext:") })
        for paused in [false, true] {
            if paused { m.pause(); s.watch(0.3) }
            let runs = s.engine!.runsStarted, track = s.engine!.embeddedSubtitles
            for id in [ext, nil, ext, nil] { m.selectSubtitleTrack(id); s.watch(0.2) }
            XCTAssertEqual(s.engine!.runsStarted, runs, "paused \(paused)")
            XCTAssertTrue(s.engine!.embeddedSubtitles === track)
        }
        m.selectSubtitleTrack(ext); s.watch(0.3)
        XCTAssertEqual(said(s).first, "F")
    }

    // MARK: Every kind

    private func play(_ url: URL) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        engines.append(e)
        e.volume = 0
        e.load(); e.play()
        spin(5) { e.clockRate > 0 }
        return e
    }
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }
    /// Every line of a stream as a full read of the file gives it.
    private func reference(_ url: URL, _ stream: Int) -> SubtitleTrack {
        let track = SubtitleTrack()
        track.add(SubtitlePreread.cues(url: url, stream: stream, from: 0, to: 100_000))
        return track
    }
    private func keys(_ cues: [SubtitleCue]) -> [String] {
        cues.map { c in String(format: "%.2f ", c.start) + (c.text ?? "") + c.bitmaps.map { "[\(Int($0.rect.minX)),\(Int($0.rect.minY)) \($0.image.width)x\($0.image.height)]" }.joined() }.sorted()
    }
    /// Plays for `seconds`; returns the moments at which the store's lines are not the file's. A line's edges are left out.
    private func wrong(_ e: HybridEngine, _ truth: SubtitleTrack?, for seconds: Double, _ what: String) -> [String] {
        var bad: [String] = [], looked = 0, seen = 0
        let edges = (truth?.all ?? []).flatMap { [$0.start, $0.end] }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            spin(0.04)
            let now = e.currentTime
            guard !edges.contains(where: { abs($0 - now) < 0.08 }) else { continue }
            let want = keys(truth?.cues(at: now) ?? []), got = keys(e.embeddedSubtitles!.cues(at: now))
            looked += 1
            if !want.isEmpty { seen += 1 }
            if want != got { bad.append(String(format: "%@ at %.2f: %@ instead of %@", what, now, "\(got)", "\(want)")) }
        }
        XCTAssertGreaterThan(looked, 0, what)
        print("S206 KINDS, \(what): \(looked) looks, \(seen) with a line due, \(bad.count) wrong")
        return bad
    }
    /// No line twice.
    private func twice(_ track: SubtitleTrack) -> Int { let all = keys(track.all); return all.count - Set(all).count }

    /// Turns every subtitle stream of `url` on while it plays, from none and from each other, then jumps.
    private func goThrough(_ url: URL, at: Double, watch: Double = 1.0, jumpTo: Double? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let e = try play(url)
        let streams = try XCTUnwrap(e.info?.subtitleStreams.filter { $0.subtitleUnavailableReason == nil }, file: file, line: line)
        XCTAssertFalse(streams.isEmpty, "no subtitle stream", file: file, line: line)
        e.selectSubtitleTrack(nil); spin(0.3)
        if at > 0 { e.seek(to: at) }
        spin(5) { e.clockRate > 0 && e.currentTime > at + 0.3 }
        let runs = e.runsStarted
        var bad: [String] = []
        let name = url.lastPathComponent
        for stream in streams {
            let truth = reference(url, stream.index)
            XCTAssertGreaterThan(truth.count, 0, name, file: file, line: line)
            e.selectSubtitleTrack("s:\(stream.index)")
            spin(0.35)
            bad += wrong(e, truth, for: watch, "\(name) stream \(stream.index)")
            XCTAssertEqual(twice(e.embeddedSubtitles!), 0, "\(name): a line twice", file: file, line: line)
        }
        e.selectSubtitleTrack(nil); spin(0.3)
        XCTAssertEqual(e.embeddedSubtitles!.count, 0, "\(name): off", file: file, line: line)
        e.selectSubtitleTrack("s:\(streams[0].index)"); spin(0.3)
        XCTAssertEqual(e.runsStarted, runs, "\(name): new runs", file: file, line: line)
        if let jumpTo {
            e.seek(to: jumpTo); spin(5) { e.clockRate > 0 && e.currentTime > jumpTo }
            spin(0.3)
            bad += wrong(e, reference(url, streams[0].index), for: watch, "\(name) after a jump")
        }
        XCTAssertEqual(bad, [], file: file, line: line)
        e.shutdown()
    }

    /// Text: SRT, ASS with a style, mov_text; a long line is already showing when its track is chosen.
    func testTextSubtitlesChosenWhilePlaying() throws {
        let long = [(5.0, 34.0, "long")] + (0..<40).map { (Double($0) + 0.2, Double($0) + 0.8, "n\($0)") }
        let a = try srt("a.srt", long), b = try lines("G", 40)
        let ass = scratch.appendingPathComponent("s.ass")
        try X5.ffmpeg(["-i", a.path, "-y", ass.path])
        let video = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=40", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=40"]
        let codec = ["-max_interleave_delta", "0", "-c:v", "libx264", "-preset", "veryfast", "-g", "250", "-pix_fmt", "yuv420p", "-c:a", "aac"]
        let mkv = scratch.appendingPathComponent("text.mkv"), mp4 = scratch.appendingPathComponent("text.mp4")
        try X5.ffmpeg(video + ["-i", a.path, "-i", ass.path, "-i", b.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-map", "4:s", "-c:s:0", "srt", "-c:s:1", "ass", "-c:s:2", "srt"] + codec + ["-y", mkv.path])
        try X5.ffmpeg(video + ["-i", a.path, "-i", b.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-c:s", "mov_text"] + codec + ["-y", mp4.path])
        try goThrough(mkv, at: 12, jumpTo: 20)
        try goThrough(mp4, at: 12, jumpTo: 20)
    }

    /// A Blu-ray picture stream: a line from `start` to `end` seconds each.
    private func sup(_ name: String, _ shows: [(Double, Double)]) throws -> URL {
        func be(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
        func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        var file: [UInt8] = [], number = 0
        for (i, show) in shows.enumerated() {
            let width = 400 + i * 4, height = 40
            var rle: [UInt8] = []
            for _ in 0..<height { rle += [0x00, 0xC0 | UInt8(width >> 8), UInt8(width & 255), 0x01, 0x00, 0x00] }
            func segment(_ type: UInt8, _ time: Double, _ body: [UInt8]) { file += [0x50, 0x47] + be32(Int(time * 90_000)) + be32(0) + [type] + be(body.count) + body }
            segment(0x16, show.0, be(1920) + be(1080) + [0x10] + be(number) + [0x80, 0x00, 0x00, 0x01] + be(0) + [0x00, 0x00] + be(560) + be(930))
            segment(0x17, show.0, [0x01, 0x00] + be(560) + be(930) + be(width) + be(height))
            segment(0x14, show.0, [0x00, 0x00, 0x01, 0xEB, 0x80, 0x80, 0xFF])
            let length = rle.count + 4
            segment(0x15, show.0, be(0) + [0x00, 0xC0, UInt8(length >> 16 & 255), UInt8(length >> 8 & 255), UInt8(length & 255)] + be(width) + be(height) + rle)
            segment(0x80, show.0, [])
            segment(0x16, show.1, be(1920) + be(1080) + [0x10] + be(number + 1) + [0x00, 0x00, 0x00, 0x00])
            segment(0x17, show.1, [0x01, 0x00] + be(560) + be(930) + be(width) + be(height))
            segment(0x80, show.1, [])
            number += 2
        }
        let url = scratch.appendingPathComponent(name)
        try Data(file).write(to: url)
        return url
    }

    /// Picture subtitles: a line already showing when chosen, lines cleared by a later event.
    func testPictureSubtitlesChosenWhilePlaying() throws {
        let pgs = try sup("p.sup", [(5, 22)] + (23..<39).map { (Double($0), Double($0) + 0.6) })
        let mkv = scratch.appendingPathComponent("pgs.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=40", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=40", "-i", pgs.path,
                       "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:s", "copy", "-max_interleave_delta", "0", "-c:v", "libx264", "-preset", "veryfast", "-g", "250", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", mkv.path])
        try goThrough(mkv, at: 14, watch: 3, jumpTo: 25)
        // (PGS lines that follow each other while the second reader is at work.)
        try goThrough(mkv, at: 24, watch: 3, jumpTo: 8)
        try goThrough(X5.fixture("bitmap-dvdsub.mkv"), at: 4, watch: 2, jumpTo: 11)
        try goThrough(X5.fixture("bitmap-dvdsub.mkv"), at: 13, watch: 4)
        try goThrough(X5.fixture("bitmap-dvbsub.ts"), at: 0, watch: 2.5)
    }

    /// Far beyond what the second reader brought, the lines come from the reader of the run itself.
    func testLongAfterTheChoiceTheRunBringsTheLines() throws {
        let pgs = try sup("p.sup", (1..<55).map { (Double($0), Double($0) + 0.6) })
        let url = scratch.appendingPathComponent("both.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=60", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=60", "-i", try lines("E", 60).path, "-i", pgs.path,
                       "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-c:s:0", "srt", "-c:s:1", "copy", "-max_interleave_delta", "0", "-c:v", "libx264", "-preset", "veryfast", "-g", "250", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        let e = try play(url)
        let streams = try XCTUnwrap(e.info?.subtitleStreams.map(\.index))
        for stream in streams {
            e.selectSubtitleTrack(nil); e.seek(to: 3); spin(5) { e.clockRate > 0 && e.currentTime > 3 }
            let runs = e.runsStarted, floor = e.currentTime + 20
            e.selectSubtitleTrack("s:\(stream)")
            e.rate = 4; spin(12) { e.currentTime > floor + 8 }; e.rate = 1; spin(0.3)
            XCTAssertGreaterThan(e.currentTime, floor + 7, "stream \(stream)")
            XCTAssertEqual(wrong(e, reference(url, stream), for: 3, "stream \(stream), past \(floor) s"), [])
            XCTAssertEqual(e.runsStarted, runs)
        }
    }

    /// Closed captions in the picture keep the old way, chosen and left: a new run.
    func testCaptionsKeepTheOldWay() throws {
        let e = try play(X5.fixture("cc-h264.mp4"))
        spin(3) { e.subtitleTracks.contains { $0.id.hasPrefix("cc:") } }
        let channel = try XCTUnwrap(e.subtitleTracks.first { $0.id.hasPrefix("cc:") }?.id)
        var runs = e.runsStarted
        e.selectSubtitleTrack(channel); spin(1)
        XCTAssertEqual(e.runsStarted, runs + 1, "chosen")
        runs = e.runsStarted
        e.selectSubtitleTrack(nil); spin(1)
        XCTAssertEqual(e.runsStarted, runs + 1, "left")
    }

    // MARK: What comes after

    func testAfterTheChoiceEverythingGoesOnAsBefore() throws {
        let url = try film("film.mkv", seconds: 40)
        let e = try play(url)
        let streams = try XCTUnwrap(e.info?.subtitleStreams.map(\.index))
        let E = reference(url, streams[0]), G = reference(url, streams[1])
        func check(_ truth: SubtitleTrack?, _ letter: String, _ what: String, seconds: Double = 1.2) {
            XCTAssertEqual(wrong(e, truth, for: seconds, what), [], what)
            XCTAssertEqual(e.embeddedSubtitles!.all.filter { !($0.text ?? "").hasPrefix(letter) }.count, 0, "\(what): a line of another choice")
            XCTAssertEqual(twice(e.embeddedSubtitles!), 0, "\(what): a line twice")
        }
        func jump(_ to: Double) { e.seek(to: to); spin(5) { e.clockRate > 0 && e.currentTime > to }; spin(0.3) }
        e.selectSubtitleTrack("s:\(streams[0])"); spin(1)
        jump(12)
        var runs = e.runsStarted
        // Ten choices in a second.
        for i in 0..<10 { e.selectSubtitleTrack(i % 3 == 2 ? nil : "s:\(streams[i % 2])"); spin(0.1) }
        e.selectSubtitleTrack("s:\(streams[1])"); spin(0.3)
        XCTAssertEqual(e.runsStarted, runs)
        check(G, "G", "ten choices")
        let track = e.embeddedSubtitles
        e.selectSubtitleTrack("s:\(streams[1])")
        XCTAssertTrue(e.embeddedSubtitles === track && e.runsStarted == runs, "the same one again")
        jump(30); check(G, "G", "a jump on")
        jump(3); check(G, "G", "a jump back")
        e.selectSubtitleTrack("s:\(streams[0])"); spin(0.1)
        jump(20); check(E, "E", "a jump in the same moment")
        e.selectSubtitleTrack("s:\(streams[1])")
        e.rate = 2; spin(0.3); check(G, "G", "twice the speed"); e.rate = 1
        // A pause in the same moment: the line of the moment still comes.
        jump(14.1)
        e.selectSubtitleTrack("s:\(streams[0])"); e.pause(); spin(1)
        XCTAssertEqual(keys(e.embeddedSubtitles!.cues(at: e.currentTime)), keys(E.cues(at: e.currentTime)), "paused at once, at \(e.currentTime)")
        for _ in 0..<5 { e.stepFrame(forward: true); spin(0.1) }
        for _ in 0..<3 { e.stepFrame(forward: false); spin(0.4) }
        XCTAssertEqual(keys(e.embeddedSubtitles!.cues(at: e.currentTime)), keys(E.cues(at: e.currentTime)), "stepped, at \(e.currentTime)")
        e.play(); spin(0.5); check(E, "E", "Play after steps")
        // Paused films keep the old way: a new run.
        e.pause(); spin(0.3); runs = e.runsStarted
        e.selectSubtitleTrack("s:\(streams[1])"); spin(1)
        XCTAssertEqual(e.runsStarted, runs + 1, "a paused film")
        e.play(); spin(0.5); check(G, "G", "Play after a choice while paused")
        // Another sound track, or anything else that rebuilds the decoders.
        e.selectSubtitleTrack("s:\(streams[0])"); spin(0.3)
        e.restartWithCurrentSelection(); spin(1); check(E, "E", "a new run with new decoders")
        e.selectSubtitleTrack(nil); spin(0.3)
        jump(9); XCTAssertEqual(e.embeddedSubtitles!.count, 0, "off, then a jump")
        // To the end.
        e.selectSubtitleTrack("s:\(streams[1])"); spin(0.3)
        jump(37)
        e.selectSubtitleTrack("s:\(streams[0])"); spin(0.3)
        check(E, "E", "near the end, read to the end")
        spin(5) { !e.isPlaying }
        XCTAssertFalse(e.isPlaying, "the end")
        // Closed in the same moment.
        jump(5); e.play(); spin(0.5)
        e.selectSubtitleTrack("s:\(streams[1])")
        e.shutdown()
        spin(1)
    }

    /// The delay, the transcript, an A-B loop, Repeat.
    func testTheWindowAfterAChoice() throws {
        let url = try film("film.mkv", seconds: 40)
        let s = stage()
        s.open(url, autoplay: true)
        let m = s.model, own = m.subtitleTracks.map(\.id)
        m.selectSubtitleTrack(own[0]); s.watch(0.5)
        m.showsTranscript = true
        func line(_ letter: String, delay: Double, _ what: String) {
            var looks = 0, bad: [String] = []
            s.watch(2.5) {
                let now = m.engine!.currentTime - delay, n = Int(now.rounded(.down))
                guard now - Double(n) > 0.35, now - Double(n) < 0.65 else { return false }
                looks += 1
                if said(s) != "\(letter)\(n)" { bad.append("\"\(said(s))\" at \(m.engine!.currentTime)") }
                return false
            }
            XCTAssertGreaterThan(looks, 0, what)
            XCTAssertEqual(bad, [], what)
        }
        let runs = s.engine!.runsStarted
        for (delay, what) in [(-5.0, "delay below 0 before the choice"), (3.0, "delay above 0 before the choice")] {
            m.seek(to: 12); s.watch(3) { s.engine!.clockRate > 0 }
            m.selectSubtitleTrack(own[0]); m.setSubtitleDelay(delay); s.watch(1)
            m.selectSubtitleTrack(own[1]); s.watch(1.5)
            line("G", delay: delay, what)
        }
        m.setSubtitleDelay(0); s.watch(0.3)
        m.setSubtitleDelay(-5); s.watch(1)
        line("G", delay: -5, "delay below 0 after the choice")
        m.setSubtitleDelay(0); s.watch(0.5)
        XCTAssertEqual(s.engine!.runsStarted, runs + 2, "only the two jumps")
        m.selectSubtitleTrack(own[0]); s.watch(1.5)
        let texts = s.engine!.embeddedSubtitles!.all.compactMap(\.text)
        XCTAssertFalse(texts.isEmpty)
        XCTAssertEqual(m.transcript.transcript.lines.filter { !$0.text.hasPrefix("E") }.count, 0, "the transcript")
        XCTAssertGreaterThan(m.transcript.transcript.lines.count, 3, "the transcript")
        // Repeat: to the end and from the top.
        m.seek(to: 38); s.watch(3) { s.engine!.clockRate > 0 }
        m.selectSubtitleTrack(own[1])
        while m.playlist.repeatMode != .one { m.cycleRepeat() }
        s.watch(5) { s.engine!.currentTime > 0.5 && s.engine!.currentTime < 5 }
        line("G", delay: 0, "Repeat")
    }

    /// What the second reader of a choice reads is what the second reader of a jump reads, and it ends with the next jump or choice.
    func testTheSecondReaderOfAChoiceEnds() throws {
        let url = try film("film.mkv", seconds: 120)
        let e = try play(url)
        let streams = try XCTUnwrap(e.info?.subtitleStreams.map(\.index))
        e.selectSubtitleTrack("s:\(streams[0])"); spin(0.5)
        let passes = Box()
        SubtitlePreread.passEnded = { passes.add($0, SubtitlePreread.lastBytesRead) }
        e.seek(to: 60); spin(5) { passes.count == 1 && e.clockRate > 0 }
        spin(1)
        let jumpEnd = passes.last
        e.selectSubtitleTrack("s:\(streams[1])")
        let chosenAt = e.currentTime, began = Date()
        spin(5) { passes.count == 3 }
        let took = Date().timeIntervalSince(began)
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! NSNumber).int64Value
        print("S206 SECOND READER: a jump's read to \(jumpEnd) s; a choice at \(chosenAt) s read to \(passes.all.dropFirst()) s, \(passes.bytes.dropFirst()) of \(size) bytes (a jump: \(passes.bytes.first ?? 0)), \(W206.ms(took))")
        XCTAssertEqual(passes.count, 3, "it ended, both readings")
        XCTAssertLessThan(passes.all.max() ?? 1000, chosenAt + 20, "it read a short way past the clock, not the film")
        // The next choice and a jump end a reading under way.
        e.selectSubtitleTrack("s:\(streams[0])"); e.selectSubtitleTrack("s:\(streams[1])"); e.seek(to: 90)
        spin(3)
        XCTAssertEqual(wrong(e, reference(url, streams[1]), for: 1, "choices and a jump at once"), [])
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var times: [Double] = [], sizes: [Int64] = []
        func add(_ t: Double?, _ b: Int64) { lock.withLock { times.append(t ?? -1); sizes.append(b) } }
        var count: Int { lock.withLock { times.count } }
        var last: Double { lock.withLock { times.last ?? -1 } }
        var all: [Double] { lock.withLock { times } }
        var bytes: [Int64] { lock.withLock { sizes } }
    }

    // MARK: Finding 2

    private func sparse() throws -> URL {
        let lines = stride(from: 45, to: 390, by: 45).map { (Double($0) - 2, Double($0) + 3, "E\($0)") }
        let url = scratch.appendingPathComponent("long.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=400", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=400", "-i", try srt("sparse.srt", lines).path,
                       "-map", "0:v", "-map", "1:a", "-map", "2:s", "-max_interleave_delta", "0", "-c:v", "libx264", "-preset", "veryfast", "-g", "250", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "srt", "-y", url.path])
        return url
    }

    /// A pause right after a jump shows the line of that place; no line of the place left shows while the new one fills.
    func testAPauseRightAfterAJumpShowsTheLine() throws {
        let url = try sparse()
        let s = stage()
        s.open(url, autoplay: true)
        let m = s.model, own = m.subtitleTracks.map(\.id)
        m.selectSubtitleTrack(own[0]); s.watch(0.5)
        var met = 0, missing: [String] = [], old: [String] = [], looks = 0
        for place in stride(from: 45, to: 390, by: 45) {
            HybridEngine.audioDecodeStall = nil
            m.play(); s.watch(0.3)
            // (A heavy film takes this long by itself.)
            HybridEngine.audioDecodeStall = (at: Double(place) + 0.4, seconds: 0.4)
            func otherPlace() -> Bool { looks += 1; if !said(s).isEmpty, said(s) != "E\(place)" { old.append("\"\(said(s))\" on the way to \(place)") }; return false }
            m.seek(to: Double(place) + 0.5)
            _ = otherPlace()
            let store = { s.engine!.embeddedSubtitles!.all.contains { $0.start < Double(place) + 0.5 && $0.end > Double(place) + 0.5 } }
            s.watch(1) { _ = otherPlace(); return s.engine!.clockRate == 0 }
            s.watch(1) { _ = otherPlace(); return store() || s.engine!.clockRate > 0 }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            guard store(), s.engine!.clockRate == 0 else { m.pause(); continue }
            met += 1
            m.pause(); s.watch(1, until: otherPlace)
            if said(s) != "E\(place)" { missing.append("\"\(said(s))\" at \(m.engine!.currentTime)") }
        }
        print("S206 FINDING 2: \(met) pauses before the clock ran, without their line: \(missing.count) \(missing); \(looks) looks, a line of another place: \(old.count)")
        XCTAssertGreaterThan(met, 0, "the moment was never met")
        XCTAssertEqual(missing, [])
        XCTAssertEqual(old, [])
    }
}
