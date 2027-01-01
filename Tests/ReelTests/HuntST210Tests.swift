import AppKit
import XCTest
@testable import Reel

/// Hunt ST210: the sliders for every video against the ones a film has of its own.
@MainActor
final class HuntST210PictureTests: XCTestCase {
    private var scratch: URL!
    private var rooms: [SB209.Room] = []
    override func setUpWithError() throws { scratch = try X5.scratch("st210p"); ST210.firstStart() }
    override func tearDownWithError() throws {
        rooms.forEach { $0.end() }; rooms = []
        ST210.leaveSettings(); ST210.firstStart()
        try? FileManager.default.removeItem(at: scratch)
    }
    private func room(_ change: (Preferences) -> Void) -> SB209.Room { let r = SB209.Room(size: CGSize(width: 640, height: 360), change); rooms.append(r); return r }

    /// A film was made brighter. Later one set of sliders is used for every video, the film is opened, turned once and turned back, and the switch goes off again.
    func testAFilmGetsItsOwnSlidersBackAfterTheSwitchForEveryVideo() throws {
        let a = try SB209.film(scratch, "own.mkv", seconds: 4), b = try SB209.film(scratch, "other.mkv", seconds: 4)
        let r = room { $0.rememberTracks = true }, m = r.model
        XCTAssertTrue(r.open(a))
        var own = PictureAdjustments(); own.brightness = 0.3
        m.setPicture(own); m.rememberVideo()
        XCTAssertEqual(r.prefs.rememberedTracks(for: a)?.video?.picture.brightness, 0.3)
        XCTAssertTrue(r.open(b))
        r.prefs.pictureForEveryVideo = true
        var all = PictureAdjustments(); all.gamma = 1.4
        m.setPicture(all); m.rememberVideo()
        XCTAssertTrue(r.open(a))
        XCTAssertEqual(m.look.picture, all, "one set of sliders applies to every video")
        m.rotate(right: true); m.rememberVideo()
        m.rotate(right: false); m.rememberVideo()
        r.prefs.pictureForEveryVideo = false
        XCTAssertTrue(r.open(b)); XCTAssertTrue(r.open(a))
        XCTAssertEqual(m.look.picture.brightness, 0.3, "the film's own sliders are gone")
        XCTAssertEqual(m.look.picture.gamma, 1)
        XCTAssertTrue(r.open(b))
        XCTAssertTrue(m.look.picture.isNeutral, "the other film never had any")
    }

    /// Settings, Video, with only the start window there: the switch off and on again.
    func testTheSwitchOffAndOnAgainKeepsTheSlidersForEveryVideo() throws {
        let p = Preferences.shared, c = WindowManager.shared.newWindow()
        defer { c.window?.close() }
        p.pictureForEveryVideo = true
        var all = PictureAdjustments(); all.gamma = 1.4; all.saturation = 1.2
        p.everyVideoPicture = all
        _ = try ST210.pane(.video)
        p.pictureForEveryVideo = false; ST210.settle(0.3)
        XCTAssertEqual(p.everyVideoPicture, all)
        p.pictureForEveryVideo = true; ST210.settle(0.3)
        XCTAssertEqual(p.everyVideoPicture, all, "with nothing open there is nothing to take instead")
    }
}

/// Hunt ST210: what is kept, what it does in open windows, and what the report for a helper says.
@MainActor
final class HuntST210KeptTests: XCTestCase {
    private var scratch: URL!
    private var rooms: [SB209.Room] = []
    override func setUpWithError() throws { scratch = try X5.scratch("st210k"); ST210.firstStart() }
    override func tearDownWithError() throws {
        rooms.forEach { $0.end() }; rooms = []
        ST210.leaveSettings(); ST210.firstStart()
        try? FileManager.default.removeItem(at: scratch)
    }
    private func room(_ change: (Preferences) -> Void = { _ in }) -> SB209.Room { let r = SB209.Room(size: CGSize(width: 960, height: 540), change); rooms.append(r); return r }

    private static let switches: [(String, ReferenceWritableKeyPath<Preferences, Bool>)] = [
        ("resumePlayback", \.resumePlayback), ("showContinueWatching", \.showContinueWatching), ("skipIntros", \.skipIntrosAutomatically), ("skipCredits", \.skipCreditsAutomatically), ("autoAdvance", \.autoAdvance),
        ("queueNextEpisodes", \.queueNextEpisodes), ("rememberTracks", \.rememberTracks), ("carrySeriesChoices", \.carrySeriesChoices), ("carrySeriesSpeed", \.carrySeriesSpeed), ("carrySeriesTranslation", \.carrySeriesTranslation),
        ("discStartsAtMenu", \.discStartsAtMenu), ("rememberWindow", \.rememberWindow), ("openMultipleAsPlaylist", \.openMultipleAsPlaylist), ("pauseWhenMinimized", \.pauseWhenMinimized),
        ("pauseWhenScreenLocks", \.pauseWhenScreenLocks), ("showStatistics", \.showStatistics), ("gestureSeek", \.gestureSeek), ("gestureVolume", \.gestureVolume), ("gesturePinchZoom", \.gesturePinchZoom),
        ("gestureSmartMagnify", \.gestureSmartMagnify), ("gestureSwipePlaylist", \.gestureSwipePlaylist), ("downmixToStereo", \.downmixToStereo), ("nightMode", \.nightMode), ("dialogueBoost", \.dialogueBoost),
        ("pictureForEveryVideo", \.pictureForEveryVideo), ("hardwareDecoding", \.hardwareDecoding), ("systemDolbyVision", \.systemDolbyVision), ("autoLoadSubtitles", \.autoLoadSubtitles),
        ("forcedSubtitleRule", \.forcedSubtitleRule), ("captionOwnStyle", \.captionOwnStyle), ("captionsInStreams", \.captionsInStreams), ("floatOnTop", \.floatOnTop),
    ]

    /// Each switch: the value of a first start, eleven changes at once, and what the next start reads.
    func testEverySwitchIsKeptAfterElevenQuickChanges() {
        let onAtFirst: Set<String> = ["resumePlayback", "showContinueWatching", "autoAdvance", "queueNextEpisodes", "rememberTracks", "carrySeriesChoices", "rememberWindow", "openMultipleAsPlaylist", "gestureSeek",
                                      "gestureVolume", "gesturePinchZoom", "gestureSmartMagnify", "hardwareDecoding", "systemDolbyVision", "autoLoadSubtitles", "forcedSubtitleRule"]
        for (name, path) in Self.switches {
            let store = MemoryDefaults(), p = Preferences(defaults: store), first = p[keyPath: path]
            XCTAssertEqual(first, onAtFirst.contains(name), name)
            for _ in 0..<11 { p[keyPath: path].toggle() }
            XCTAssertEqual(Preferences(defaults: store)[keyPath: path], !first, name)
            for (other, at) in Self.switches where other != name { XCTAssertEqual(Preferences(defaults: store)[keyPath: at], onAtFirst.contains(other), "\(name) changed \(other)") }
        }
    }

    /// Help, Copy Diagnostic Report: "all at their defaults" only when that is so.
    func testTheReportNamesEveryChangedChoice() {
        let changes: [(String, (Preferences) -> Void)] = Self.switches.map { one in (one.0, { $0[keyPath: one.1].toggle() }) } + [
            ("the sliders for every video", { $0.everyVideoPicture.gamma = 1.4 }), ("subtitle position", { $0.subtitleBottomMargin = 0.3 }),
            ("equalizer", { $0.audio.choose(EqualizerPreset.allCases.first { !$0.curve.gains.allSatisfy { $0 == 0 } }!) }), ("stereo mode", { $0.audio.stereoMode = .mono }), ("normalize", { $0.audio.normalizeVolume = true }),
            ("target", { $0.audio.normalizeTarget = -23 }), ("pass-through", { $0.audio.passThrough = true }), ("output device", { $0.audio.outputDeviceUID = "some-device" }), ("karaoke", { $0.audio.effects.karaoke = KaraokeAmount.allCases.last! }),
            ("crossfade", { MusicPreferences(defaults: $0.defaults).crossfade = 4 }), ("gapless", { MusicPreferences(defaults: $0.defaults).gapless = false }), ("network cache", { NetworkSettings(defaults: $0.defaults).cacheMode = .long }),
            ("reconnect", { NetworkSettings(defaults: $0.defaults).reconnectAutomatically = false }), ("proxy", { NetworkSettings(defaults: $0.defaults).useSystemProxy = false }),
            ("recordings as", { ExportPreferences(defaults: $0.defaults).liveContainer = "ts" }), ("recording limit", { ExportPreferences(defaults: $0.defaults).recordStopMinutes = 30 }),
        ]
        XCTAssertEqual(DiagnosticReport.changedSettings(Preferences(defaults: MemoryDefaults())), [])
        var missing: [String] = []
        for (name, change) in changes {
            let p = Preferences(defaults: MemoryDefaults())
            change(p)
            if DiagnosticReport.changedSettings(p).isEmpty { missing.append(name) }
            XCTAssertFalse(DiagnosticReport.changedSettings(p).joined().contains("some-device"), "a device has a name")
        }
        ST210.say("REPORT: \(changes.count) choices, not in it: \(missing.count) \(missing)")
        XCTAssertEqual(missing, [], "the report says: all at their defaults")
    }

    /// Settings, Music, Shuffle plays whole albums, while a shuffled list plays: as Audio, Music, Shuffle Whole Albums does it.
    func testWholeAlbumsFromSettingsReachTheListThatPlays() throws {
        var songs: [URL] = []
        for album in 0..<4 { for song in 0..<3 {
            let url = scratch.appendingPathComponent("a\(album)-\(song).m4a")
            try X5.ffmpeg(["-f", "lavfi", "-i", "sine=f=\(300 + 50 * album):r=44100:d=6", "-c:a", "aac", "-metadata", "album=Album \(album)", "-metadata", "artist=Band", "-metadata", "track=\(song + 1)", "-metadata", "title=Song \(song)", "-y", url.path])
            songs.append(url)
        } }
        let c = WindowManager.shared.newWindow(), m = c.model
        defer { c.window?.close() }
        m.isMuted = true
        m.open(songs[0], playlist: .explicit(songs), autoplay: false)
        func wait(_ limit: Double, _ until: () -> Bool) { let end = Date().addingTimeInterval(limit); while !until(), Date() < end { ST210.settle(0.02) } }
        wait(15) { m.status == .ready }
        func breaks() -> Int { let q = m.playlist.shuffleQueue.map { $0.lastPathComponent.prefix(2) }; return zip(q, q.dropFirst()).filter { $0 != $1 }.count }
        // (Dice: a draw that is grouped by itself says nothing.)
        for _ in 0..<50 where !m.playlist.isShuffled || breaks() < 5 { if m.playlist.isShuffled { m.toggleShuffle() }; m.toggleShuffle() }
        XCTAssertGreaterThan(breaks(), 4)
        _ = try ST210.pane(.music)
        MusicPreferences.shared.shuffleByAlbum = true
        wait(6) { breaks() <= 3 }
        XCTAssertLessThanOrEqual(breaks(), 3, "four albums, one after the other: \(m.playlist.shuffleQueue.map(\.lastPathComponent))")
    }
}

/// Hunt ST210: the look of the lines, changed in Settings while films are open: at once, playing and paused, in both engines, in two windows.
@MainActor
final class HuntST210LinesTests: XCTestCase {
    private var scratch: URL!
    private var rooms: [SB209.Room] = []
    override func setUpWithError() throws { scratch = try X5.scratch("st210l"); ST210.firstStart() }
    override func tearDownWithError() throws {
        rooms.forEach { $0.end() }; rooms = []
        ST210.leaveSettings(); ST210.firstStart()
        try? FileManager.default.removeItem(at: scratch)
    }
    private func letters(_ r: SB209.Room, yellow: Bool) -> CGRect? {
        guard let d = r.drawn(), let data = d.rep.bitmapData else { return nil }
        let rep = d.rep, n = rep.samplesPerPixel, k = d.points.width / CGFloat(rep.pixelsWide)
        var box = CGRect.null
        for y in 0..<rep.pixelsHigh where CGFloat(y) * k > 40 { for x in 0..<rep.pixelsWide {
            let px = data + y * rep.bytesPerRow + x * n, red = px[0], green = px[1], blue = px[2]
            if n > 3, px[3] < 200 { continue }
            if yellow ? (red > 200 && green > 180 && blue < 120) : (red > 225 && green > 225 && blue > 225) { box = box.union(CGRect(x: CGFloat(x) * k, y: CGFloat(y) * k, width: k, height: k)) }
        } }
        return box.isNull ? nil : box
    }

    func testTheLookOfTheLinesChangesAtOnceInEveryWindow() throws {
        let p = Preferences.shared
        let films = try ["mkv", "mp4"].map { try SB209.film(scratch, "style.\($0)", seconds: 60, subtitles: [.init("inside")]) }
        for playing in [false, true] {
            rooms = films.map { _ in SB209.Room(size: CGSize(width: 960, height: 540)) }
            for (r, film) in zip(rooms, films) {
                XCTAssertTrue(r.open(film, autoplay: playing))
                r.model.selectSubtitleTrack(r.model.subtitleTracks.first?.id)
                if !playing { r.model.seek(to: 4.4) }
                r.resize(CGSize(width: 960, height: 540))
            }
            XCTAssertEqual(rooms.map { $0.model.engineKind }, [.extended, .native])
            /// The letters as they are once a line stands there and they have the look that is waited for.
            func look(_ r: SB209.Room, yellow: Bool = false, _ until: (CGRect) -> Bool) -> CGRect? {
                var last: CGRect?
                r.wait(8) { guard !r.model.activeCues.isEmpty, let now = letters(r, yellow: yellow) else { return false }; last = now; return until(now) }
                return last
            }
            let first = rooms.map { look($0) { $0.height > 10 } ?? .zero }
            for _ in 0..<5 { p.subtitleScale = 0.6; p.subtitleScale = 1.8 }
            let large = zip(rooms, first).map { r, was in look(r) { $0.height > was.height * 1.5 } ?? .zero }
            for (a, b) in zip(first, large) { XCTAssertEqual(b.height / max(1, a.height), 1.8, accuracy: 0.2, "playing \(playing)") }
            p.subtitleBottomMargin = 0.4
            let high = zip(rooms, large).map { r, was in look(r) { $0.midY < was.midY - 100 } ?? .zero }
            for (a, b) in zip(large, high) { XCTAssertEqual(a.midY - b.midY, 0.32 * 508, accuracy: 20, "playing \(playing)") }
            p.subtitleTextColor = .yellow
            for r in rooms { XCTAssertNotNil(look(r, yellow: true) { $0.height > 10 }, "playing \(playing)") }
            rooms.forEach { $0.end() }; rooms = []
            ST210.firstStart()
        }
    }

    /// The second track has its own size, color and place in an MP4 that the system plays, too (the words under it in Settings said otherwise).
    func testTheSecondTrackHasItsLookInBothEngines() throws {
        let second = SecondSubtitleSettings.shared
        for ending in ["mkv", "mp4"] {
            let film = try SB209.film(scratch, "two.\(ending)", seconds: 20, subtitles: [.init("inside"), .init("zweite", "ger")])
            let r = SB209.Room(size: CGSize(width: 960, height: 540)); rooms.append(r)
            XCTAssertTrue(r.open(film)); r.model.seek(to: 4.4)
            XCTAssertEqual(r.model.engineKind, ending == "mp4" ? .native : .extended)
            r.model.selectSubtitleTrack(r.model.subtitleTracks.first?.id)
            r.wait(8) { !r.model.activeCues.isEmpty }
            r.model.selectSecondSubtitleTrack(r.model.subtitleTracks.last?.id)
            r.wait(8) { !r.model.secondCues.isEmpty }
            r.resize(CGSize(width: 960, height: 540))
            func look(_ until: (CGRect) -> Bool) -> CGRect { var last = CGRect.zero; r.wait(6) { guard let now = letters(r, yellow: true) else { return false }; last = now; return until(now) }; return last }
            let first = look { $0.height > 8 }
            XCTAssertLessThan(first.midY, 200, "at the top")
            second.scale = 1.6
            let large = look { $0.height > first.height * 1.4 }
            XCTAssertGreaterThan(large.height, first.height * 1.4, ending)
            second.position = .aboveMain
            XCTAssertGreaterThan(look { $0.midY > 250 }.midY, 250, ending)
            second.reset()
            rooms.forEach { $0.end() }; rooms = []
        }
    }

    /// The sliders of Settings, Subtitle Style and Window, taken with the mouse past both ends and back.
    func testTheSlidersReachBothEndsAndTheirFirstValue() throws {
        let p = Preferences.shared, second = SecondSubtitleSettings.shared
        func run(_ pane: SettingsView.Pane, _ index: Int, _ range: ClosedRange<Double>, _ first: Double, _ steps: Int, _ read: () -> Double, reset: () -> Bool) throws {
            let w = try ST210.pane(pane), tracks = ST210.tracks(in: w)
            guard tracks.indices.contains(index) else { return XCTFail("no slider \(index) in \(pane.title)") }
            XCTAssertTrue(reset(), pane.title)
            let seen = ST210.drag(tracks[index], from: (first - range.lowerBound) / (range.upperBound - range.lowerBound), in: w, read: read)
            XCTAssertEqual(seen.min() ?? -1, range.lowerBound, accuracy: 1e-9); XCTAssertEqual(seen.max() ?? -1, range.upperBound, accuracy: 1e-9)
            XCTAssertEqual(Set(seen.map { ($0 * 1000).rounded() }).count, steps, "\(pane.title) \(index)")
            XCTAssertEqual(read(), first, accuracy: 1e-9)
            XCTAssertTrue(reset(), "\(pane.title), slider \(index): back at its first value (\(read())), and Reset is still offered")
        }
        try run(.style, 0, 0.6...1.8, 1, 13, { p.subtitleScale }, reset: { p.subtitleScale == 1 })
        try run(.style, 1, SubtitleStyle.marginRange, SubtitleStyle.defaultMargin, 39, { p.subtitleBottomMargin }, reset: { p.subtitleStyle == SubtitleStyle() })
        try run(.style, 2, SecondSubtitleSettings.scaleRange, SecondSubtitleSettings.defaultScale, 23, { second.scale }, reset: { second.isDefault })
        try run(.window, 0, 1...6, 2.5, 11, { p.controlsHideDelay }, reset: { p.controlsHideDelay == 2.5 })
    }
}
