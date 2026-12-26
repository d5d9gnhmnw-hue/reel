import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// Lane P8: what the system player does not say by itself (a drive that is pulled, a server that comes back), which sound track and which
/// subtitle it plays, and an MP4 that is still being recorded.
@MainActor
enum P8 {
    static let film = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "800k", "-g", "30", "-c:a", "aac"]

    static func wait(_ timeout: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    static func model(_ change: (Preferences) -> Void = { _ in }) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        change(prefs)
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        return model
    }

    final class Moment: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date?
        var value: Date? { get { lock.withLock { date } } set { lock.withLock { date = newValue } } }
    }

    /// When the file can no longer be read, asked fifty times a second past every cache.
    static func momentItGoes(_ url: URL) -> Moment {
        let moment = Moment(), file = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        _ = fcntl(file, F_NOCACHE, 1)
        Thread.detachNewThread {
            var byte: UInt8 = 0
            let end = Date().addingTimeInterval(60)
            while pread(file, &byte, 1, 0) == 1, Date() < end { usleep(20_000) }
            if Date() < end { moment.value = Date() }
            Darwin.close(file)
        }
        return moment
    }

    static func open(_ url: URL, in model: PlayerModel, playlist: Playlist? = nil) async {
        model.open(url, playlist: playlist)
        await wait(15) { model.status == .ready }
    }

    /// The test program has no Info.plist, so the system would refuse plain http; the app allows it in its own.
    static let webAllowed: Bool = {
        guard let info = CFBundleGetInfoDictionary(CFBundleGetMainBundle()) as AnyObject as? NSMutableDictionary else { return false }
        info["NSAppTransportSecurity"] = ["NSAllowsArbitraryLoads": true]
        return true
    }()
}

// MARK: - A drive that is pulled

@MainActor
final class HuntP8DriveTests: XCTestCase {
    private var volume: X5SmallVolume?
    private var work: URL?

    override func tearDown() async throws {
        volume?.detach()
        if let work { try? FileManager.default.removeItem(at: work) }
    }

    private func mount() throws -> X5SmallVolume {
        let folder = try X5.scratch("p8-vol")
        work = folder
        let made = try XCTUnwrap(X5SmallVolume(megabytes: 60, in: folder), "no disk image")
        volume = made
        return made
    }

    /// The film stops with the message, its place is kept, and nothing in the list is skipped, although the file was reached by Next.
    func testAPulledDriveStopsAnMP4AndKeepsItsPlace() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let local = try Fixtures.make("p8-drive-60.mp4", P8.film, seconds: 60)   // (long enough that a slow eject does not get it into its last ten seconds)
        let mount = try mount().mount
        let films = ["one", "two", "three"].map { mount.appendingPathComponent("\($0).mp4") }
        for film in films { try FileManager.default.copyItem(at: local, to: film) }
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(films[0], in: model, playlist: Playlist.explicit(films))
        model.openNext()
        await P8.wait(20) { model.url == films[1] && model.status == .ready && model.currentTime > 6 }
        try reelSkipUnless(model.currentTime > 6, "the film did not start")
        XCTAssertEqual(model.engineKind, .native)
        // The film plays on while this waits for the eject (two seconds, on a busy Mac ten), so the moment the drive really goes is measured.
        let before = model.engine?.currentTime ?? 0, start = Date(), gone = P8.momentItGoes(films[1])
        volume?.detach()
        await P8.wait(5) { gone.value != nil }
        let pulledAt = before + (try XCTUnwrap(gone.value, "the drive did not go: the test proves nothing")).timeIntervalSince(start)
        await P8.wait(30) { if case .failed = model.status { true } else { model.reachedEnd || model.url != films[1] } }
        let saved = model.preferences.savedPosition(for: films[1])
        XCTAssertEqual(model.status, .failed(ResilienceWording.driveGone))
        XCTAssertFalse(model.reachedEnd, "the film did not finish")
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.url, films[1], "the list does not move on")
        // (Asked every 2 s and once more 1 s later, Reel knows 1 to 3.2 s after the moment, and goes back 3 s.)
        XCTAssertEqual(saved ?? -1, pulledAt - 1.1, accuracy: 1.8, "the place is kept, without the seconds over the frozen picture")
        await P8.wait(1) { false }
        XCTAssertEqual(model.url, films[1], "and does not move on a moment later either")
        XCTAssertEqual(model.status, .failed(ResilienceWording.driveGone))
    }

    /// A file that is deleted (or moved to the Trash) while it plays can still be read: it plays on to its end.
    func testADeletedFilePlaysOn() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try mount().mount.appendingPathComponent("gone.mp4")
        try FileManager.default.copyItem(at: try Fixtures.make("p8-drive.mp4", P8.film, seconds: 24), to: film)
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(film, in: model)
        await P8.wait(10) { model.currentTime > 1 }
        XCTAssertEqual(model.engineKind, .native)
        try FileManager.default.removeItem(at: film)
        await P8.wait(12) { model.currentTime > 9 }
        XCTAssertGreaterThan(model.currentTime, 9)
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(model.isPlaying)
    }
}

// MARK: - A server that comes back

/// A film at about twice its own speed from 127.0.0.1. While `away`, every connection is cut and nobody listens at its port: a new one is refused, as by a
/// server that restarts.
final class P8Server: @unchecked Sendable {
    private let lock = NSLock()
    private var _away = false, _requests = 0
    private var listener: Int32 = -1
    private var port: UInt16 = 0
    private let data: Data, bytesPerSecond: Double
    let url: URL
    var requests: Int { lock.withLock { _requests } }
    private var isAway: Bool { lock.withLock { _away } }

    init(_ film: URL, bytesPerSecond: Double) throws {
        data = try Data(contentsOf: film)
        self.bytesPerSecond = bytesPerSecond
        (listener, port) = try Self.listen(on: 0)
        url = URL(string: "http://127.0.0.1:\(port)/film.mp4")!
        accepting(listener)
    }

    func goAway() {
        let old = lock.withLock { _away = true; defer { listener = -1 }; return listener }
        if old >= 0 { shutdown(old, SHUT_RDWR); close(old) }
    }

    func comeBack() throws {
        let (new, _) = try Self.listen(on: port)
        lock.withLock { listener = new; _away = false }
        accepting(new)
    }

    private static func listen(on port: UInt16) throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))   // inherited by every connection (HuntW9BrokenPipeTests)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, length) == 0 && Darwin.listen(fd, 32) == 0 && getsockname(fd, $0, &length) == 0
        } }
        guard fd >= 0, bound else { close(fd); throw NSError(domain: "P8Server", code: Int(errno)) }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    private func accepting(_ fd: Int32) {
        Thread.detachNewThread { [weak self] in
            while true {
                let peer = accept(fd, nil, nil)
                guard peer >= 0 else { return }
                Thread.detachNewThread { self?.serve(peer); close(peer) }
            }
        }
    }

    private func send(_ piece: Data, to peer: Int32) -> Bool {
        var at = 0
        while at < piece.count {
            let n = piece.withUnsafeBytes { Darwin.send(peer, $0.baseAddress!.advanced(by: at), piece.count - at, 0) }
            if n <= 0 { return false }
            at += n
        }
        return true
    }

    /// One request, one answer, and the connection is closed.
    private func serve(_ peer: Int32) {
        var head = Data(), byte = [UInt8](repeating: 0, count: 4096)
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(peer, &byte, byte.count, 0)
            guard n > 0, head.count < 65_536 else { return }
            head.append(contentsOf: byte[0..<n])
        }
        lock.withLock { _requests += 1 }
        let line = String(decoding: head, as: UTF8.self).lowercased().components(separatedBy: "\r\n").first { $0.hasPrefix("range: bytes=") }
        let range = line.map { $0.dropFirst(13).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) } } ?? []
        let from = min((range.first ?? nil) ?? 0, data.count - 1), to = min((range.dropFirst().first ?? nil) ?? data.count - 1, data.count - 1)
        guard send(Data(("HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Length: \(to - from + 1)\r\n"
                         + "Content-Range: bytes \(from)-\(to)/\(data.count)\r\nConnection: close\r\n\r\n").utf8), to: peer) else { return }
        for at in stride(from: from, to: to + 1, by: 32 << 10) {
            let piece = data.subdata(in: at..<min(to + 1, at + 32 << 10))
            guard !isAway, send(piece, to: peer) else { return }
            Thread.sleep(forTimeInterval: Double(piece.count) / bytesPerSecond)
        }
    }
}

@MainActor
final class HuntP8ServerTests: XCTestCase {
    private var server: P8Server?
    private var model: PlayerModel?

    override func tearDown() async throws {
        model?.shutdown(); model = nil
        server?.goAway(); server = nil
    }

    private func playing() async throws -> (PlayerModel, P8Server) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try reelSkipUnless(P8.webAllowed, "plain http cannot be allowed in this test program")
        let film = try Fixtures.make("p8-web.mp4", ["-vf", "noise=alls=60:allf=t", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "6M", "-maxrate", "6M", "-bufsize", "3M",
                                                     "-g", "30", "-c:a", "aac", "-movflags", "+faststart"], seconds: 60)
        let server = try P8Server(film, bytesPerSecond: 1_500_000)
        self.server = server
        let model = P8.model()
        self.model = model
        await P8.open(server.url, in: model)
        await P8.wait(20) { model.currentTime > 3 }
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertGreaterThan(model.currentTime, 3, "the film plays from the server")
        return (model, server)
    }

    /// The server is away for longer than the system player keeps asking: the window says that it waits, and the film goes on when the server is back.
    func testAFilmGoesOnWhenItsServerIsBack() async throws {
        let (model, server) = try await playing()
        server.goAway()
        let wentAway = Date()
        var said = false, stood = 0.0
        await P8.wait(45) {
            if model.hud?.text == "Waiting for the stream…" { said = true }
            if model.currentTime > stood { stood = model.currentTime }
            return false
        }
        print("P8-WEB away \(Date().timeIntervalSince(wentAway)) s, stands at \(stood), said \(said), status \(model.status), requests \(server.requests)")
        XCTAssertTrue(said, "the window says why nothing moves")
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(model.isPlaying, "still meant to play: the button says Pause")
        try server.comeBack()
        let back = Date()
        await P8.wait(25) { model.currentTime > stood + 3 }
        print("P8-WEB back: \(Date().timeIntervalSince(back)) s later at \(model.currentTime), requests \(server.requests)")
        XCTAssertGreaterThan(model.currentTime, stood + 2.9, "the film goes on")
        XCTAssertLessThan(model.currentTime, stood + 8, "from where it stood")
        XCTAssertNotEqual(model.hud?.text, "Waiting for the stream…")
    }
}

/// When a film that stands is spoken of and when its player is woken, a second at a time.
final class HuntP8StandstillTests: XCTestCase {
    private func seconds(_ count: Int, _ still: inout Standstill, from start: Int = 0, place: (Int) -> Double, loaded: (Int) -> Double, rate: Float = 1, plays: Bool = true, jumps: Bool = false) -> (woken: [Int], standing: Double) {
        var woken: [Int] = []
        for i in start..<start + count where still.look(place: place(i), loaded: loaded(i), rate: rate, plays: plays, jumps: jumps, now: 1000 + Double(i)) { woken.append(i) }
        return (woken, still.seconds)
    }

    func testAFilmThatPlaysNeverStands() {
        for rate in [0.25, 1, 2] as [Float] {
            var still = Standstill()
            for i in 0..<60 {
                XCTAssertFalse(still.look(place: Double(i) * Double(rate), loaded: 100, rate: rate, plays: true, jumps: false, now: Double(i)))
                XCTAssertLessThan(still.seconds, 1.5)
            }
        }
    }

    /// Nothing comes and nothing moves: woken after 15 s and every 10 s from then on. The tenth of a second each attempt plays does not count as going on.
    func testAPlayerThatHasGivenUpIsWokenAgainAndAgain() {
        var still = Standstill()
        let (woken, standing) = seconds(60, &still, place: { 20 + Double($0 / 10) * 0.1 }, loaded: { _ in 20 })
        XCTAssertEqual(woken, [15, 25, 35, 45, 55])
        XCTAssertEqual(standing, 59)
        XCTAssertLessThan(seconds(3, &still, from: 60, place: { Double($0) }, loaded: { _ in 30 }).standing, 1.5, "it moves again")
    }

    /// A slow server is left alone: the player waits until it has enough to go on without a stop.
    func testASlowServerIsWaitedFor() {
        var still = Standstill()
        let (woken, standing) = seconds(60, &still, place: { _ in 20 }, loaded: { 20 + Double($0) * 0.1 })
        XCTAssertEqual(woken, [])
        XCTAssertEqual(standing, 59)
    }

    func testAPauseAndAJumpAreNeverWoken() {
        var paused = Standstill()
        let pause = seconds(60, &paused, place: { _ in 20 }, loaded: { _ in 20 }, plays: false)
        XCTAssertEqual(pause.woken, [])
        XCTAssertEqual(pause.standing, 0)
        XCTAssertEqual(seconds(14, &paused, from: 60, place: { _ in 20 }, loaded: { _ in 20 }).woken, [], "the time of the pause does not count")
        var jumping = Standstill()
        let jump = seconds(60, &jumping, place: { _ in 20 }, loaded: { _ in 20 }, jumps: true)
        XCTAssertEqual(jump.woken, [])
        XCTAssertEqual(jump.standing, 59, "but the window says that it waits")
    }
}

// MARK: - Which subtitle, which sound

@MainActor
final class HuntP8TrackTests: XCTestCase {
    /// English is the preferred subtitle language, and Movie.srt lies beside an English MP4: the file is shown, not the captions the Mac makes itself.
    func testASubtitleFileBeatsTheCaptionsTheMacMakes() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("p8-srt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = folder.appendingPathComponent("Movie.mp4")
        try FileManager.default.copyItem(at: try Fixtures.make("p8-english.mp4", P8.film + ["-metadata:s:a:0", "language=eng"], seconds: 12), to: film)
        try "1\n00:00:00,000 --> 00:00:11,000\nFrom the file\n".write(to: folder.appendingPathComponent("Movie.srt"), atomically: true, encoding: .utf8)
        let model = P8.model { $0.autoLoadSubtitles = true; $0.preferredSubtitleLanguage = "en" }
        defer { model.shutdown() }
        await P8.open(film, in: model)
        XCTAssertEqual(model.engineKind, .native)
        await P8.wait(8) { !model.embeddedSubtitleTracks.isEmpty && model.currentTime > 1.5 }
        try reelSkipUnless(model.embeddedSubtitleTracks.contains { $0.title.contains("Transcribed") }, "this Mac makes no captions for this film")
        XCTAssertEqual(model.activeCues.map(\.text), ["From the file"])
        XCTAssertNil(model.selectedEmbeddedSubtitleID)
        // Chosen by the viewer they are shown as before.
        let made = try XCTUnwrap(model.embeddedSubtitleTracks.first)
        model.selectSubtitleTrack(made.id)
        await P8.wait(3) { model.selectedEmbeddedSubtitleID == made.id }
        XCTAssertEqual(model.selectedEmbeddedSubtitleID, made.id)
        XCTAssertEqual(model.activeCues, [])
    }

    /// Where the rules look at captions the Mac makes itself: not for the preferred language, not for the next episode, and still for Off and for a
    /// choice made on this very film.
    func testTheRulesForCaptionsTheMacMakes() {
        let made = TrackCandidate(id: "l:0", title: "English (US) Transcribed", language: "en", isMachineMade: true)
        let real = TrackCandidate(id: "l:1", title: "English", language: "en")
        func decide(_ preferred: String, _ candidates: [TrackCandidate], current: String? = nil, remembered: TrackChoice? = nil) -> TrackMatching.Decision {
            TrackMatching.decideSubtitle(remembered: remembered, preferred: preferred, candidates: candidates, currentID: current)
        }
        XCTAssertEqual(decide("en", [made]), .keep)
        XCTAssertEqual(decide("en", [made, real]), .select("l:1"))
        XCTAssertEqual(decide("off", [made], current: "l:0"), .off, "shown by the system on a muted Mac: Off turns them off")
        XCTAssertEqual(decide("", [made], remembered: TrackMatching.choice(for: "l:0", in: [made])), .select("l:0"), "chosen for this film before")

        let episode = SeriesMatching.subtitleChoice(from: real)
        XCTAssertEqual(SeriesMatching.subtitle(episode, in: [made]), .none, "the next episode has none: its subtitle file or the preference decides")
        XCTAssertEqual(SeriesMatching.subtitle(episode, in: [made, real]), .select(real))
        let chosen = SeriesMatching.subtitleChoice(from: made)
        XCTAssertEqual(SeriesMatching.subtitle(chosen, in: [made]), .select(made), "they were chosen on the last episode")
        XCTAssertEqual(SeriesMatching.subtitle(chosen, in: [made, real]), .select(real), "real ones are better")
    }

    /// The second language of an MP4 is chosen: streaming, casting, Generate Subtitles and Normalize Volume take that one.
    func testTheChosenSoundTrackOfAnMP4IsTheOneThatIsSent() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try Fixtures.make("p8-two-languages.mp4", ["-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:a"] + P8.film
                                     + ["-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu"], seconds: 12)
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(film, in: model)
        await P8.wait(5) { model.audioTracks.count == 2 }
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertEqual(model.audioTracks.map(\.id), ["a:0", "a:1"])
        let info = try XCTUnwrap(model.info)
        for (id, language) in [("a:1", "deu"), ("a:0", "eng")] {
            model.selectAudioTrack(id)
            await P8.wait(3) { model.selectedAudioTrackID == id }
            XCTAssertEqual(model.selectedAudioStream?.language, language)
            XCTAssertEqual(model.streamPlan(info: info, forceEncode: false, fromDisc: false).audioStreamIndex, info.audioStreams.first { $0.language == language }?.index)
        }
    }
}

/// Two languages, each as AAC and as AC-3, where every AC-3 track names the AAC one as its fallback: what HandBrake makes of a disc.
enum P8Fallback {
    static func make() throws -> URL {
        let plain = try Fixtures.make("p8-pairs.mp4", ["-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:a", "-map", "2:a",
                                                       "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a:0", "aac", "-c:a:1", "ac3", "-c:a:2", "aac", "-c:a:3", "ac3",
                                                       "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=eng", "-metadata:s:a:2", "language=deu", "-metadata:s:a:3", "language=deu"], seconds: 6)
        let data = try Data(contentsOf: plain)
        func number(_ at: Int) -> Int { data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        func bytes(_ n: Int) -> Data { Data([UInt8(n >> 24 & 255), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)]) }
        func boxes(_ from: Int, _ to: Int) -> [(kind: String, at: Int, size: Int)] {
            var out: [(String, Int, Int)] = [], at = from
            while at + 8 <= to, number(at) >= 8 { out.append((String(decoding: data[at + 4..<at + 8], as: UTF8.self), at, number(at))); at += number(at) }
            return out
        }
        // The index is the last thing in the file, so nothing moves when it gets longer.
        guard let moov = boxes(0, data.count).last, moov.kind == "moov" else { throw reelSkip("another shape of file than expected") }
        var body = Data(), track = 0
        for box in boxes(moov.at + 8, data.count) {
            var piece = data.subdata(in: box.at..<box.at + box.size)
            if box.kind == "trak" {
                track += 1
                if track == 3 || track == 5 { piece = bytes(box.size + 20) + piece.dropFirst(4) + bytes(20) + Data("tref".utf8) + bytes(12) + Data("fall".utf8) + bytes(track - 1) }
            }
            body.append(piece)
        }
        let url = Fixtures.dir.appendingPathComponent("p8-fallback.mp4")
        try (data.prefix(moov.at) + bytes(body.count + 8) + Data("moov".utf8) + body).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }
}

@MainActor
extension HuntP8TrackTests {
    /// The system player lists two tracks for the four streams: the chosen language is still the one that is sent (and preselected in Convert).
    func testTheChosenLanguageIsFoundWhenEachHasASecondVersion() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(try P8Fallback.make(), in: model)
        await P8.wait(5) { !model.audioTracks.isEmpty }
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertEqual(model.info?.audioStreams.map(\.language), ["eng", "eng", "deu", "deu"])
        XCTAssertEqual(model.audioTracks.map(\.language), ["en", "de"])
        for (id, stream) in [("a:1", 3), ("a:0", 1)] {
            model.selectAudioTrack(id)
            await P8.wait(3) { model.selectedAudioTrackID == id }
            XCTAssertEqual(model.selectedAudioStream?.index, stream)
            XCTAssertEqual(model.convertContext(mode: .convert).audioStreamIndex, stream)
        }
    }

    /// Captions the Mac makes itself are no stream of the file: nothing is sent or preselected for them.
    func testCaptionsTheMacMakesAreNoStreamOfTheFile() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(try Fixtures.make("p8-english.mp4", P8.film + ["-metadata:s:a:0", "language=eng"], seconds: 12), in: model)
        await P8.wait(5) { !model.embeddedSubtitleTracks.isEmpty }
        try reelSkipUnless(model.embeddedSubtitleTracks.first?.isMachineMade == true, "this Mac makes no captions for this film")
        XCTAssertNil(model.sourceStreamIndex(forTrackID: "l:0", audio: false))
    }
}

// MARK: - An MP4 that is still being recorded

@MainActor
final class HuntP8GrowingTests: XCTestCase {
    private var writer: Process?
    private var folder: URL?

    override func tearDown() async throws {
        if let writer, writer.isRunning { writer.terminate() }
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testAnMP4BeingRecordedIsFollowedInTheWindow() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("p8-grow")
        self.folder = folder
        let url = folder.appendingPathComponent("recording.mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-re", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                       "-vf", "noise=alls=40:allf=t", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-t", "18", "-flush_packets", "1",
                       "-f", "mp4", "-movflags", "frag_keyframe+empty_moov+default_base_moof", url.path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run()
        writer = p
        func size() -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }
        await P8.wait(12) { size() > 400_000 }
        XCTAssertTrue(p.isRunning)
        let model = P8.model { $0.engineMode = .automatic }
        defer { model.shutdown() }
        await P8.open(url, in: model)
        XCTAssertEqual(model.status, .ready, "it opens while it is being recorded")
        XCTAssertTrue(p.isRunning, "it opens while it is being recorded")
        let atOpen = model.info?.duration ?? 0
        await P8.wait(25) { model.currentTime > 15 || model.reachedEnd }
        let facts = "engine \(String(describing: model.engineKind)), length at open \(atOpen), then \(model.duration), at \(model.currentTime), end \(model.reachedEnd)"
        XCTAssertLessThan(atOpen, 9, facts)
        XCTAssertGreaterThan(model.currentTime, 15, "plays past the length it had when it was opened: \(facts)")
        XCTAssertFalse(model.reachedEnd)
    }

    /// The same recording once it is finished: the system player, as before.
    func testAFinishedRecordingStaysWithTheSystemPlayer() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try Fixtures.make("p8-finished.mp4", P8.film + ["-movflags", "frag_keyframe+empty_moov+default_base_moof"], seconds: 6)
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(film, in: model)
        XCTAssertEqual(model.engineKind, .native)
    }
}

// MARK: - Styled subtitles

final class HuntP8StyledSubtitleTests: XCTestCase {
    /// The usual shape of a fansub: a spoken line, an opening song whose syllables are each placed by themselves, two signs beside two spoken lines.
    static func ass(_ events: [String]) -> String {
        """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1280
        PlayResY: 720

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """ + events.map { "Dialogue: " + $0 }.joined(separator: "\n") + "\n"
    }
    static let syllables = ["ki", "mi", "no", "ko", "e", "ga", "to", "do", "ku", "ma", "de", "zu", "tt", "o", "so", "ba", "ni", "ru"]

    private func track(_ events: [String]) throws -> SubtitleTrack {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("p8-\(UUID().uuidString).ass")
        try Self.ass(events).write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let track = SubtitleTrack()
        track.add(try SubtitleFile.loadDetailed(file).cues)
        return track
    }

    /// The syllables of a song do not bury the spoken line (two templates: \pos and \move, with the effects such lines carry).
    func testASongInPiecesDoesNotBuryTheSpokenLine() throws {
        for tag in ["\\an5\\pos(%d,60)\\fad(150,150)", "\\an5\\blur2\\move(%d,40,%d,60,0,200)\\k20", "\\org(%d,0)\\pos(%d,60)\\frz3"] {
            let song = Self.syllables.enumerated().map { index, text in
                "1,0:00:0\(index % 3).\(index % 10)0,0:00:08.00,Default,,0,0,0,fx,{" + tag.replacingOccurrences(of: "%d", with: String(100 + index * 40)) + "}" + text
            }
            let track = try track(["0,0:00:01.00,0:00:06.00,Default,,0,0,0,,We have to leave before sunrise."] + song)
            XCTAssertEqual(track.cues(at: 4).map(\.text), ["We have to leave before sunrise."], tag)
            XCTAssertEqual(track.all.count, 19, "nothing is thrown away: the transcript has every line")
        }
    }

    /// Two signs and two spoken lines, or one sign alone, are read as before.
    func testAFewSignsStay() throws {
        let spoken = ["0,0:00:01.00,0:00:06.00,Default,,0,0,0,,Where are we?", "0,0:00:01.10,0:00:06.00,Default,,0,0,0,,I have no idea."]
        let signs = ["0,0:00:01.20,0:00:06.00,Default,,0,0,0,,{\\an8\\pos(640,80)}Station", "0,0:00:01.30,0:00:06.00,Default,,0,0,0,,{\\pos(200,300)}Exit"]
        XCTAssertEqual(try track(spoken + signs).cues(at: 3).map(\.text), ["Where are we?", "I have no idea.", "Station", "Exit"])
        XCTAssertEqual(try track([signs[0]]).cues(at: 3).map(\.text), ["Station"])
    }

    /// While nobody speaks, a few placed lines (a page of messages on a phone) can still be read; a whole song in pieces cannot.
    func testPlacedLinesAloneAreShownWhileTheyCanBeRead() throws {
        func placed(_ count: Int) -> [String] { (0..<count).map { "0,0:00:01.\($0)0,0:00:06.00,Default,,0,0,0,,{\\pos(300,\(100 + $0 * 60))}Message \($0 + 1)" } }
        XCTAssertEqual(try track(placed(5)).cues(at: 3).count, 5)
        XCTAssertEqual(try track(placed(5) + ["0,0:00:02.00,0:00:04.00,Default,,0,0,0,,Look at this."]).cues(at: 3).map(\.text), ["Look at this."])
        XCTAssertEqual(try track(placed(8)).cues(at: 3), [])
    }

    /// Text that only looks like such a tag is text.
    func testOnlyRealTagsPlaceALine() {
        for (line, placed) in [("{\\pos(1,2)}Sign", true), ("{\\an8\\move(1,2,3,4)}Sign", true), ("{\\fad(1,1)}{\\org(1,2)}Sign", true), ("{\\an8}Top", false), ("\\pos(1,2) typed", false),
                               ("{\\k20}ki{\\k30}mi", false), ("{\\p1}m 0 0{\\p0}", false), ("Plain", false)] {
            XCTAssertEqual(SubtitleText.read(assLine: "0,0,Default,,0,0,0,," + line).isPlaced, placed, line)
        }
    }

    /// Many lines at once that nobody placed (a chorus of speakers at the bottom) are the dialogue: they all stay.
    func testManyUnplacedLinesStay() throws {
        let lines = (1...6).map { "0,0:00:01.\($0)0,0:00:06.00,Default,,0,0,0,,{\\i1}Speaker \($0){\\i0}" }
        XCTAssertEqual(try track(lines).cues(at: 3).count, 6)
    }
}
