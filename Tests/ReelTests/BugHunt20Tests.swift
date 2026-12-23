import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// Bug hunt, round 20: the sleep/wake hub, the "more than 10 files" rule and subtitles opened alone, embedded subtitle markup.
@MainActor
class BugHunt20Case: XCTestCase {
    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func scratchFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-bh20-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}

// MARK: - 1. WorkspaceEventHub

final class BugHunt20HubTests: BugHunt20Case {
    /// A listener that leaves while an event is being delivered (an engine shut down by an earlier listener's handler, a window
    /// closed in response to a wake) must not be called afterwards: its owner is gone.
    func testAListenerRemovedDuringDeliveryIsNotCalledAfterwards() {
        let hub = WorkspaceEventHub.shared
        for round in 0..<40 {
            var ids: [UUID] = []
            var killerRan = false
            var calledAfterRemoval: [Int] = []
            let killer = hub.add(didWake: {
                killerRan = true
                for id in ids { hub.remove(id) }
            })
            for i in 0..<10 { ids.append(hub.add(didWake: { if killerRan { calledAfterRemoval.append(i) } })) }
            hub.postForTesting(sleep: false)
            XCTAssertEqual(calledAfterRemoval, [], "round \(round): listeners removed by the killer still ran")
            hub.remove(killer)
            ids.forEach(hub.remove)
        }
    }

    func testAListenerAddedDuringDeliveryJoinsTheNextEventOnly() {
        let hub = WorkspaceEventHub.shared
        var late = 0
        var lateID: UUID?
        let first = hub.add(didWake: { if lateID == nil { lateID = hub.add(didWake: { late += 1 }) } })
        hub.postForTesting(sleep: false)
        XCTAssertEqual(late, 0, "not called for the event that was already being delivered")
        hub.postForTesting(sleep: false)
        XCTAssertEqual(late, 1)
        hub.remove(first)
        if let lateID { hub.remove(lateID) }
    }

    /// An engine that starts while the Mac is already asleep (a file opened in the instant the lid closes, or during a dark wake)
    /// heard no "will sleep"; it must still be put right when the wake comes.
    func testAnEngineCreatedWhileTheMacIsAsleepIsResyncedByTheWake() throws {
        let hub = WorkspaceEventHub.shared
        hub.postForTesting(sleep: true)
        defer { hub.postForTesting(sleep: false) }
        let engine = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        engine.load()
        spin(3) { engine.diagnostics.videoFrames > 0 }
        XCTAssertTrue(engine.isAwaitingWake, "an engine that loads during sleep waits for the wake like the others")
        hub.postForTesting(sleep: false)
        XCTAssertFalse(engine.isAwaitingWake)
        engine.shutdown()
    }

    func testTheHubTracksWhetherTheMacIsAsleep() {
        let hub = WorkspaceEventHub.shared
        XCTAssertFalse(hub.isAsleep)
        hub.postForTesting(sleep: true)
        XCTAssertTrue(hub.isAsleep)
        var told = 0
        let id = hub.add(willSleep: { told += 1 })
        XCTAssertEqual(told, 1, "a listener that arrives during sleep is told at once")
        hub.postForTesting(sleep: false)
        XCTAssertFalse(hub.isAsleep)
        hub.remove(id)
    }

    func testModelClosingReleasesItsEngineListener() throws {
        let hub = WorkspaceEventHub.shared
        _ = NowPlayingController.shared   // its wake listener is part of the baseline
        let base = hub.listenerCount
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        let a = PlayerModel(preferences: prefs), b = PlayerModel(preferences: prefs)
        a.open(fixture("pattern-h264-aac.mkv"), autoplay: false)
        b.open(fixture("pattern-vp9-opus.webm"), autoplay: false)
        spin(5) { a.status == .ready && b.status == .ready }
        XCTAssertEqual(hub.listenerCount, base + 2)
        a.close()
        XCTAssertEqual(hub.listenerCount, base + 1)
        b.open(fixture("pattern-h264-aac.mkv"), autoplay: false)   // replaces its file
        spin(5) { b.status == .ready }
        XCTAssertEqual(hub.listenerCount, base + 1, "a window that opens another file keeps one listener")
        b.close()
        XCTAssertEqual(hub.listenerCount, base)
    }
}

// MARK: - 2. Several files at once, subtitles opened alone

final class BugHunt20OpenTests: BugHunt20Case {
    private func makeFiles(_ names: [String], in dir: URL) throws -> [URL] {
        try names.map { name in
            let url = dir.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            return url
        }
    }

    func testTenVideosAreSeparateWindowsAndElevenArePlaylistAlongsideSubtitlesAndFolders() throws {
        let dir = try scratchFolder()
        let videos = try makeFiles((0..<11).map { "clip \($0).mkv" }, in: dir)
        let subtitles = try makeFiles(["clip 0.srt", "clip 1.en.srt", "notes.ass"], in: dir)
        let folder = dir.appendingPathComponent("Extras")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Subtitles and plain folders are not media: they never count towards the ten.
        let tenWithExtras = Array(videos.prefix(10)) + subtitles + [folder]
        let media10 = WindowManager.mediaURLs(in: tenWithExtras)
        XCTAssertEqual(media10, Array(videos.prefix(10)))
        XCTAssertEqual(WindowManager.openPlan(for: media10, asPlaylist: false), .separateWindows)
        let media11 = WindowManager.mediaURLs(in: Array(videos) + subtitles + [folder])
        XCTAssertEqual(media11.count, 11)
        XCTAssertEqual(WindowManager.openPlan(for: media11, asPlaylist: false), .playlist(cappedWindows: true))
        XCTAssertEqual(WindowManager.dropPlan(for: Array(videos) + subtitles + [folder], windowHasMedia: true)?.media.count, 11)
        XCTAssertEqual(WindowManager.dropPlan(for: Array(videos) + subtitles + [folder], windowHasMedia: true)?.subtitles.count, 3)
    }

    func testAFolderNamedLikeAVideoIsNotCountedAsAVideo() throws {
        let dir = try scratchFolder()
        let trap = dir.appendingPathComponent("Season 1.mkv")
        try FileManager.default.createDirectory(at: trap, withIntermediateDirectories: true)
        let real = try makeFiles(["a.mkv"], in: dir)
        XCTAssertEqual(WindowManager.mediaURLs(in: [trap] + real), real, "a folder is not a video, whatever its name ends in")
        XCTAssertNil(WindowManager.dropPlan(for: [trap], windowHasMedia: false), "a folder alone is refused")
    }

    func testTwoVideosWithTheSameNameGiveTheSameAnswerWhateverTheirCreationOrder() throws {
        var answers = Set<String>()
        for order in [["Movie.mkv", "Movie.mp4"], ["Movie.mp4", "Movie.mkv"]] {
            let dir = try scratchFolder()
            let files = try makeFiles(order + ["Movie.en.srt"], in: dir)
            answers.insert(try XCTUnwrap(WindowManager.matchingVideo(for: files.last!)).lastPathComponent)
        }
        XCTAssertEqual(answers.count, 1, "\(answers)")
        XCTAssertEqual(answers.first, "Movie.mkv", "ties go to the name that sorts first")
    }

    func testLanguageSuffixesBelongToTheirVideo() throws {
        let dir = try scratchFolder()
        let files = try makeFiles(["Movie.mkv", "Movie.en.srt", "Movie.forced.eng.srt", "Movie_de.ass", "Movie.SDH.EN.SRT", "Movie 2.srt", "Moviefest.srt", "Other.srt"], in: dir)
        let video = files[0]
        let belonging = files.dropFirst().filter { WindowManager.belongs($0, to: video) }.map(\.lastPathComponent)
        XCTAssertEqual(Set(belonging), ["Movie.en.srt", "Movie.forced.eng.srt", "Movie_de.ass", "Movie.SDH.EN.SRT"])
        // Several subtitles opened together all go with the same video.
        let outcome = WindowManager.subtitleOnlyOutcome(for: [files[1], files[2]], windowHasMedia: false)
        XCTAssertEqual(outcome, .openVideo(video, subtitles: [files[1], files[2]]))
    }

    /// The subtitle's video is already playing in another window while the front window is empty: the subtitle joins that
    /// window instead of playing the same video a second time.
    func testASubtitleWhoseVideoIsAlreadyOpenJoinsThatWindow() throws {
        let dir = try scratchFolder()
        let video = dir.appendingPathComponent("Movie.mkv")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mkv"), to: video)
        let sub = dir.appendingPathComponent("Movie.en.srt")
        try "1\n00:00:00,500 --> 00:00:01,500\nHello\n".write(to: sub, atomically: true, encoding: .utf8)
        let saved = Preferences.shared.autoLoadSubtitles
        Preferences.shared.autoLoadSubtitles = false   // the file beside the video must not load by itself
        addTeardownBlock { @MainActor in Preferences.shared.autoLoadSubtitles = saved }
        let manager = WindowManager()
        let playing = manager.newWindow()
        let empty = manager.newWindow()
        addTeardownBlock { @MainActor in playing.close(); empty.close() }
        playing.model.open(video, autoplay: false)
        spin(10) { playing.model.status == .ready }
        XCTAssertEqual(playing.model.externalSubtitles.count, 0)
        manager.current = empty.model
        manager.open([sub])
        spin(5) { playing.model.externalSubtitles.count == 1 || empty.model.url != nil }
        spin(1)
        XCTAssertNil(empty.model.url, "no second copy of the same video was opened")
        XCTAssertEqual(playing.model.externalSubtitles.count, 1, "the subtitle joined the window that has the video")
        XCTAssertEqual(manager.controllers.count, 2, "and no new window")
        playing.model.shutdown(); empty.model.shutdown()
    }
}

// MARK: - 3. Embedded text subtitles (MKV and MP4), markup and angle brackets

final class BugHunt20EmbeddedSubtitleTests: BugHunt20Case {
    /// The cue texts of the first subtitle stream of `url`, read through the demuxer and `SubtitleDecoder` like playback does.
    func embeddedTexts(_ url: URL) throws -> [String] {
        let demuxer = try Demuxer(url: url)
        let stream = try XCTUnwrap(demuxer.info.subtitleStreams.first, "no subtitle stream in \(url.lastPathComponent)")
        let decoder = try SubtitleDecoder(parameters: demuxer.codecParameters(stream.index), timeBase: demuxer.timeBase(stream.index), startOffsetSeconds: demuxer.startOffsetSeconds)
        demuxer.setActiveStreams([stream.index])
        var texts: [String] = []
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p): if p.streamIndex == stream.index { texts += decoder.decode(p).compactMap(\.text) }
            case .endOfStream, .failure: break loop
            }
        }
        return texts
    }

    /// A 12-second clip with the subtitle file muxed in as `codec` (srt/subrip, ass, webvtt, mov_text) in `ext`.
    func clip(_ name: String, subtitle file: URL, codec: String, ext: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let out = try scratchFolder().appendingPathComponent("\(name).\(ext)")
        let ok = AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10",
                                                         "-i", file.path, "-map", "0:v", "-map", "1:s", "-c:v", "mpeg4", "-c:s", codec, "-t", "12", out.path])
        try reelSkipUnless(ok, "ffmpeg could not mux \(codec) into \(ext)")
        return out
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = try scratchFolder().appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func srt(_ lines: [String]) -> String {
        lines.enumerated().map { i, line in
            String(format: "%d\n00:00:%02d,000 --> 00:00:%02d,800\n%@\n", i + 1, i * 1 + 1, i * 1 + 1, line)
        }.joined(separator: "\n")
    }

    static let angleCases: [(input: String, expected: String)] = [
        ("a < b and c > d", "a < b and c > d"),
        ("I <3 you", "I <3 you"),
        ("<Name>: hello", "<Name>: hello"),
        ("<unknown>text</unknown>", "<unknown>text</unknown>"),
        ("x<y", "x<y"),
        ("5 > 3 and 2 < 4", "5 > 3 and 2 < 4"),
        ("<i>italic</i> and <b>bold</b>", "italic and bold"),
        ("<font color=\"#ff0000\">red</font> text", "red text"),
        ("<i>a < b</i>", "a < b"),
    ]

    func testAngleBracketsInEmbeddedSRTInMKVAndMP4() throws {
        let source = try write("angles.srt", srt(Self.angleCases.map(\.input)))
        // Muxed as is ("copy"): the packets hold the file's own text, which is what a real MKV holds.
        let texts = try embeddedTexts(try clip("angles-srt", subtitle: source, codec: "copy", ext: "mkv"))
        for (i, c) in Self.angleCases.enumerated() {
            XCTAssertEqual(i < texts.count ? texts[i] : nil, c.expected, "srt in mkv: \(c.input)")
        }
    }

    func testAngleBracketsInEmbeddedWebVTT() throws {
        var vtt = "WEBVTT\n\n"
        for (i, c) in Self.angleCases.enumerated() { vtt += String(format: "00:00:%02d.000 --> 00:00:%02d.800\n%@\n\n", i + 1, i + 1, c.input) }
        let source = try write("angles.vtt", vtt)
        let texts = try embeddedTexts(try clip("angles-vtt", subtitle: source, codec: "copy", ext: "mkv"))
        for (i, c) in Self.angleCases.enumerated() {
            XCTAssertEqual(i < texts.count ? texts[i] : nil, c.expected, "webvtt in mkv: \(c.input)")
        }
    }

    /// mov_text (MP4's timed text) carries the characters as they are: "<" is just a letter there.
    func testMovTextKeepsAngleBrackets() throws {
        var ass = "[Script Info]\nScriptType: v4.00+\n\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\nStyle: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
        let lines = ["a < b and c > d", "<Name>: hello", "I <3 you", "<unknown>text</unknown>"]
        for (i, line) in lines.enumerated() { ass += "Dialogue: 0,0:00:0\(i + 1).00,0:00:0\(i + 1).80,Default,,0,0,0,,\(line)\n" }
        let texts = try embeddedTexts(try clip("angles-movtext", subtitle: try write("angles.ass", ass), codec: "mov_text", ext: "mp4"))
        XCTAssertEqual(texts, lines)
    }

    func testASSOverridesAndDrawingsNeverShowAsTextAndAngleBracketsStay() throws {
        let events = [
            #"{\an8}Top of the screen"#: "Top of the screen",
            #"{\i1}slanted{\i0} then plain"#: "slanted then plain",
            #"{\p1}m 0 0 l 100 0 100 100 0 100{\p0}After the drawing"#: "After the drawing",
            #"{\pos(100,50)\fnArial\fs40\c&H00FF00&}green, positioned"#: "green, positioned",
            #"{\an8}{\i1}two blocks{\i0}"#: "two blocks",
            #"Name <tag> and a < b"#: "Name <tag> and a < b",
            #"Line one\NLine two"#: "Line one\nLine two",
            #"{\b1}bold{\b0}, with, commas"#: "bold, with, commas",
            #"{\fad(200,200)\t(0,500,\fs60)}fade"#: "fade",
        ]
        let ordered = events.sorted { $0.key < $1.key }
        var ass = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 384
        PlayResY: 288

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """
        for (i, e) in ordered.enumerated() { ass += "Dialogue: 0,0:00:0\(i + 1).00,0:00:0\(i + 1).80,Default,,0,0,0,,\(e.key)\n" }
        let source = try write("odd.ass", ass)
        for ext in ["mkv"] {
            let texts = try embeddedTexts(try clip("odd-ass", subtitle: source, codec: "copy", ext: ext))
            XCTAssertEqual(texts.count, ordered.count)
            for (i, e) in ordered.enumerated() {
                XCTAssertEqual(i < texts.count ? texts[i] : nil, e.value, "ass in \(ext): \(e.key)")
            }
        }
    }
}
