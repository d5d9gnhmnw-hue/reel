import AppKit
import AVFoundation
import AVKit
import SwiftUI
import XCTest
@testable import Reel

/// The check of lane SB209: what the hunter's tests leave open. (Support: HuntSB209Support.swift.)
@MainActor
final class HuntSB209CheckTests: XCTestCase {
    private var scratch: URL!
    private var rooms: [SB209.Room] = []
    override func setUpWithError() throws { scratch = try X5.scratch("sb209k") }
    override func tearDownWithError() throws {
        rooms.forEach { $0.end() }; rooms = []
        NativeEngine.assetHoldForTests = nil
        try? FileManager.default.removeItem(at: scratch)
    }
    private func room(_ mode: EngineSelector.Mode = .automatic, size: CGSize = CGSize(width: 640, height: 360), _ change: (Preferences) -> Void = { _ in }) -> SB209.Room {
        let r = SB209.Room(mode, size: size, change); rooms.append(r); return r
    }
    private func leave(_ r: SB209.Room) { r.end(); rooms.removeAll { $0 === r } }
    private func say(_ t: String) { print("CHECK " + t) }

    /// What the system player would show, and when, by the track's own words: a listener on an AVPlayer of its own.
    private final class Listener: NSObject, AVPlayerItemLegibleOutputPushDelegate, @unchecked Sendable {
        var heard: [(time: Double, text: String)] = []
        func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
            heard.append((itemTime.seconds, strings.map(\.string).joined(separator: "|")))
        }
    }
    private func systemWords(_ film: URL, rate: Float = 2, limit: Double = 20) async throws -> [(time: Double, text: String)] {
        let asset = AVURLAsset(url: film), item = AVPlayerItem(asset: asset), player = AVPlayer(playerItem: item), listener = Listener()
        player.isMuted = true
        let output = AVPlayerItemLegibleOutput()
        output.setDelegate(listener, queue: .main)
        output.suppressesPlayerRendering = true
        item.add(output)
        let group = try await asset.loadMediaSelectionGroup(for: .legible)
        let end = Date().addingTimeInterval(limit)
        while item.status != .readyToPlay, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        if let group { item.select(group.options.first, in: group) }
        player.rate = rate
        let length = item.duration.seconds
        while player.currentTime().seconds < length - 0.05, player.rate > 0, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        player.pause()
        player.replaceCurrentItem(with: nil)
        return listener.heard
    }

    // MARK: 3. Times

    /// The lines that Reel draws over an MP4 come at the times at which the system player drew them, also in films with an odd beginning.
    func testTheLinesOfAnMP4ComeWhenTheSystemPlayerShowsThem() async throws {
        let plain = try SB209.film(scratch, "plain.mp4", seconds: 12, subtitles: [.init("inside")])
        var films: [(String, URL)] = [("plain", plain)]
        func made(_ what: String, _ args: [String]) throws {
            let url = scratch.appendingPathComponent("t-\(films.count).mp4")
            try X5.ffmpeg(args + ["-y", url.path]); films.append((what, url))
        }
        try made("everything 3 s later (edit list)", ["-i", plain.path, "-map", "0", "-c", "copy", "-output_ts_offset", "3"])
        try made("picture 0.5 s later than sound", ["-itsoffset", "0.5", "-i", plain.path, "-i", plain.path, "-map", "0:v", "-map", "1:a", "-map", "1:s", "-c", "copy"])
        try made("sound 0.5 s later than picture", ["-itsoffset", "0.5", "-i", plain.path, "-i", plain.path, "-map", "1:v", "-map", "0:a", "-map", "1:s", "-c", "copy"])
        try made("cut out, copied", ["-ss", "2.35", "-i", plain.path, "-map", "0", "-c", "copy"])
        try made("fragments", ["-i", plain.path, "-map", "0", "-c", "copy", "-movflags", "frag_keyframe+empty_moov+default_base_moof"])
        try made("fragments that begin at 30 s", ["-i", plain.path, "-map", "0", "-c", "copy", "-output_ts_offset", "30", "-movflags", "frag_keyframe+empty_moov+default_base_moof"])
        try made("B pictures, no edit list", ["-i", plain.path, "-map", "0", "-c:v", "libx264", "-bf", "3", "-g", "50", "-c:a", "copy", "-c:s", "copy", "-use_editlist", "0"])
        // The first line comes late, as in every film.
        let late = scratch.appendingPathComponent("late.srt")
        try Data(SB209.srt([(4.4, 5.9, "inside 0"), (6.4, 7.9, "inside 1"), (8.4, 9.9, "inside 2")]).utf8).write(to: late)
        try made("the first line at 4.4 s", ["-i", plain.path, "-i", late.path, "-map", "0:v", "-map", "0:a", "-map", "1:s", "-c", "copy", "-c:s", "mov_text", "-metadata:s:s:0", "language=eng"])
        try made("the first line at 4.4 s, cut at 2 s", ["-ss", "2", "-i", films.last!.1.path, "-map", "0", "-c", "copy"])
        var keptBySystem: [String] = []
        for (what, film) in films {
            for type in [AVMediaType.text, .subtitle, .video] {
                for track in try await AVURLAsset(url: film).loadTracks(withMediaType: type) {
                    let segments = try await track.load(.segments)
                    var texts: [String] = []
                    for part in segments {
                        let from = part.timeMapping.source.start.seconds, at = part.timeMapping.target.start.seconds, end = part.timeMapping.target.end.seconds
                        texts.append(part.isEmpty ? String(format: "empty %.3f-%.3f", at, end) : String(format: "%.3f shown %.3f-%.3f", from, at, end))
                    }
                    let start = try Demuxer(url: film).startOffsetSeconds
                    say("PLACES \(what), \(type.rawValue): \(texts), Reel counts from \(start)")
                }
            }
            let words = try await systemWords(film)
            let info = try Demuxer(url: film)
            // What Reel draws in the player; nil while it leaves the lines to the system.
            let engine = NativeEngine(url: film, info: info.info); engine.load()
            let end = Date().addingTimeInterval(5)
            while !engine.tracksAreKnown || engine.item?.status != .readyToPlay, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
            engine.selectSubtitleTrack(engine.subtitleTracks.first?.id); try await Task.sleep(for: .milliseconds(1200))
            let drawn = engine.embeddedSubtitles?.all
            XCTAssertNotNil(engine.selectedSubtitleTrackID, what)
            engine.shutdown()
            guard let cues = drawn else { say("TIMES \(what): left to the system"); keptBySystem.append(what); continue }
            var off: [Double] = [], seen = Set<String>()
            for w in words where !w.text.isEmpty { guard seen.insert(w.text).inserted, let cue = cues.first(where: { $0.text == w.text }) else { continue }; off.append(cue.start - w.time) }
            // (The first line after the start is given at the place where the player began.)
            let later = off.dropFirst()
            say(String(format: "TIMES %@: offset of the file %.3f, %d lines by the system, %d by Reel, Reel minus system %.3f to %.3f s", what, info.startOffsetSeconds, seen.count, cues.count, later.min() ?? .nan, later.max() ?? .nan) + " first \(words.first { !$0.text.isEmpty }.map { String(format: "%.2f %@", $0.time, $0.text) } ?? "-") / \(cues.first.map { String(format: "%.2f %@", $0.start, $0.text ?? "") } ?? "-")")
            XCTAssertLessThan(later.map(abs).max() ?? 9, 0.1, what)
        }
        XCTAssertTrue(keptBySystem.allSatisfy { $0.contains("cut") || $0.contains("later (edit list)") }, "Reel's letters for every ordinary film: \(keptBySystem)")
    }

    // MARK: 1. What nobody asked for

    /// The same over and over, also when the list of tracks comes late: never an unasked line over sound in the viewer's language.
    func testNothingUnaskedHoweverLateTheTracksAreKnown() throws {
        let film = try SB209.film(scratch, "Late.mp4", seconds: 8, subtitles: [.init("inside"), .init("dedans", "fra")])
        for hold in [0, 30, 150, 600, 1500] {
            NativeEngine.assetHoldForTests = hold == 0 ? nil : { try? await Task.sleep(for: .milliseconds(hold)) }
            // (The late answer is where the fault stood last: 1 of 6. The others came right long before, so two of each guard them.)
            var shown = 0
            let rounds = hold == 1500 ? 6 : 2
            for round in 0..<rounds {
                let r = room(); XCTAssertTrue(r.open(film, autoplay: round % 2 == 0)); r.wait(2 + Double(hold) / 1000) { !r.model.activeCues.isEmpty || !SB209.systemLines(r.model).isEmpty }
                if !r.model.activeCues.isEmpty || !SB209.systemLines(r.model).isEmpty { shown += 1 }
                leave(r)
            }
            say("LATE \(hold) ms: shown unasked \(shown) of \(rounds)")
            XCTAssertEqual(shown, 0, "\(hold) ms")
        }
    }

    /// The remembered subtitle file of a film is gone: 2.0.8 showed nothing over sound in the viewer's language.
    func testNothingUnaskedWhenTheRememberedFileIsGone() throws {
        let film = try SB209.film(scratch, "Gone.mp4", seconds: 8, subtitles: [.init("inside")])
        for (what, choice) in [("a file that is gone", TrackChoice(kind: .external, id: scratch.appendingPathComponent("elsewhere.srt").absoluteString, title: "elsewhere.srt")),
                               ("the empty Forced track of 2.0.8", TrackChoice(kind: .track, id: "l:1", language: "en", title: "English Forced")),
                               ("a track that is gone", TrackChoice(kind: .track, id: "l:6", language: "sv", title: "Swedish"))] {
            let r = room { $0.rememberTracks = true; $0.updateRememberedTracks(for: film) { $0.subtitle = choice } }
            XCTAssertTrue(r.open(film, autoplay: true)); r.wait(2) { !r.model.activeCues.isEmpty || !SB209.systemLines(r.model).isEmpty }
            say("GONE \(what): chosen \(r.model.selectedSubtitleTrackID ?? "none"), \(r.model.activeCues.first?.text ?? "-"), system \(SB209.systemLines(r.model).count), message \(r.model.hud?.text ?? "-")")
            XCTAssertTrue(r.model.activeCues.isEmpty && SB209.systemLines(r.model).isEmpty, "\(what): \(r.model.activeCues.first?.text ?? "a line of the system")")
            leave(r)
        }
    }

    /// Nothing is written down when Reel takes back what the system put on.
    func testNothingIsRememberedWhenNobodyChose() throws {
        let films = try (1...2).map { try SB209.film(scratch, "show/Show S01E0\($0).mp4", seconds: 5, subtitles: [.init("inside")]) }
        let r = room { $0.rememberTracks = true }
        XCTAssertTrue(r.open(films[0], autoplay: true)); r.wait(1)
        XCTAssertNil(r.prefs.rememberedTracks(for: films[0])?.subtitle)
        XCTAssertNil(r.prefs.seriesChoices(for: films[0])?.subtitle)
        // Chosen by hand: kept here, and in the next episode.
        r.model.selectSubtitleTrack(r.model.embeddedSubtitleTracks.first?.id); r.wait(1) { !r.model.activeCues.isEmpty }
        XCTAssertFalse(r.model.activeCues.isEmpty)
        XCTAssertTrue(r.open(films[1], autoplay: true)); r.wait(2) { !r.model.activeCues.isEmpty }
        XCTAssertFalse(r.model.activeCues.isEmpty, "the next episode")
        XCTAssertTrue(r.open(films[0], autoplay: true)); r.wait(2) { !r.model.activeCues.isEmpty }
        XCTAssertFalse(r.model.activeCues.isEmpty, "the first one again")
    }

    // MARK: 3. One line, once

    /// Looks at every turn of the main loop whether the line of this place stands, and how long none or a wrong one or two did.
    private struct Watch { var missing = 0.0, wrong = 0.0, both = 0.0, longest = 0.0, passes = 0 }
    private func watch(_ r: SB209.Room, _ seconds: Double, word: String, gap: Double = 0.9, _ body: ((Double) -> Void)? = nil) -> Watch {
        var w = Watch(), run = 0.0, last = CACurrentMediaTime()
        let start = last
        r.wait(seconds) {
            let now = CACurrentMediaTime(), step = now - last; last = now
            body?(now - start)
            w.passes += 1
            guard let t = r.model.engine?.currentTime else { return false }
            let part = t - floor(t)
            let own = r.model.activeCues.map { $0.text ?? "" }, system = !SB209.systemLines(r.model).isEmpty
            var bad = false
            if part > 0.12, part < gap - 0.05 {
                if own.isEmpty && !system { w.missing += step; bad = true }
                if let one = own.first, one != "\(word) \(Int(t))" || own.count > 1 { w.wrong += step; bad = true }
                if !own.isEmpty && system { w.both += step; bad = true }
            } else if part > gap + 0.09, part < 0.99, !own.isEmpty || system { w.wrong += step; bad = true }
            run = bad ? run + step : 0
            w.longest = max(w.longest, run)
            return false
        }
        return w
    }
    private func text(_ w: Watch) -> String { String(format: "none %.0f ms, wrong %.0f ms, both %.0f ms, longest %.0f ms (%d looks)", w.missing * 1000, w.wrong * 1000, w.both * 1000, w.longest * 1000, w.passes) }

    func testOneLineOnceWhateverHappens() throws {
        let film = try SB209.film(scratch, "Once.mp4", seconds: 40, size: "640x360", subtitles: [.init("inside"), .init("dedans", "fra")])
        // Opening with the wish set, playing at once.
        for round in 0..<4 {
            let r = room { $0.preferredSubtitleLanguage = "en" }
            r.model.open(film, playlist: .explicit([film]), autoplay: true)
            r.wait(10) { (r.model.engine?.currentTime ?? 0) > 0.02 }
            let w = watch(r, 2, word: "inside"); say("ONCE opening \(round): \(text(w))"); XCTAssertLessThan(w.longest, 0.25)
            leave(r)
        }
        // Resumed.
        do {
            let r = room { $0.preferredSubtitleLanguage = "en"; $0.resumePlayback = true; $0.savePosition(20.3, for: film) }
            var places: [Double] = []
            r.model.open(film, playlist: .explicit([film]), autoplay: true)
            r.wait(10) { if places.last != r.model.currentTime { places.append(r.model.currentTime) }; return (r.model.engine?.currentTime ?? 0) > 20.4 }
            let w = watch(r, 2, word: "inside"); say("ONCE resumed: \(text(w)); the clock of the window went \(places.prefix(12).map { String(format: "%.2f", $0) })")
            XCTAssertLessThan(w.longest, 0.25)
            leave(r)
        }
        let r = room { $0.preferredSubtitleLanguage = "en" }
        XCTAssertTrue(r.open(film, autoplay: true)); r.wait(1)
        for rate in [Float(0.25), 0.5, 2, 4, 1] {
            r.model.seek(to: 3); r.wait(0.4); r.model.rate = rate; r.wait(0.2)
            let w = watch(r, 2.5, word: "inside"); say("ONCE at \(rate)x: \(text(w))")
            if rate <= 1 { XCTAssertLessThan(w.longest, 0.25, "\(rate)x") }
        }
        // An A-B loop.
        r.model.seek(to: 5.5); r.wait(0.4)
        r.model.abLoop.a = 5.4; r.model.abLoop.b = 7.6
        var jumps = 0, before = 0.0
        let loop = watch(r, 7, word: "inside") { _ in let t = r.model.engine?.currentTime ?? 0; if t < before - 1 { jumps += 1 }; before = t }
        say("ONCE A-B loop, \(jumps) times back: \(text(loop))"); XCTAssertGreaterThan(jumps, 1); XCTAssertLessThan(loop.longest, 0.25)
        r.model.abLoop.a = nil; r.model.abLoop.b = nil
        // Another track again and again.
        let ids = r.model.embeddedSubtitleTracks.map(\.id)
        var wait: [Double] = []
        for k in 0..<12 {
            let id = ids[k % 2], word = k % 2 == 0 ? "inside" : "dedans"
            r.model.seek(to: 10.3); r.wait(0.15)
            r.model.selectSubtitleTrack(id)
            let from = CACurrentMediaTime()
            r.wait(3) { r.model.activeCues.first?.text?.hasPrefix(word) == true }
            wait.append(CACurrentMediaTime() - from)
            XCTAssertTrue(SB209.systemLines(r.model).isEmpty)
        }
        say("ONCE another track: its line stands after \(wait.map { String(format: "%.0f", $0 * 1000) }) ms")
        for id in [ids[0], ids[1], ids[0], nil, ids[1], ids[0]] { r.model.selectSubtitleTrack(id) }
        r.model.seek(to: 12.3); r.wait(1) { r.model.activeCues.first?.text == "inside 12" || r.model.activeCues.first?.text == "inside 13" }
        XCTAssertEqual(r.model.activeCues.first?.text?.prefix(6), "inside")
        // To the end, and from the beginning again.
        r.model.seek(to: 37.2); let toEnd = watch(r, 3.4, word: "inside"); say("ONCE to the end: \(text(toEnd)), stands at \(r.model.engine?.currentTime ?? -1)")
        r.model.play(); r.wait(5) { let t = r.model.engine?.currentTime ?? 99; return t > 0.02 && t < 2 }
        let again = watch(r, 2, word: "inside"); say("ONCE over again: \(text(again))"); XCTAssertLessThan(again.longest, 0.25)
    }

    // MARK: 3. The small window

    func testASmallWindowThatCouldNotStart() throws {
        let film = try SB209.film(scratch, "Pip.mp4", seconds: 20, size: "640x360", subtitles: [.init("inside")])
        let r = room { $0.preferredSubtitleLanguage = "en" }
        XCTAssertTrue(r.open(film)); r.model.seek(to: 3.4); r.wait(2) { !r.model.activeCues.isEmpty }
        let engine = try XCTUnwrap(r.model.engine as? NativeEngine)
        guard let controller = AVPictureInPictureController(playerLayer: engine.playerLayer) else { say("PIP not here"); return }
        let small = r.controller.pictureInPicture
        _ = small.isAvailable   // attaches the engine
        (small as AVPictureInPictureControllerDelegate).pictureInPictureControllerWillStartPictureInPicture?(controller); r.wait(0.5)
        say("PIP will start: Reel \(r.model.activeCues.count), system \(SB209.systemLines(r.model).count), attached \(small.isAvailable)")
        (small as AVPictureInPictureControllerDelegate).pictureInPictureController?(controller, failedToStartPictureInPictureWithError: NSError(domain: "x", code: 1)); r.wait(1) { !r.model.activeCues.isEmpty && SB209.systemLines(r.model).isEmpty }
        say("PIP could not start: Reel \(r.model.activeCues.count), system \(SB209.systemLines(r.model).count)")
        XCTAssertFalse(r.model.activeCues.isEmpty, "Reel draws again")
        XCTAssertTrue(SB209.systemLines(r.model).isEmpty, "and the system does not")
        // Back and forth while the film plays, wherever a line is: one of the two draws, and nothing is left standing.
        (small as AVPictureInPictureControllerDelegate).pictureInPictureControllerDidStopPictureInPicture?(controller)
        r.model.seek(to: 1); r.model.play(); r.wait(0.5)
        var both = 0.0, none = 0.0, longest = 0.0, run = 0.0, inside = 0, last = CACurrentMediaTime()
        for k in 0..<12 {
            if k % 2 == 0 { (small as AVPictureInPictureControllerDelegate).pictureInPictureControllerWillStartPictureInPicture?(controller) }
            else { (small as AVPictureInPictureControllerDelegate).pictureInPictureControllerDidStopPictureInPicture?(controller) }
            r.wait(0.6 + Double(k) * 0.11) {
                let own = !r.model.activeCues.isEmpty, system = !SB209.systemLines(r.model).isEmpty, now = CACurrentMediaTime(), t = (r.model.engine?.currentTime ?? 0).truncatingRemainder(dividingBy: 1)
                if own && system { both += now - last; run += now - last; longest = max(longest, run) } else { run = 0 }
                if !own && !system, t > 0.1, t < 0.8 { none += now - last; inside += 1 }
                last = now; return false
            }
        }
        say(String(format: "PIP back and forth 12 times while it plays: both %.0f ms (longest %.0f), no line %.0f ms", both * 1000, longest * 1000, none * 1000))
    }

    // MARK: Second look

    private func drawn(_ boxes: [CGRect], canvas: CGSize = CGSize(width: 1920, height: 1080), film: CGRect, whole: CGRect? = nil, view: CGSize = CGSize(width: 960, height: 540), bar: CGFloat = 0) throws -> [CGRect] {
        // Each picture has a color of its own, so that it is found again.
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1)]
        let bitmaps = try boxes.enumerated().map { i, box in
            let c = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            c.setFillColor(CGColor(red: colors[i].0, green: colors[i].1, blue: colors[i].2, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            return SubtitleCue.Bitmap(image: try XCTUnwrap(c.makeImage()), rect: box)
        }
        let cue = SubtitleCue(start: 0, end: 9, text: nil, bitmaps: bitmaps, canvasSize: canvas)
        let host = NSHostingView(rootView: SubtitleOverlay(cues: [cue], videoRect: film, pictureRect: whole, scale: 1, bottomInset: bar).frame(width: view.width, height: view.height).background(Color.black))
        host.frame = CGRect(origin: .zero, size: view)
        host.layoutSubtreeIfNeeded()
        let d = try XCTUnwrap(SB209.Drawn(host))
        return boxes.indices.map { i in d.area { r, g, b, _ in i == 0 ? r > 150 && g < 110 && b < 110 : i == 1 ? g > 150 && r < 170 && b < 110 : b > 150 && r < 110 && g < 110 } ?? .null }
    }

    /// Shapes of films, windows and pages the hunter did not draw.
    func testPicturesOfEveryShape() throws {
        func show(_ what: String, _ boxes: [CGRect], canvas: CGSize = CGSize(width: 1920, height: 1080), film: CGRect, whole: CGRect? = nil, view: CGSize = CGSize(width: 960, height: 540), bar: CGFloat = 0) throws -> [CGRect] {
            let r = try drawn(boxes, canvas: canvas, film: film, whole: whole, view: view, bar: bar)
            say("SHAPE \(what): \(r.map { SB209.text($0) })"); return r
        }
        let bar = ControlBarLayout.reservedHeight
        // A long line (1,560 of 1,920, the width discs allow) over a 4:3 film in a window of its shape: all of it is to be read.
        for (what, width) in [("1,560 wide", 1560.0), ("1,200 wide", 1200.0)] {
            let box = CGRect(x: 960 - width / 2, y: 930, width: width, height: 90)
            let r = try show("4:3 film in a 4:3 window, \(what)", [box], film: CGRect(x: 0, y: 0, width: 720, height: 540), view: CGSize(width: 720, height: 540))[0]
            XCTAssertEqual(r.width / max(r.height, 1), width / 90, accuracy: width / 90 * 0.06, "\(what): cut off or squashed")
            let tall = try show("upright 9:16, \(what)", [box], film: CGRect(x: 0, y: 0, width: 304, height: 540), view: CGSize(width: 304, height: 540))[0]
            say("   upright: \(SB209.text(tall))")
        }
        let line = CGRect(x: 560, y: 930, width: 800, height: 90), top = CGRect(x: 560, y: 60, width: 800, height: 90), sign = CGRect(x: 100, y: 640, width: 300, height: 90)
        for (what, film) in [("16:9", CGRect(x: 0, y: 0, width: 960, height: 540)), ("2.39:1", CGRect(x: 0, y: 70, width: 960, height: 400))] {
            _ = try show("\(what), top and bottom", [top, line], film: film)
            _ = try show("\(what), top and bottom, bar", [top, line], film: film, bar: bar)
            _ = try show("\(what), a sign and a line, bar", [sign, line], film: film, bar: bar)
        }
        _ = try show("2.39:1 in its own window", [top, line], film: CGRect(x: 0, y: 0, width: 960, height: 402), view: CGSize(width: 960, height: 402))
        _ = try show("2.39:1 in its own window, bar", [top, line], film: CGRect(x: 0, y: 0, width: 960, height: 402), view: CGSize(width: 960, height: 402), bar: bar)
        _ = try show("2.39:1 in a small window, bar", [top, line], film: CGRect(x: 0, y: 0, width: 480, height: 201), view: CGSize(width: 480, height: 201), bar: bar)
        _ = try show("a page larger than the picture's lower half, bar", [CGRect(x: 100, y: 200, width: 1700, height: 800)], film: CGRect(x: 0, y: 0, width: 960, height: 540), bar: bar)
        // DVD in both shapes, DVB in HD over a film stored 1440x1080 and shown 16:9.
        for (what, canvas, film) in [("DVD NTSC 16:9", CGSize(width: 720, height: 480), CGRect(x: 0, y: 0, width: 960, height: 540)), ("DVD NTSC 4:3", CGSize(width: 720, height: 480), CGRect(x: 120, y: 0, width: 720, height: 540)),
                                     ("DVD PAL 16:9", CGSize(width: 720, height: 576), CGRect(x: 0, y: 0, width: 960, height: 540)), ("DVB HD", CGSize(width: 1920, height: 1080), CGRect(x: 0, y: 0, width: 960, height: 540)),
                                     ("720p page", CGSize(width: 1280, height: 720), CGRect(x: 0, y: 70, width: 960, height: 400)), ("4K page", CGSize(width: 3840, height: 2160), CGRect(x: 0, y: 70, width: 960, height: 400))] {
            _ = try show(what, [CGRect(x: canvas.width * 0.25, y: canvas.height * 0.85, width: canvas.width * 0.5, height: canvas.height * 0.1)], canvas: canvas, film: film)
        }
    }

    /// Tracks that only the system player can draw stay with it: closed captions, TTML, WebVTT in an MP4.
    func testTracksOfOtherKindsAreStillDrawn() throws {
        var films: [(String, URL)] = [("c608 in a MOV", X5.fixture("cc-c608.mov"))]
        let plain = try SB209.film(scratch, "Kinds.mp4", seconds: 12, subtitles: [])
        let srt = scratch.appendingPathComponent("kinds.srt")
        // (No holes: a sample of nothing would be too short to be rewritten.)
        try Data(SB209.srt((0..<12).map { (Double($0), Double($0) + 1, "XXXXXXXXXXXXXXinside \($0)") }).utf8).write(to: srt)
        let ttml = scratch.appendingPathComponent("ttml.mp4")
        try X5.ffmpeg(["-i", plain.path, "-i", srt.path, "-map", "0:v", "-map", "0:a", "-map", "1:s", "-c", "copy", "-c:s", "ttml", "-metadata:s:s:0", "language=eng", "-y", ttml.path]); films.append(("TTML", ttml))
        let vtt = scratch.appendingPathComponent("vtt.mp4")
        try X5.ffmpeg(["-i", plain.path, "-i", srt.path, "-map", "0:v", "-map", "0:a", "-map", "1:s", "-c", "copy", "-c:s", "mov_text", "-metadata:s:s:0", "language=eng", "-y", vtt.path])
        // The text samples and their description become WebVTT's, byte for byte in their places.
        var data = try Data(contentsOf: vtt), at = data.startIndex, count = 0
        while let r = data.range(of: Data("XXXXXXXXXXXXXX".utf8), in: at..<data.endIndex) {
            let n = Int(data[r.lowerBound - 2]) << 8 | Int(data[r.lowerBound - 1]), payload = n - 14
            func be(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
            data.replaceSubrange(r.lowerBound - 2..<r.upperBound, with: be(16 + payload) + Array("vttc".utf8) + be(8 + payload) + Array("payl".utf8))
            count += 1; at = r.upperBound
        }
        let entry = try XCTUnwrap(data.range(of: Data("tx3g".utf8))), size = Int(data[entry.lowerBound - 2]) << 8 | Int(data[entry.lowerBound - 1])
        var made: [UInt8] = Array("wvtt".utf8) + [0, 0, 0, 0, 0, 0, 0, 1] + [0, 0, 0, 14] + Array("vttCWEBVTT".utf8)
        let rest = size - 4 - made.count
        made += [0, 0, UInt8(rest >> 8), UInt8(rest & 255)] + Array("free".utf8) + [UInt8](repeating: 0, count: rest - 8)
        data.replaceSubrange(entry.lowerBound..<entry.lowerBound + size - 4, with: made)
        if let h = data.range(of: Data("sbtl".utf8)) { data.replaceSubrange(h, with: Data("text".utf8)) }
        try data.write(to: vtt); films.append(("WebVTT (\(count) lines)", vtt))
        for (what, film) in films {
            let r = room(.native)
            guard r.open(film) else { say("KIND \(what): does not open, \(r.model.status)"); leave(r); continue }
            r.wait(0.5)
            let streams = r.model.info?.subtitleStreams.map { "\($0.codecName) \($0.language ?? "-")" } ?? []
            say("KIND \(what): engine \(r.model.engineKind.map { "\($0)" } ?? "-"), streams \(streams), tracks \(r.model.embeddedSubtitleTracks.map(\.title)), at first \(r.model.selectedSubtitleTrackID ?? "none")")
            for track in r.model.embeddedSubtitleTracks where !track.isMachineMade {
                r.model.selectSubtitleTrack(track.id)
                var system = 0, own = 0
                r.model.seek(to: 0); r.wait(0.2); r.model.play()
                r.wait(5) { system = max(system, SB209.systemLines(r.model).count + (r.model.engine?.layer).map { classes($0).filter { $0.hasPrefix("FigCaption") }.count }!); own = max(own, r.model.activeCues.count); return false }
                r.model.pause()
                say("KIND \(what), \(track.title): lines by the system \(system), by Reel \(own) \(r.model.activeCues.first?.text ?? "")")
                if !track.isForced { XCTAssertGreaterThan(system + own, 0, "\(what): \(track.title) shows nothing") }
            }
            leave(r)
        }
    }

    /// A film from a server: the system player draws, and nothing is read beside it.
    func testAFilmFromAServerIsAsBefore() throws {
        try reelSkipUnless(P8.webAllowed, "plain http cannot be allowed in this test program")
        let film = try SB209.film(scratch, "web.mp4", seconds: 20, size: "640x360", subtitles: [.init("inside")])
        let server = try P8Server(film, bytesPerSecond: 20_000_000); defer { server.goAway() }
        let r = room()
        XCTAssertTrue(r.open(server.url, autoplay: true)); r.wait(1)
        say("WEB engine \(r.model.engineKind.map { "\($0)" } ?? "-"), tracks \(r.model.embeddedSubtitleTracks.map(\.title)), at first \(r.model.selectedSubtitleTrackID ?? "none"), \(server.requests) requests")
        r.model.selectSubtitleTrack(r.model.embeddedSubtitleTracks.first { !$0.isForced }?.id)
        var system = 0; r.wait(3) { system = max(system, SB209.systemLines(r.model).count); return false }
        say("WEB chosen: lines by the system \(system), by Reel \(r.model.activeCues.count), \(server.requests) requests, delay: \(r.model.subtitleDelayUnavailableReason ?? "works")")
        XCTAssertGreaterThan(system + r.model.activeCues.count, 0)
        r.model.selectSubtitleTrack(nil); r.wait(1.5)
        XCTAssertEqual(SB209.systemLines(r.model).count, 0)
    }

    private func megabytes() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
    /// How often the film is open in this process.
    private func opened(_ film: URL) -> Int {
        let wanted = film.resolvingSymlinksInPath().path
        return (0..<Int32(getdtablesize())).filter { fd in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            return fcntl(fd, F_GETPATH, &path) == 0 && String(cString: path) == wanted
        }.count
    }

    /// 200 films opened and closed: no file stays open, memory stays level.
    func testTwoHundredOpenings() throws {
        let film = try SB209.film(scratch, "Many.mp4", seconds: 6, subtitles: [.init("inside")]), info = try MediaProbe.probe(film)
        var story: [String] = []
        for k in 1...200 {
            autoreleasepool {
                let engine = NativeEngine(url: film, info: info); engine.load()
                let end = Date().addingTimeInterval(5)
                while !engine.tracksAreKnown || engine.item?.status != .readyToPlay, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.002)) }
                engine.selectSubtitleTrack(engine.subtitleTracks.first?.id)
                if k % 3 != 0 { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }   // every third one is closed while it reads
                engine.shutdown()
            }
            if k % 40 == 0 { RunLoop.current.run(until: Date().addingTimeInterval(0.7)); story.append(String(format: "%d: %.0f MB, %d times open", k, megabytes(), opened(film))) }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        say("MANY \(story); at the end \(opened(film)) times open")
        XCTAssertEqual(opened(film), 0)
    }

    private func classes(_ layer: CALayer) -> [String] {
        layer.isHidden || layer.opacity < 0.01 ? [] : (layer.contents != nil ? ["\(type(of: layer)) \(Int(layer.bounds.width))x\(Int(layer.bounds.height))"] : []) + (layer.sublayers ?? []).flatMap(classes)
    }

    /// The next film of a list, the same film in two windows, a window closed while the lines are read: every window has its own lines.
    func testTheNextFilmAndTwoWindows() throws {
        let one = try SB209.film(scratch, "One.mp4", seconds: 4, subtitles: [.init("inside")]), two = try SB209.film(scratch, "Two.mp4", seconds: 6, subtitles: [.init("dedans")])
        let r = room { $0.preferredSubtitleLanguage = "en" }
        r.model.open(one, playlist: .explicit([one, two]), autoplay: true)
        var story: [String] = [], mixed = 0
        r.wait(12) {
            let inTwo = r.model.url == two, lines = r.model.activeCues.compactMap(\.text), text = lines.joined(separator: "|") + (SB209.systemLines(r.model).isEmpty ? "" : " +system")
            if lines.count > 1 || !lines.isEmpty && !SB209.systemLines(r.model).isEmpty || lines.contains(where: { $0.hasPrefix(inTwo ? "inside" : "dedans") }) { mixed += 1 }
            let now = (inTwo ? "2: " : "1: ") + text
            if story.last != now { story.append(now) }
            return inTwo && (r.model.engine?.currentTime ?? 0) > 2.5
        }
        say("NEXT \(story)"); XCTAssertEqual(mixed, 0); XCTAssertTrue(story.contains("2: dedans 1"), "\(story)")
        leave(r)
        let a = room { $0.preferredSubtitleLanguage = "en" }, b = room { $0.preferredSubtitleLanguage = "en" }
        XCTAssertTrue(a.open(two)); XCTAssertTrue(b.open(two))
        a.model.seek(to: 1.4); b.model.seek(to: 3.4)
        a.wait(2) { a.model.activeCues.first?.text == "dedans 1" && b.model.activeCues.first?.text == "dedans 3" }
        XCTAssertEqual([a, b].map { $0.model.activeCues.map { $0.text ?? "" } }, [["dedans 1"], ["dedans 3"]])
        leave(a); b.model.seek(to: 4.4)
        b.wait(2) { b.model.activeCues.first?.text == "dedans 4" }
        XCTAssertEqual(b.model.activeCues.map(\.text), ["dedans 4"], "the other window closed"); leave(b)
        for _ in 0..<5 { let c = room { $0.preferredSubtitleLanguage = "en" }; c.model.open(two, playlist: .explicit([two]), autoplay: true); c.wait(3) { c.model.status == .ready }; leave(c) }
        room().wait(1); XCTAssertEqual(opened(two), 0, "a window closed while it reads leaves the film alone")
    }

}
