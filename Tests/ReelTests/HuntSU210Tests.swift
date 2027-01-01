import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

/// Lane SU210: lines at the top where their author put them, right times in films cut without converting, more kinds of subtitle files, upright films, and
/// the same track after a change of engine.
@MainActor
final class HuntSU210Tests: XCTestCase {
    private var scratch = URL(fileURLWithPath: "/")
    override func setUpWithError() throws { scratch = try X5.scratch("su210") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func places(_ url: URL, stream: Int = 0) throws -> [String: SubtitlePlace] {
        Dictionary(try SubtitleFile.loadDetailed(url, stream: stream).cues.compactMap { c in c.text.map { ($0, c.place) } }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: 1. Places

    func testAnSRTSaysWhereItsLinesGo() throws {
        let tags = ["{\\an8}", "{\\an7}", "{\\an9}", "{\\a6}", "{\\a5}", "{\\a7}", "{\\an5}", "{\\an4}", "{\\a10}", "{\\an2}", ""]
        let url = try file("a.srt", SB209.srt(tags.enumerated().map { (Double($0.offset), Double($0.offset) + 0.9, $0.element + "line \($0.offset)") }))
        let found = try places(url)
        XCTAssertEqual((0..<tags.count).map { found["line \($0)"] }, [.top, .top, .top, .top, .top, .top, .middle, .middle, .middle, .bottom, .bottom])
    }

    func testAnASSSaysItByStyleAndByTagAndAPlacedLineStaysAsItWas() throws {
        for (header, top, middle) in [("[V4+ Styles]", "8", "5"), ("[V4 Styles]", "6", "10")] {
            let url = try file("b.\(header == "[V4 Styles]" ? "ssa" : "ass")", """
            [Script Info]
            ScriptType: v4.00+

            \(header)
            Format: Name, Fontname, Fontsize, Alignment
            Style: Default,Arial,20,2
            Style: Sign,Arial,20,\(top)
            Style: Mid,Arial,20,\(middle)

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,ordinary, with \\Nrows
            Dialogue: 0,0:00:03.00,0:00:04.00,Sign,,0,0,0,,by style
            Dialogue: 0,0:00:05.00,0:00:06.00,Mid,,0,0,0,,in the middle
            Dialogue: 0,0:00:07.00,0:00:08.00,Default,,0,0,0,,{\\an8}by tag
            Dialogue: 0,0:00:09.00,0:00:10.00,Sign,,0,0,0,,{\\an2}tag over style
            Dialogue: 0,0:00:11.00,0:00:12.00,Sign,,0,0,0,,{\\pos(10,10)}placed
            Dialogue: 0,0:00:13.00,0:00:14.00,Default,,0,0,0,,{\\alpha&H40&}faded

            """)
            let found = try places(url)
            XCTAssertEqual(found["ordinary, with \nrows"], .bottom, header)
            XCTAssertEqual(found["by style"], .top, header)
            XCTAssertEqual(found["in the middle"], .middle, header)
            XCTAssertEqual(found["by tag"], .top, header)
            XCTAssertEqual(found["tag over style"], .bottom, header)
            XCTAssertEqual(found["placed"], .bottom, header)
            XCTAssertEqual(found["faded"], .bottom, header)
        }
    }

    func testAWebVTTLineNearTheTop() throws {
        let settings = ["line:0", "line:10%", "line:30%,start position:20%", "line:31%", "line:90%", "line:-1", "align:start", ""]
        let body = settings.enumerated().map { "00:00:0\($0.offset).000 --> 00:00:0\($0.offset).900 \($0.element)\nline \($0.offset)\n" }.joined(separator: "\n")
        let found = try places(file("c.vtt", "WEBVTT\n\n" + body))
        XCTAssertEqual((0..<settings.count).map { found["line \($0)"] }, [.top, .top, .top, .bottom, .bottom, .bottom, .bottom, .bottom])
    }

    func testTheSameWordsAtTheSameTimeAtBothEnds() throws {
        let found = try SubtitleFile.load(file("d.srt", "1\n00:00:01,000 --> 00:00:02,000\nYes.\n\n2\n00:00:01,000 --> 00:00:02,000\n{\\an8}Yes.\n"))
        XCTAssertEqual(found.map(\.place), [.bottom, .top])
    }

    private func drawn(_ overlay: SubtitleOverlay, _ size: CGSize) throws -> [CGRect] {
        let view = NSHostingView(rootView: overlay.frame(width: size.width, height: size.height).background(Color.black))
        view.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        // The bands of rows that hold letters (white or yellow).
        var bands: [CGRect] = [], last = -10
        let data = try XCTUnwrap(rep.bitmapData), n = rep.samplesPerPixel, k = size.width / CGFloat(rep.pixelsWide)
        for y in 0..<rep.pixelsHigh {
            var x0 = Int.max, x1 = -1
            for x in 0..<rep.pixelsWide { let p = data + y * rep.bytesPerRow + x * n; if p[0] > 200, p[1] > 180 { x0 = min(x0, x); x1 = max(x1, x) } }
            guard x1 >= 0 else { continue }
            let row = CGRect(x: CGFloat(x0) * k, y: CGFloat(y) * k, width: CGFloat(x1 - x0 + 1) * k, height: k)
            if y > last + Int(6 / k) { bands.append(row) } else { bands[bands.count - 1] = bands[bands.count - 1].union(row) }
            last = y
        }
        return bands
    }

    private func line(_ text: String, _ place: SubtitlePlace = .bottom) -> SubtitleCue {
        var cue = SubtitleCue(start: 0, end: 9, text: text)
        cue.place = place
        return cue
    }

    func testEachLineInItsPlaceAndTheOrdinaryOneWhereItAlwaysWas() throws {
        let size = CGSize(width: 960, height: 540), full = CGRect(origin: .zero, size: size)
        var style = SubtitleStyle()
        for margin in [0.08, 0.3] {
            style.bottomMargin = margin
            let alone = try drawn(SubtitleOverlay(cues: [line("at the bottom")], videoRect: full, scale: 1, bottomInset: 100, style: style), size)
            let upper = try drawn(SubtitleOverlay(cues: [line("at the top", .top)], videoRect: full, scale: 1, bottomInset: 100, style: style), size)
            let all = try drawn(SubtitleOverlay(cues: [line("at the top", .top), line("at the bottom"), line("in the middle", .middle)], videoRect: full, scale: 1, bottomInset: 100, style: style), size)
            XCTAssertEqual(all.count, 3, "\(all)")
            XCTAssertEqual(all.last, alone.first)
            XCTAssertEqual(all.first, upper.first)
            // Below the title of the window, wherever the person has put the ordinary lines.
            XCTAssertGreaterThan(all.first?.minY ?? 0, 44)
            XCTAssertLessThan(all.first?.maxY ?? 999, 90)
            // (The ordinary lines set high push the middle one up.)
            if margin < 0.1 { XCTAssertEqual(all.count > 1 ? all[1].midY : 0, 270, accuracy: 6) } else { XCTAssertLessThan(all.count > 1 ? all[1].maxY : 999, alone.first?.minY ?? 0) }
        }
    }

    func testALineAtTheTopStandsUnderTheSecondTrack() throws {
        let size = CGSize(width: 960, height: 540), full = CGRect(origin: .zero, size: size)
        let placement = SecondSubtitleLayout.topLines(videoRect: full)
        let second = try drawn(SubtitleOverlay(cues: [], videoRect: full, scale: 1, secondaryCues: [line("the second track")], secondaryPlacement: placement, secondaryFontSize: 24), size)
        let both = try drawn(SubtitleOverlay(cues: [line("a line at the top", .top)], videoRect: full, scale: 1, secondaryCues: [line("the second track")], secondaryPlacement: placement, secondaryFontSize: 24), size)
        XCTAssertEqual(both.count, 2, "\(both)")
        XCTAssertEqual(both.first, second.first)
        XCTAssertGreaterThan(both.last?.minY ?? 0, (second.first?.maxY ?? 999) + 4)
    }

    func testInASmallWindowTheTwoEndsDoNotCoverEachOther() {
        let tops = PlacedLinesLayout.tops(viewHeight: 200, heights: [40, 0, 40], topPadding: 44, middle: 100, bottomPadding: 100, minTop: 4)
        XCTAssertEqual(tops[2], 60)
        XCTAssertLessThanOrEqual(tops[0] + 40, tops[2] - PlacedLinesLayout.gap)
        // So low that the control bar alone would lift the ordinary lines to the very top.
        let low = PlacedLinesLayout.tops(viewHeight: 148, heights: [24, 0, 24], topPadding: 44, middle: 74, bottomPadding: 130, minTop: 4)
        XCTAssertEqual(low[0], 4)
        XCTAssertEqual(low[2], 32)
    }

    func testAnSRTBesideAFilmInThePlayersWindow() throws {
        let film = try SB209.film(scratch, "a.mp4", seconds: 6, size: "960x540")
        _ = try file("a.srt", "1\n00:00:00,000 --> 00:00:05,000\n{\\an8}A name is written below\n\n2\n00:00:00,000 --> 00:00:05,000\nand somebody speaks\n")
        let room = SB209.Room()
        defer { room.end() }
        XCTAssertTrue(room.open(film))
        room.model.seek(to: 2)
        XCTAssertTrue(room.wait(8) { room.model.activeCues.count == 2 })
        XCTAssertEqual(Set(room.model.activeCues.map(\.place)), [.top, .bottom])
        room.wait(0.6)
        let letters = try XCTUnwrap(room.drawn())
        let white: (Int, Int, Int, Int) -> Bool = { r, g, b, a in r > 200 && g > 200 && b > 200 && a > 200 }
        let all = try XCTUnwrap(letters.area(where: white))
        XCTAssertLessThan(all.minY, letters.points.height * 0.3, "\(all)")
        XCTAssertGreaterThan(all.maxY, letters.points.height * 0.6, "\(all)")
    }

    func testALineAtTheTopIsBurnedInAtTheTop() throws {
        func rows(_ cues: [SubtitleCue], margin: Double = 0.08) throws -> (Int, Int) {
            var style = ConvertSubtitleStyle()
            style.bottomMargin = margin
            let image = try XCTUnwrap(SubtitleBurner(cues: cues, style: style, startOffset: 0).overlay(at: 1, size: CGSize(width: 640, height: 360)))
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(CIContext().createCGImage(image, from: image.extent)))
            let inked = (0..<rep.pixelsHigh).filter { y in (0..<rep.pixelsWide).contains { (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.2 } }
            return (try XCTUnwrap(inked.first), try XCTUnwrap(inked.last))
        }
        let top = try rows([line("up here", .top)]), high = try rows([line("up here", .top)], margin: 0.4)
        XCTAssertLessThan(top.1, 90)
        XCTAssertEqual(top.0, high.0)
        let middle = try rows([line("here", .middle)])
        XCTAssertEqual(Double(middle.0 + middle.1) / 2, 180, accuracy: 6)
        let both = try rows([line("up here", .top), line("down here")])
        XCTAssertEqual(both.0, top.0)
        XCTAssertEqual(both.1, try rows([line("down here")]).1)
    }

    // MARK: 2. Films cut without converting

    private final class Listener: NSObject, AVPlayerItemLegibleOutputPushDelegate, @unchecked Sendable {
        var heard: [(time: Double, text: String)] = []
        func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
            heard.append((itemTime.seconds, strings.map(\.string).joined(separator: "|")))
        }
    }

    /// What the system player shows, and when, by an AVPlayer of its own.
    private func systemWords(_ film: URL) async throws -> [(time: Double, text: String)] {
        let asset = AVURLAsset(url: film), item = AVPlayerItem(asset: asset), player = AVPlayer(playerItem: item), listener = Listener()
        player.isMuted = true
        let output = AVPlayerItemLegibleOutput()
        output.setDelegate(listener, queue: .main)
        output.suppressesPlayerRendering = true
        item.add(output)
        let group = try await asset.loadMediaSelectionGroup(for: .legible)
        let end = Date().addingTimeInterval(30)
        while item.status != .readyToPlay, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        if let group { item.select(group.options.first, in: group) }
        player.rate = 2
        let length = item.duration.seconds
        while player.currentTime().seconds < length - 0.05, player.rate > 0, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        player.pause()
        player.replaceCurrentItem(with: nil)
        return listener.heard
    }

    func testReelReadsTheTimesTheSystemPlayerShows() async throws {
        let plain = try SB209.film(scratch, "plain.mp4", seconds: 12, subtitles: [.init("inside")])
        var films: [(String, URL)] = [("plain", plain)]
        func made(_ what: String, _ args: [String]) throws {
            let url = scratch.appendingPathComponent("t-\(films.count).mp4")
            try X5.ffmpeg(args + ["-y", url.path]); films.append((what, url))
        }
        try made("everything 3 s later", ["-i", plain.path, "-map", "0", "-c", "copy", "-output_ts_offset", "3"])
        try made("picture 0.5 s later", ["-itsoffset", "0.5", "-i", plain.path, "-i", plain.path, "-map", "0:v", "-map", "1:a", "-map", "1:s", "-c", "copy"])
        try made("sound 0.5 s later", ["-itsoffset", "0.5", "-i", plain.path, "-i", plain.path, "-map", "1:v", "-map", "0:a", "-map", "1:s", "-c", "copy"])
        try made("cut out, copied", ["-ss", "2.35", "-i", plain.path, "-map", "0", "-c", "copy"])
        try made("fragments", ["-i", plain.path, "-map", "0", "-c", "copy", "-movflags", "frag_keyframe+empty_moov+default_base_moof"])
        try made("fragments from 30 s", ["-i", plain.path, "-map", "0", "-c", "copy", "-output_ts_offset", "30", "-movflags", "frag_keyframe+empty_moov+default_base_moof"])
        try made("B pictures, no edit list", ["-i", plain.path, "-map", "0", "-c:v", "libx264", "-bf", "3", "-g", "50", "-c:a", "copy", "-c:s", "copy", "-use_editlist", "0"])
        let late = try file("late.srt", SB209.srt([(4.4, 5.9, "inside 0"), (6.4, 7.9, "inside 1"), (8.4, 9.9, "inside 2")]))
        try made("first line at 4.4 s", ["-i", plain.path, "-i", late.path, "-map", "0:v", "-map", "0:a", "-map", "1:s", "-c", "copy", "-c:s", "mov_text", "-metadata:s:s:0", "language=eng"])
        try made("first line at 4.4 s, cut at 2 s", ["-ss", "2", "-i", films.last!.1.path, "-map", "0", "-c", "copy"])
        for (what, film) in films {
            let words = try await systemWords(film)
            let info = try Demuxer(url: film)
            let stream = try XCTUnwrap(info.info.subtitleStreams.first).index
            // As the second track, the transcript and translation read it in a window of the system player.
            let read = try SubtitleFile.$systemClock.withValue(true) { try SubtitleFile.loadEmbedded(of: film, streamIndex: stream) }
            let engine = NativeEngine(url: film, info: info.info); engine.load()
            let end = Date().addingTimeInterval(8)
            while !engine.tracksAreKnown || engine.item?.status != .readyToPlay, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
            engine.selectSubtitleTrack(engine.subtitleTracks.first?.id); try await Task.sleep(for: .milliseconds(1500))
            let own = engine.embeddedSubtitles?.all
            engine.shutdown()
            for (who, cues) in [("read", read), ("drawn", own ?? [])] {
                var off: [Double] = [], seen = Set<String>()
                for w in words where !w.text.isEmpty { guard seen.insert(w.text).inserted, let cue = cues.first(where: { $0.text == w.text }) else { continue }; off.append(cue.start - w.time) }
                // (The first line after the start is given at the place where the player began.)
                let later = off.dropFirst()
                print(String(format: "SU210 TIMES %@, %@: %d by the system, %d matched, off %.4f to %.4f s; first %.3f / %.3f, clock %.3f", what, who, seen.count, off.count,
                             later.min() ?? .nan, later.max() ?? .nan, words.first { !$0.text.isEmpty }?.time ?? -1, cues.first?.start ?? -1, info.startOffsetSeconds))
                XCTAssertGreaterThanOrEqual(off.count, 2, "\(what) \(who)")
                XCTAssertLessThan(later.map(abs).max() ?? 9, 0.02, "\(what) \(who)")
            }
        }
    }

    func testAnEditListPlacesLines() {
        let edits = MovieEdits(parts: [.init(at: 0, length: 2, from: nil), .init(at: 2, length: 10, from: 4)])
        XCTAssertFalse(edits.isPlain)
        XCTAssertNil(edits.placed(start: 1, end: 3))
        XCTAssertEqual(edits.placed(start: 3, end: 5)?.start, 2)
        XCTAssertEqual(edits.placed(start: 3, end: 5)?.end, 3)
        XCTAssertEqual(edits.placed(start: 6, end: 7)?.start, 4)
        XCTAssertNil(edits.placed(start: 20, end: 21))
        XCTAssertTrue(MovieEdits(parts: []).isPlain)
        XCTAssertTrue(MovieEdits(parts: [.init(at: 0, length: 5, from: 0)]).isPlain)
        XCTAssertNil(MovieEdits.read(movie: [0, 0, 0, 3, 1, 2], trackID: 1))
    }

    // MARK: 3. Files

    func testAnSRTWithTextBeforeItsFirstNumberOrWithoutNumbers() throws {
        let head = "Subtitles made by somebody\n\n1\n00:00:01,000 --> 00:00:02,000\nfirst <3\n\n2\n00:00:03,000 --> 00:00:04,000\n{\\an8}second\n"
        let bare = "00:00:01,000 --> 00:00:02,000\nfirst <3\n\n00:00:03,000 --> 00:00:04,000\n{\\an8}second\n"
        let tight = "00:00:01,000 --> 00:00:02,000\nfirst <3\n2\n00:00:03,000 --> 00:00:04,000\n{\\an8}second"
        for (name, text) in [("head.srt", head), ("bare.srt", bare), ("tight.srt", tight), ("mark.srt", "\u{FEFF}" + bare)] {
            let cues = try SubtitleFile.load(file(name, text))
            XCTAssertEqual(cues.map(\.text), ["first <3", "second"], name)
            XCTAssertEqual(cues.map(\.start), [1, 3], name)
            XCTAssertEqual(cues.map(\.place), [.bottom, .top], name)
        }
        XCTAssertNil(SubtitleRepairs.subRip(SB209.srt([(1, 2, "as usual")])))
        XCTAssertNil(SubtitleRepairs.subRip("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nx\n"))
    }

    func testMPL2InASubAndInAText() throws {
        let text = "[10][20]first row|second row\n[30][]/leaning\n[50][60]a < b\n"
        for name in ["m.sub", "m.txt"] {
            let cues = try SubtitleFile.load(file(name, text))
            XCTAssertEqual(cues.map(\.text), ["first row\nsecond row", "leaning", "a < b"], name)
            XCTAssertEqual(cues.map(\.start), [1, 3, 5], name)
            XCTAssertEqual(cues.map(\.end), [2, 5, 6], name)
        }
        let film = scratch.appendingPathComponent("Film.mp4")
        _ = try file("Film.txt", text)
        _ = try file("Film.en.txt", "Notes about this film.\n")
        XCTAssertEqual(SubtitleFile.siblings(of: film).map(\.lastPathComponent), ["Film.txt"])
        XCTAssertTrue(MediaTypes.isSubtitle(scratch.appendingPathComponent("Film.txt")))
        XCTAssertFalse(MediaTypes.isSubtitle(scratch.appendingPathComponent("Film.en.txt")))
        // MicroDVD in a .sub as before.
        XCTAssertEqual(try SubtitleFile.load(file("d.sub", "{25}{50}frames\n{60}{80}more\n{90}{99}last\n")).map(\.text), ["frames", "more", "last"])
    }

    private let sami = """
    <SAMI>
    <HEAD>
    <STYLE TYPE="text/css">
    <!--
    P { margin-left: 8pt; }
    .KRCC { Name: Korean; lang: ko-KR; SAMIType: CC; }
    .ENCC { Name: English; lang: en-US; SAMIType: CC; }
    -->
    </STYLE>
    </HEAD>
    <BODY>
    <SYNC Start=1000><P Class=KRCC>hana
    <SYNC Start=1000><P Class=ENCC>one
    <SYNC Start=2500><P Class=KRCC>&nbsp;
    <SYNC Start=3000><P Class=ENCC>&nbsp;
    <SYNC Start=4000><P Class=KRCC>dul<P Class=ENCC>two
    <SYNC Start=5000><P Class=KRCC>&nbsp;<P Class=ENCC>&nbsp;
    </BODY>
    </SAMI>
    """

    func testASamiFileOfTwoLanguagesShowsOneAndOffersTheOther() throws {
        let url = try file("Film.smi", sami)
        let files = SubtitleSidecars.discover(for: scratch.appendingPathComponent("Film.mp4"))
        XCTAssertEqual(files.map(\.language), ["ko", "en"])
        XCTAssertEqual(files.map(\.title), ["Film.smi (Korean)", "Film.smi (English)"])
        XCTAssertEqual(files.map(\.stream), [0, 1])
        XCTAssertEqual(SubtitleSidecars.ordered(files, wanted: .init(series: nil, preferred: "en")).first?.stream, 1)
        XCTAssertEqual(SubtitleSidecars.ordered(files, wanted: .init(series: nil, preferred: "de")).first?.stream, 0)
        let korean = try SubtitleFile.loadDetailed(url, stream: 0).cues, english = try SubtitleFile.loadDetailed(url, stream: 1).cues
        XCTAssertEqual(korean.map(\.text), ["hana", "dul"])
        XCTAssertEqual(english.map(\.text), ["one", "two"])
        XCTAssertEqual(english.map(\.start), [1, 4])
        XCTAssertEqual(english.map(\.end), [3, 5])
    }

    func testAChosenSamiFileInTheWindow() throws {
        let film = try SB209.film(scratch, "a.mp4", seconds: 6)
        let other = scratch.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let url = other.appendingPathComponent("words.smi")
        try Data(sami.utf8).write(to: url)
        let room = SB209.Room { $0.preferredSubtitleLanguage = "en" }
        defer { room.end() }
        XCTAssertTrue(room.open(film))
        room.model.loadSubtitleFile(url)
        XCTAssertTrue(room.wait(8) { room.model.externalSubtitles.count == 2 && room.model.activeExternalSubtitleID?.hasSuffix("#stream=1") == true },
                      "\(room.model.externalSubtitles.map(\.name)) \(room.model.activeExternalSubtitleID ?? "none")")
    }

    // MARK: 4. Upright films

    func testTheLettersOfAnUprightFilmFollowItsWidth() {
        func size(_ rect: CGRect, film: CGRect? = nil) -> CGFloat { SubtitleOverlay(cues: [], videoRect: rect, pictureRect: film, scale: 1).fontSize }
        XCTAssertEqual(size(CGRect(x: 0, y: 0, width: 405, height: 720)), 405 * 0.045, accuracy: 0.001)
        XCTAssertEqual(size(CGRect(x: 0, y: 0, width: 960, height: 540)), 540 * 0.045, accuracy: 0.001)
        XCTAssertEqual(size(CGRect(x: 0, y: 0, width: 600, height: 600)), 27, accuracy: 0.001)
        // A wide film that fills a tall window is still a wide film.
        XCTAssertEqual(size(CGRect(x: 0, y: 0, width: 400, height: 540), film: CGRect(x: -280, y: 0, width: 960, height: 540)), 540 * 0.045, accuracy: 0.001)
    }

    func testTwoRowsStayTwoRowsOverAnUprightFilm() throws {
        let size = CGSize(width: 405, height: 720)
        let bands = try drawn(SubtitleOverlay(cues: [line("I did not think you would come\nso late in the evening")], videoRect: CGRect(origin: .zero, size: size), scale: 1), size)
        XCTAssertEqual(bands.count, 2, "\(bands)")
    }

    // MARK: 5. The same track after a change of engine

    func testTheChoiceByItsPlace() {
        let extended = [TrackCandidate(id: "s:2", title: "Signs & Songs · English · Timed Text", language: "en", place: 2),
                        TrackCandidate(id: "s:3", title: "Dialogue · English · Timed Text", language: "en", place: 3)]
        XCTAssertEqual(TrackMatching.match(TrackChoice(kind: .track, id: "l:2", language: "en", title: "English", place: 3), in: extended)?.id, "s:3")
        // Without the place, by name.
        XCTAssertEqual(TrackMatching.match(TrackChoice(kind: .track, id: "l:2", language: "en", title: "Dialogue · English"), in: extended)?.id, "s:3")
        // An old remembered choice, and two tracks that differ in their format alone.
        let two = [TrackCandidate(id: "s:2", title: "English · SRT", language: "en"), TrackCandidate(id: "s:3", title: "English · ASS", language: "en")]
        XCTAssertEqual(TrackMatching.match(TrackChoice(kind: .track, id: "s:9", language: "en", title: "English · ASS"), in: two)?.id, "s:3")
        XCTAssertNil(TrackMatching.match(TrackChoice(kind: .track, id: "s:9", language: "en", title: "English"), in: two))
    }

    func testAChosenTrackStaysWhenTheEngineChanges() throws {
        for titles in [["Signs & Songs", "Dialogue"], ["", ""]] {
            let film = try SB209.film(scratch, "two\(titles[0].count).mp4", seconds: 20,
                                      subtitles: [.init("first", "eng", titles[0]), .init("second", "eng", titles[1])])
            let room = SB209.Room()
            defer { room.end() }
            XCTAssertTrue(room.open(film))
            XCTAssertEqual(room.model.engineKind, .native)
            XCTAssertTrue(room.wait(8) { room.model.embeddedSubtitleTracks.count == 2 })
            room.model.selectSubtitleTrack(room.model.embeddedSubtitleTracks.last?.id)
            room.model.switchToExtendedEngineForPicture()
            XCTAssertTrue(room.wait(10) { room.model.engineKind == .extended })
            XCTAssertTrue(room.wait(10) { room.model.status == .ready && room.model.selectedEmbeddedSubtitleID != nil })
            room.wait(0.5)
            XCTAssertEqual(room.model.selectedEmbeddedSubtitleID, room.model.embeddedSubtitleTracks.last?.id, "\(titles) \(room.model.embeddedSubtitleTracks.map(\.title))")
        }
    }

    // MARK: After the check

    /// The system answers about the tracks a moment late: the lines of the track it chose by itself must not be read, and so never show.
    func testNothingShowsUnaskedWhenTheSystemAnswersLate() throws {
        let film = try SB209.film(scratch, "late.mp4", seconds: 8, subtitles: [.init("inside"), .init("dedans", "fra")])
        NativeEngine.answerHoldForTests = { try? await Task.sleep(for: .milliseconds(60)) }
        defer { NativeEngine.answerHoldForTests = nil }
        var shown = 0
        for round in 0..<6 {
            let room = SB209.Room(size: CGSize(width: 640, height: 360))
            defer { room.end() }
            // (Watched from the first moment: the line would be there before the film is ready.)
            room.model.open(film, playlist: .explicit([film]), autoplay: round % 2 == 0)
            if room.wait(2.5, until: { !room.model.activeCues.isEmpty || !SB209.systemLines(room.model).isEmpty }) { shown += 1 }
            XCTAssertEqual(room.model.status, .ready)
        }
        XCTAssertEqual(shown, 0)
    }

    /// A wide film filling a tall window has letters of the height of the picture. The Skip pill above them must keep clear of those, not of smaller ones.
    func testTheSkipPillKeepsClearOfTheLettersOfAFilledFilm() throws {
        let plain = try SB209.film(scratch, "plain.mp4", seconds: 60, size: "640x360")
        let chapters = try file("ch.txt", ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=20000\ntitle=Intro\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=20000\nEND=60000\ntitle=The Film\n")
        let film = scratch.appendingPathComponent("fill.mp4")
        try X5.ffmpeg(["-i", plain.path, "-i", chapters.path, "-map", "0", "-map_chapters", "1", "-c", "copy", "-y", film.path])
        _ = try file("fill.srt", "1\n00:00:00,000 --> 00:00:12,000\nThe name of this street\nis written below here\n")
        let old = Preferences.shared.subtitleTextColor
        Preferences.shared.subtitleTextColor = .green
        defer { Preferences.shared.subtitleTextColor = old }
        // (Glass is not in a drawn picture; the solid surfaces of Reduce Transparency are.)
        let forced = ReelA11y.forced
        ReelA11y.forced.reduceTransparency = true
        defer { ReelA11y.forced = forced }
        let room = SB209.Room(size: CGSize(width: 480, height: 800))
        defer { room.end() }
        XCTAssertTrue(room.open(film))
        room.model.seek(to: 2)
        XCTAssertTrue(room.wait(8) { room.model.activeCues.count == 1 && room.model.skipPill != nil })
        room.model.setFramingMode(.fill)
        // (Playing with the bar away: the pill comes down to where the letters are.)
        room.model.togglePlayPause()
        XCTAssertTrue(room.wait(8) { room.model.isPlaying })
        room.model.controlsVisible = false
        room.resize(CGSize(width: 480, height: 800))
        // (The resize brings the bar back.)
        room.model.controlsVisible = false
        _ = room.wait(1)
        XCTAssertFalse(room.model.controlsVisible)
        let with = try XCTUnwrap(room.drawn())
        let text = try XCTUnwrap(with.area { r, g, b, a in g > 200 && r < 180 && b < 180 && a > 200 })
        with.save("su210-filled-pill")
        // The same window without the line: what is drawn where the letters stood belongs to the pill.
        room.model.seek(to: 13)
        XCTAssertTrue(room.wait(8) { room.model.activeCues.isEmpty })
        XCTAssertNotNil(room.model.skipPill)
        room.model.controlsVisible = false
        _ = room.wait(1)
        XCTAssertFalse(room.model.controlsVisible)
        let without = try XCTUnwrap(room.drawn())
        without.save("su210-filled-pill-bare")
        let k = CGFloat(without.rep.pixelsWide) / without.points.width
        var lit = 0
        for y in Int(text.minY * k)..<Int(text.maxY * k) { for x in Int(text.minX * k)..<Int(text.maxX * k) {
            if let c = without.rep.colorAt(x: x, y: y), c.alphaComponent > 0.5, max(c.redComponent, c.greenComponent, c.blueComponent) > 0.06 { lit += 1 }
        } }
        print("SU210 filled: letters \(SB209.text(text)), lit pixels of the pill there: \(lit)")
        XCTAssertEqual(lit, 0, "the Skip pill lies on the subtitle")
    }
}
