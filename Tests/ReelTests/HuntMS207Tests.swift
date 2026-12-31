import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

/// MS207_ALL=1: every format, speed and way. The full run looks at one of each, so that no test takes long.
let ms207All = ProcessInfo.processInfo.environment["MS207_ALL"] != nil

/// Lane MS207: the findings of MU206, taken over, and what the cures could break. The songs of MU206 are made by media-mu/make.sh beside a
/// lane's copy, else by the tests themselves.
@MainActor
final class HuntMS207Tests: XCTestCase {
    private var kept = (gapless: true, crossfade: 0.0)
    override func setUp() async throws {
        kept = (MusicPreferences.shared.gapless, MusicPreferences.shared.crossfade)
        MusicPreferences.shared.gapless = true; MusicPreferences.shared.crossfade = 0
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { MusicPreferences.shared.gapless = kept.gapless; MusicPreferences.shared.crossfade = kept.crossfade }

    private static let firstLength = 352_811.0 / 44_100
    private func clock(_ room: MU206Room, _ url: URL) -> Double { room.engines.last { $0.url == url }?.engine.currentTime ?? 0 }

    // 1. Pause is a pause, also in the last quarter of a second of a song: the next one stays still, and comes on when Play is pressed.
    func testAPauseRightBeforeTheEndKeepsTheNextSongStill() throws {
        for folder in ["flac", "opus"] {
            let songs = try MU206.songs(folder), room = MU206Room(.automatic)
            defer { room.end() }
            room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(15) { room.model.isPlaying && room.model.currentTime > 0.1 })
            room.model.seek(to: 5)
            room.watch(10) { clock(room, songs[0]) >= Self.firstLength - 0.17 }
            room.model.pause()
            let at = MU206.host
            room.watch(1.5)
            let next = room.track(of: songs[1])
            XCTAssertFalse(room.model.isPlaying, folder)
            XCTAssertLessThan((next?.ranUntil ?? at) - at, 0.1, "\(folder): the next song plays on although the window is paused")
            XCTAssertLessThan(clock(room, songs[1]), 0.05, "\(folder): the next song has begun")
            room.model.togglePlayPause()
            XCTAssertTrue(room.watch(6) { room.model.url == songs[1] && room.model.currentTime > 0.5 }, "\(folder): it does not go on")
            XCTAssertLessThan(room.model.currentTime, 0.9, "\(folder): the beginning of the next song is lost")
        }
    }

    // 2. Normalize Volume: a song that follows another has its level from its first moment, tagged or not, in both engines.
    func testTheNextSongHasItsLevelFromTheStart() throws {
        try levelFromTheStart([("loud", .extended)] + (ms207All ? [("loudtag", .extended), ("loud", .automatic)] : []))
    }
    func testTheNextSongWithATagHasItsLevelInTheSystemPlayer() throws { try levelFromTheStart([("loudtag", .automatic)]) }
    private func levelFromTheStart(_ cases: [(String, EngineSelector.Mode)]) throws {
        for (folder, mode) in cases {
            let songs = try MU206.songs(folder), room = MU206Room(mode, tapsSystemPlayer: mode == .extended) { $0.audio.normalizeVolume = true }
            defer { room.end() }
            XCTAssertTrue(room.play(songs, through: 1), folder)
            room.watch(5) { room.model.currentTime > 5 }
            let e = try XCTUnwrap(room.engines.last { $0.url == songs[1] }), zero = try XCTUnwrap(e.track.ranFrom)
            let gains = room.gains.filter { $0.engine == ObjectIdentifier(e.engine) }, wanted = try XCTUnwrap(gains.last?.gain)
            XCTAssertLessThan(wanted, -5)
            let early = gains.filter { $0.at < zero + 0.5 }.last?.gain ?? 0
            XCTAssertEqual(early, wanted, accuracy: 1, "\(folder) \(mode): half a second into the song the gain is \(early) dB, wanted \(wanted)")
            if mode == .extended {
                let first = MU206.level(e.track.samples(0.1, 1)), later = MU206.level(e.track.samples(4.5, 5.4))
                XCTAssertEqual(first, later, accuracy: 2.5, "\(folder): the first second is \(first - later) dB louder than the fifth")
            }
        }
    }
    /// A song (or a film) opened by hand whose level is known (a tag in the file, or measured the last time) starts with it too.
    func testAnOpenedSongWithAKnownLevelStartsWithIt() throws {
        for mode in [EngineSelector.Mode.extended, .automatic] {
            let songs = try MU206.songs("loudtag"), room = MU206Room(mode, tapsSystemPlayer: mode == .extended) { $0.audio.normalizeVolume = true }
            defer { room.end() }
            room.model.open(songs[0])
            XCTAssertTrue(room.watch(15) { room.model.currentTime > 5 })
            let e = try XCTUnwrap(room.engines.last { $0.url == songs[0] }), zero = try XCTUnwrap(e.track.ranFrom)
            let gains = room.gains.filter { $0.engine == ObjectIdentifier(e.engine) }, wanted = try XCTUnwrap(gains.last?.gain)
            let early = gains.filter { $0.at < zero + 0.3 }.last?.gain ?? 0
            XCTAssertEqual(early, wanted, accuracy: 1, "\(mode)")
            if mode == .extended { XCTAssertEqual(MU206.level(e.track.samples(0.1, 1)), MU206.level(e.track.samples(4, 4.9)), accuracy: 2.5) }
        }
    }

    // 5. At another speed the next song begins when the one before it ends.
    func testTheNextSongStartsOnTimeAtAnotherSpeed() throws {
        for speed in ms207All ? [1.5, 0.75, 1] : [1.5] {
            let songs = try MU206.songs("m4aa"), room = MU206Room(.automatic, tapsSystemPlayer: false)
            defer { room.end() }
            room.model.rate = Float(speed)
            room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(25) { room.model.url == songs[1] && room.model.currentTime > 1.2 })
            let a = try XCTUnwrap(room.track(of: songs[0])), b = try XCTUnwrap(room.track(of: songs[1]))
            let end = try XCTUnwrap(a.hostTime(of: 7.5)) + (Self.firstLength - 7.5) / speed, zero = try XCTUnwrap(b.hostTime(of: 1)) - 1 / speed
            XCTAssertEqual(zero, end, accuracy: 0.04, "\(speed)x: the next song starts \(Int((zero - end) * 1000)) ms after the end of the one before")
        }
    }

    // 6. What is set in the last seconds of a song holds for the next one from its first moment.
    func testVolumeAndSpeedSetBeforeTheEndHoldForTheNextSong() throws {
        for folder in ms207All ? ["flac", "opus"] : ["flac"] {
            let songs = try MU206.songs(folder), room = MU206Room(.automatic, tapsSystemPlayer: false)
            defer { room.end() }
            room.model.volume = 0.02
            room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(15) { room.model.currentTime > 5 })
            room.model.volume = 0.002; room.model.rate = 1.25
            var first: (Float, Float)?
            room.onLook = { [unowned room] in
                if first == nil, let e = room.engines.last(where: { $0.url == songs[1] }), e.track.place(at: MU206.host) ?? -1 > 0 { first = (e.engine.volume, e.engine.rate) }
            }
            room.watch(9) { room.model.url == songs[1] && room.model.currentTime > 1 }
            XCTAssertEqual(first?.0 ?? -1, 0.002, accuracy: 0.0001, "\(folder): the next song begins at the old volume")
            XCTAssertEqual(first?.1 ?? -1, 1.25, "\(folder): the next song begins at the old speed")
        }
    }

    // 7. A station in Ogg names every song.
    func testAnOggStationNamesTheSongThatPlays() throws {
        let server = try StubServer()
        defer { server.stop() }
        for (ext, codec) in [("opus", ["-c:a", "libopus", "-b:a", "128k"]), ("ogg", ["-c:a", "vorbis", "-strict", "-2", "-q:a", "4"])].prefix(ms207All ? 2 : 1) {
            var data = Data()
            for k in 0..<2 {
                let part = Fixtures.dir.appendingPathComponent("mu-ogg-\(k).\(ext)")
                try X5.ffmpeg(["-f", "lavfi", "-i", "sine=duration=4", "-ac", "2"] + codec + ["-metadata", "title=Song \(k)", "-metadata", "artist=Band \(k)", "-serial_offset", "\(k * 7 + 1)", "-y", part.path])
                data += try Data(contentsOf: part)
            }
            let all = data, began = Date()
            server.route("/chain.\(ext)") { _, connection in
                defer { connection.close() }
                guard connection.send("HTTP/1.1 200 OK\r\nContent-Type: application/ogg\r\nicy-name: Stand-in Ogg\r\nConnection: close\r\n\r\n") else { return }
                var at = 0
                while at < all.count {
                    let due = Double(at) / Double(all.count) * 8 - 2 - Date().timeIntervalSince(began)
                    if due > 0 { Thread.sleep(forTimeInterval: due) }
                    let end = min(all.count, at + 2000)
                    guard connection.send(Data(all[at..<end])) else { return }
                    at = end
                }
            }
            let room = MU206Room(.automatic, tapsSystemPlayer: false)
            defer { room.end() }
            room.model.open(server.base("/chain.\(ext)"))
            XCTAssertTrue(room.watch(10) { room.model.currentTime > 1 }, ext)
            XCTAssertTrue(room.model.musicTitle.contains("Song 0"), "\(ext): \(room.model.musicTitle)")
            room.watch(10) { room.model.currentTime > 5.5 }
            XCTAssertTrue(room.model.musicTitle.contains("Song 1"), "\(ext): the window still says \(room.model.musicTitle)")
            XCTAssertNotEqual(room.model.musicArtist, "Band 0", ext)
        }
    }

    /// The last seconds of a sleep timer fall on a seam: the next song must not begin at the full volume.
    func testTheSleepFadeHoldsForTheNextSong() throws {
        for folder in ms207All ? ["flac", "opus"] : ["flac"] {
            let songs = try MU206.songs(folder), room = MU206Room(.automatic, tapsSystemPlayer: false), m = room.model
            defer { room.end() }
            m.volume = 0.02
            m.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(15) { m.currentTime > 3 })
            var loud: [(Double, Float)] = [], began: Double?
            room.onLook = { [unowned room] in
                // As the timer does: ten seconds from all to nothing.
                m.sleepSetFade(SleepTimer.fadeFactor(secondsLeft: max(0.3, 9 - m.currentTime - (m.url == songs[1] ? 8 : 0))))
                if let e = room.engines.last(where: { $0.url == songs[1] }), e.track.place(at: MU206.host) ?? -1 > 0 {
                    if began == nil { began = MU206.host }
                    loud.append(((MU206.host - began!) * 1000, e.engine.volume))
                }
            }
            room.watch(8) { m.url == songs[1] && m.currentTime > 0.5 }
            let wanted = Float(0.02 * m.sleepFade), first = loud.first?.1 ?? -1, till = loud.first { $0.1 < 0.012 }?.0 ?? -1
            MU206.say(String(format: "NIGHT %@: the next song begins at volume %.4f, the fade is at about %.4f; right after %.0f ms", folder, first, wanted, till))
            XCTAssertLessThan(first, 0.012, "\(folder): in the middle of the fade the next song begins at the full volume")
        }
    }

    /// The page of a song in small windows: is a line of text cut off at the top? (Bright pixels in the page's first row, right of the cover.)
    func testASmallWindowKeepsTheTitleOfASong() throws {
        let cases: [(String, String, String, String)] = [
            ("short", "Title", "Band", "Album"),
            ("usual", "Another Brick in the Wall, Part Two", "The Example Band", "An Album With a Name"),
            ("long", "Symphony No. 9 in D minor, Op. 125: IV. Presto - Allegro assai", "An Orchestra and Choir of the City, A Conductor", "The Complete Symphonies and Overtures (Remastered)"),
        ]
        for (name, title, artist, album) in cases {
            let song = Fixtures.dir.appendingPathComponent("mu-small-\(name).mp3")
            try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=20", "-c:a", "libmp3lame", "-b:a", "128k", "-metadata", "title=\(title)", "-metadata", "artist=\(artist)", "-metadata", "album=\(album)", "-y", song.path])
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults())); model.isMuted = true
            let controller = PlayerWindowController(model: model)
            defer { model.shutdown(); controller.close() }
            model.open(song); K6.spin(8) { model.status == .ready && model.music.tags.title != nil }
            var row: [String] = []
            for (w, h) in [(320, 200), (360, 220), (420, 236), (420, 270), (480, 270), (480, 300), (640, 300), (640, 360), (640, 400)] {
                controller.window!.contentAspectRatio = .zero
                controller.window!.setFrame(NSRect(x: 0, y: 0, width: w, height: h), display: false)
                K6.spin(0.15)
                let view = controller.window!.contentView!
                view.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let scale = Double(rep.pixelsHigh) / Double(h), top = Int((Double(h) - controller.window!.contentLayoutRect.height) * scale)
                func bright(_ y: Int) -> Int {
                    (rep.pixelsWide * 40 / 100..<rep.pixelsWide - 8).filter { x in rep.colorAt(x: x, y: y).map { $0.redComponent > 0.6 && $0.greenComponent > 0.6 && $0.alphaComponent > 0.9 } ?? false }.count
                }
                let cut = bright(top + 1) > 0 && bright(top + 1) < rep.pixelsWide / 2
                row.append("\(w)x\(h) \(cut ? "CUT" : "ok")")
                if name == "usual", w <= 420 { try? rep.representation(using: .png, properties: [:])?.write(to: MU206.media.deletingLastPathComponent().appendingPathComponent("pics/small-\(w)x\(h).png")) }
            }
            MU206.say("SMALL \(name): " + row.joined(separator: ", "))
            XCTAssertFalse(row.contains { $0.hasSuffix("CUT") }, "\(name): the title is cut off at the top")
        }
    }
}

/// The radio page follows the station.
@MainActor
final class HuntMS207StationTests: XCTestCase {
    private var server: StubServer!
    override func setUp() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg makes the sounds")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        server = try StubServer()
    }
    override func tearDown() async throws { server?.stop() }

    /// 48 s of MP3 at 128 kbit/s: 16,000 bytes a second.
    func sound(_ name: String, _ args: [String], seconds: Double) throws -> Data {
        let url = Fixtures.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=\(seconds)", "-ac", "2"] + args + ["-y", url.path])
        return try Data(contentsOf: url)
    }
    /// A station as Icecast sends it: `burst` seconds at once, then as fast as it is heard, a title every 16,000 bytes.
    func station(_ path: String, data: Data, burst: Double, dropAt: Double?, titles: @escaping @Sendable (Double) -> String) {
        let lock = NSLock()
        nonisolated(unsafe) var sent = 0, connections = 0
        let began = Date()
        server.route(path) { request, connection in
            let number = lock.withLock { connections += 1; return connections }
            guard connection.send("ICY 200 OK\r\nContent-Type: audio/mpeg\r\nicy-name: Stand-in FM\r\nicy-genre: Test\r\nicy-br: 128\r\nicy-metaint: 16000\r\n\r\n") else { return connection.close() }
            while true {
                let at = lock.withLock { sent }
                guard at + 16_000 <= data.count else { return connection.close() }
                let due = Double(at) / 16_000 - burst - Date().timeIntervalSince(began)
                if due > 0 { Thread.sleep(forTimeInterval: due) }
                var piece = Data(data[at..<(at + 16_000)])
                let text = Data("StreamTitle='\(titles(Double(at + 16_000) / 16_000))';".utf8)
                let blocks = (text.count + 15) / 16
                piece.append(UInt8(blocks)); piece.append(text); piece.append(Data(repeating: 0, count: blocks * 16 - text.count))
                guard connection.send(piece) else { return connection.close() }
                lock.withLock { sent += 16_000 }
                if let dropAt, number == 1, Double(at) / 16_000 > dropAt { return connection.drop() }
            }
        }
    }

    /// The page of a station names the song that plays, also inside the whole window.
    func testTheRadioPageShowsTheNewTitle() throws {
        let data = try sound("mu-station.mp3", ["-c:a", "libmp3lame", "-b:a", "128k", "-write_xing", "0", "-id3v2_version", "0"], seconds: 40)
        for whole in ms207All ? [false, true] : [true] {
            station("/radio\(whole)", data: data, burst: 3, dropAt: nil) { t in t < 7 ? "Band A - Song A" : "A quite different band - Another title altogether" }
            let room = MU206Room(.automatic, tapsSystemPlayer: false)
            let page = MS207Page(room.model, whole: whole)
            defer { page.end(); room.end() }
            room.model.open(server.base("/radio\(whole)"))
            XCTAssertTrue(room.watch(12) { room.model.currentTime > 1.5 })
            XCTAssertLessThan(page.look("start"), 0.005)
            XCTAssertTrue(room.watch(12) { room.model.title.contains("Another") }); room.watch(1.5)
            XCTAssertLessThan(page.look("new title"), 0.005, "the page (whole window: \(whole)) still shows the first song")
        }
    }

}

/// The real music page in a window behind all others.
@MainActor
final class MS207Page {
    private let window: NSWindow, view: NSView, model: PlayerModel
    /// `whole`: with everything a player window has around the page.
    private let whole: Bool
    private func make() -> NSView { whole ? NSHostingView(rootView: PlayerRootView(model: model)) : NSHostingView(rootView: MusicNowPlayingView(model: model)) }
    init(_ model: PlayerModel, whole: Bool = false) {
        self.model = model; self.whole = whole
        view = whole ? NSHostingView(rootView: PlayerRootView(model: model)) : NSHostingView(rootView: MusicNowPlayingView(model: model))
        window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 640, height: 380), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
    }
    func end() { window.contentView = nil; window.close() }
    private var number = 0, rows = 1
    private func picture(_ v: NSView, _ name: String? = nil) -> [UInt8] {
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return [] }
        v.cacheDisplay(in: v.bounds, to: rep)
        if let name { try? rep.representation(using: .png, properties: [:])?.write(to: X5.root.deletingLastPathComponent().appendingPathComponent("pics/\(name).png")) }
        guard let p = rep.bitmapData else { return [] }
        rows = rep.pixelsHigh
        return Array(UnsafeBufferPointer(start: p, count: rep.bytesPerRow * rep.pixelsHigh))
    }
    /// The share of the picture that differs from a page made this moment.
    @discardableResult func look(_ what: String) -> Double {
        number += 1
        let shown = picture(view, "\(number)-shown")
        let fresh = make()
        fresh.frame = view.frame
        let other = NSWindow(contentRect: window.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.contentView = fresh; other.orderBack(nil)
        K6.spin(0.3)
        let now = picture(fresh, "\(number)-now")
        other.contentView = nil; other.close()
        // Only where the title stands: right of the cover, above the control bar.
        guard shown.count == now.count, !shown.isEmpty else { return -1 }
        let row = shown.count / Int(rows), left = row * 44 / 100, top = Int(rows) * 15 / 100, bottom = Int(rows) * 55 / 100
        var off = 0
        for y in top..<bottom { for x in left..<row where abs(Int(shown[y * row + x]) - Int(now[y * row + x])) > 24 { off += 1 } }
        let share = Double(off) / Double((bottom - top) * (row - left))
        MU206.say(String(format: "PAGE %@: %.2f %% of the picture is other than on a page made now", what, share * 100))
        return share
    }
}
