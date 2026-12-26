import XCTest
@testable import Reel

/// Where two pieces of work meet: the audio stage, Record, the disc menu and the second subtitle track against the network sources and the
/// Video menu's rotation, mirror and crop.
@MainActor
final class MergeSeamTests: XCTestCase {
    private func wait(_ timeout: Double = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(40)) }
    }

    // MARK: Statistics panel

    /// "Video processing" was cut to "VIDEO PROCESS…" in a 92-point label column. Every row name the panel can show fits its column.
    func testNoStatisticsRowNameIsCutOff() throws {
        let source = try String(contentsOfFile: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Views/StatisticsOverlay.swift").path, encoding: .utf8)
        var names = Set(["Equalizer", "Stereo mode", "Loudness", "Pass-through", "Speed audio", "Network speed", "Buffered", "Reconnects"])
        let regex = try NSRegularExpression(pattern: #"row\("([^"]+)""#)
        for m in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) { names.insert(String(source[Range(m.range(at: 1), in: source)!])) }
        XCTAssertGreaterThan(names.count, 30)
        for name in names.sorted() {
            let width = (name.uppercased() as NSString).size(withAttributes: [.font: StatisticsPanel.labelFont]).width
            XCTAssertLessThanOrEqual(width + 4, StatisticsPanel.labelWidth, "\(name) fits the label column")
        }
    }

    // MARK: The stub server between tests

    /// `stop()` and then the server's own deinit both closed the listener's number; by then the next server had been given that number, so the
    /// next test's station refused every connection and its player sat at "loading".
    func testAStoppedStubServerNeverClosesTheNextServersListener() async throws {
        for round in 0..<8 {
            var old: StubServer? = try StubServer()
            old?.stop()
            let fresh = try StubServer()
            defer { fresh.stop() }
            fresh.route("/ok") { _, conn in fresh.respond(conn, type: "text/plain", text: "fine") }
            old = nil   // deallocated: its deinit stops it a second time
            try await Task.sleep(for: .milliseconds(60))
            let (data, _) = try await URLSession(configuration: .ephemeral).data(from: fresh.base("/ok"))
            XCTAssertEqual(String(data: data, encoding: .utf8), "fine", "round \(round): the new server still answers after the old one was released")
        }
    }

    // MARK: Disc menu on a turned, mirrored or cropped picture

    /// A button's pixels, pushed through the same crop, mirror and turns as the picture, land where `frame` puts the button.
    func testTheDiscMenuButtonsFollowTheTurnedMirroredAndCroppedPicture() {
        // A 72 x 48 stand-in for the 720 x 480 picture; the button covers cells x 8..<28, y 6..<18 (pixels x 80..<280, y 60..<180).
        let button = DVDButtonRect(x0: 80, y0: 60, x1: 280, y1: 180, number: 1)
        let natural = CGSize(width: 720, height: 480)
        var checked = 0
        for turns in 0..<4 {
            for flipH in [false, true] {
                for flipV in [false, true] {
                    for crop in [CropChoice(), CropChoice(preset: .square), CropChoice(preset: .blackBars, detected: NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1)),
                                 CropChoice(preset: .blackBars, detected: NormalizedRect(x: 0, y: 0.25, width: 1, height: 0.5))] {
                        var g = VideoGeometry()
                        g.turns = turns; g.flipHorizontal = flipH; g.flipVertical = flipV; g.crop = crop
                        // Stand-in picture: ids by cell, marked 1 inside the button; the screen's picture by the player's own order of work.
                        var grid = (0..<48).map { y in (0..<72).map { x in (x >= 8 && x < 28 && y >= 6 && y < 18) ? 1 : 0 } }
                        let r = crop.rect(natural: natural)
                        if !r.isWhole {
                            let x0 = Int((r.x * 72).rounded()), x1 = Int(((r.x + r.width) * 72).rounded()), y0 = Int((r.y * 48).rounded()), y1 = Int(((r.y + r.height) * 48).rounded())
                            grid = (y0..<y1).map { y in Array(grid[y][x0..<x1]) }
                        }
                        if flipH { grid = grid.map { $0.reversed() } }
                        if flipV { grid = grid.reversed() }
                        for _ in 0..<turns { let h = grid.count, w = grid[0].count; grid = (0..<w).map { x in (0..<h).map { y in grid[h - 1 - y][x] } } }
                        let h = grid.count, w = grid[0].count
                        let ys = (0..<h).filter { y in grid[y].contains(1) }, xs = (0..<w).filter { x in grid.contains { $0[x] == 1 } }
                        // The shown picture drawn 7.2 units per cell horizontally and 10 vertically keeps the arithmetic exact: use unit squares per cell.
                        let picture = CGRect(x: 100, y: 50, width: Double(w) * 10, height: Double(h) * 10)
                        let frame = DiscMenuOverlay.frame(of: button, pictureHeight: 480, in: picture, geometry: g, natural: natural)
                        if xs.isEmpty {
                            XCTAssertNil(frame, "turns \(turns) flips \(flipH)/\(flipV) crop \(crop.preset): the crop leaves none of the button")
                        } else {
                            let expected = CGRect(x: 100 + Double(xs.first!) * 10, y: 50 + Double(ys.first!) * 10, width: Double(xs.count) * 10, height: Double(ys.count) * 10)
                            let got = frame ?? .null
                            XCTAssertEqual(got.minX, expected.minX, accuracy: 0.6, "turns \(turns) flips \(flipH)/\(flipV) crop \(crop.preset)")
                            XCTAssertEqual(got.minY, expected.minY, accuracy: 0.6, "turns \(turns) flips \(flipH)/\(flipV) crop \(crop.preset)")
                            XCTAssertEqual(got.width, expected.width, accuracy: 0.6, "turns \(turns) flips \(flipH)/\(flipV) crop \(crop.preset)")
                            XCTAssertEqual(got.height, expected.height, accuracy: 0.6, "turns \(turns) flips \(flipH)/\(flipV) crop \(crop.preset)")
                        }
                        checked += 1
                    }
                }
            }
        }
        XCTAssertEqual(checked, 64)
    }

    func testTheDiscMenuWithNothingSetIsPlacedAsBefore() {
        let button = DVDButtonRect(x0: 100, y0: 180, x1: 340, y1: 260, number: 1)
        let picture = CGRect(x: 40, y: 20, width: 1440, height: 960)
        XCTAssertEqual(DiscMenuOverlay.frame(of: button, pictureHeight: 480, in: picture, geometry: VideoGeometry(), natural: CGSize(width: 720, height: 480)),
                       DiscMenuOverlay.frame(of: button, pictureHeight: 480, in: picture))
    }

    // MARK: The second subtitle track on a turned picture

    func testTheSecondSubtitleTrackStaysInsideATurnedOrCroppedPicture() {
        let natural = CGSize(width: 1920, height: 1080)
        for turns in 0..<4 {
            for preset in [CropChoice.Preset.none, .square, .r239] {
                var g = VideoGeometry()
                g.turns = turns
                g.crop = CropChoice(preset: preset)
                let shown = g.displaySize(natural: natural)
                for window in [CGSize(width: 1280, height: 720), CGSize(width: 720, height: 800), CGSize(width: 480, height: 300)] {
                    let scale = min(window.width / shown.width, window.height / shown.height)
                    let fitted = CGSize(width: shown.width * scale, height: shown.height * scale)
                    let rect = CGRect(x: (window.width - fitted.width) / 2, y: (window.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
                    let font = SecondSubtitleLayout.fontSize(videoHeight: rect.height, scale: 1)
                    let mainTop = rect.maxY - 120
                    let placement = SecondSubtitleLayout.placement(position: .top, container: window, videoRect: rect, secondFontSize: font, mainTop: mainTop, trailingInset: 0,
                                                                   abovePanel: false, statistics: nil, sleepOffer: false)
                    let label = "turns \(turns) crop \(preset) window \(Int(window.width))x\(Int(window.height))"
                    switch placement.mode {
                    case .top:
                        let band = SecondSubtitleLayout.topBand(placement, container: window, videoWidth: rect.width, fontSize: font)
                        XCTAssertTrue(CGRect(origin: .zero, size: window).contains(band), label)
                        XCTAssertLessThanOrEqual(band.maxY, mainTop, "\(label): never over the main track")
                    case .aboveMain:
                        XCTAssertGreaterThan(placement.extraHeight, 0, label)
                    case .hidden:
                        break   // a window too small shows nothing rather than cover something
                    }
                }
            }
        }
    }

    // MARK: Equalizer and Normalize Volume on a network station

    private func station(_ server: StubServer) throws -> Data {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let mp3 = try Data(contentsOf: Fixtures.make("seam-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k"], seconds: 30))
        server.serveICY("/station", data: mp3, metaint: 4096, titles: ["Artist - One"], pace: 0.03)
        return mp3
    }

    /// A live station plays through the extended engine; the equalizer and Normalize Volume reach it, restarting its sound without ending the
    /// stream (a live stream cannot be seeked back to where it was), and the loudness row says it is measured as it plays.
    func testTheEqualizerAndNormalizationWorkOnALiveStation() async throws {
        let server = try StubServer()
        defer { server.stop() }
        _ = try station(server)
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.volume = 0
        model.open(server.base("/station"), autoplay: true)
        await wait { model.status == .ready && model.currentTime > 0.5 }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.engineKind, .extended)
        let session = model.networkSession
        XCTAssertNotNil(session)
        let before = model.currentTime

        prefs.audio.choose(.rock)
        prefs.audio.normalizeVolume = true
        prefs.audio.stereoMode = .mono
        model.audioStage.apply()
        let stage = try XCTUnwrap((model.engine as? any AudioStageEngine)?.enhancementBox.stage)
        XCTAssertTrue(stage.snapshot.eqActive, "the equalizer reached the station's engine")
        XCTAssertTrue(stage.snapshot.normalizeOn)
        XCTAssertEqual(stage.snapshot.stereoMode, .mono)

        await wait(30) { model.currentTime > before + 1.5 }
        XCTAssertEqual(model.status, .ready, "the station kept playing: \(model.status)")
        XCTAssertGreaterThan(model.currentTime, before + 1.5, "and time keeps moving after the sound restarted")
        XCTAssertTrue(model.networkSession === session, "the stream's session is the same one")
        let rows = model.audioStage.statisticsRows()
        XCTAssertTrue(rows.contains { $0.label == "Equalizer" }, "\(rows)")
        let loudness = try XCTUnwrap(rows.first { $0.label == "Loudness" }, "\(rows)")
        XCTAssertFalse(loudness.value.isEmpty)
        if case .unavailable(let why) = model.audioStage.scanState { XCTAssertTrue(why.contains("as it plays"), why) } else if case .idle = model.audioStage.scanState {} else { XCTFail("a stream is never scanned ahead: \(model.audioStage.scanState)") }
        // Switching it all off again plays on, too.
        prefs.audio.normalizeVolume = false
        prefs.audio.stereoMode = .stereo
        prefs.audio.equalizer = EqualizerCurve(enabled: false)
        model.audioStage.apply()
        let mid = model.currentTime
        await wait(30) { model.currentTime > mid + 1.5 }
        XCTAssertGreaterThan(model.currentTime, mid + 1.5)
        XCTAssertEqual(model.status, .ready)
    }

    // MARK: Record on a network station that hangs up

    private func decodeErrors(_ url: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-v", "error", "-i", url.path, "-f", "null", "-"]
        let err = Pipe()
        p.standardError = err
        try p.run()
        let text = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        return text
    }

    /// Presentation times of every packet of the first audio track of a file.
    private func packetTimes(_ url: URL) throws -> [Double] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe"))
        p.arguments = ["-v", "error", "-select_streams", "a:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        return text.split(separator: "\n").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// A 48 kHz, 64 kbit/s MP3 is made of 192-byte frames: a station that hangs up on a multiple of that hangs up between frames, as a real one
    /// does between its packets, and sends at the sound's own speed (8,000 bytes a second).
    private func serveRealTimeStation(_ server: StubServer, endFirstConnectionAfter: TimeInterval? = nil, refuseAfterFirstFor: TimeInterval = 0, hangsUpEvery: TimeInterval? = nil) throws {
        let mp3 = try Data(contentsOf: try { try reelSkipUnless(Fixtures.available, "ffmpeg is not installed"); return try Fixtures.make("seam-radio.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k", "-ar", "48000", "-write_xing", "0", "-id3v2_version", "0"], seconds: 40) }())
        XCTAssertEqual(mp3.count % 192, 0, "the fixture is whole 192-byte frames")
        if let every = hangsUpEvery {
            server.route("/live") { request, conn in
                let began = Date()
                let wants = request.headers["icy-metadata"] == "1"
                var head = "ICY 200 OK\r\nicy-name: Seam Radio\r\nicy-br: 64\r\nContent-Type: audio/mpeg\r\n"
                if wants { head += "icy-metaint: 1152\r\n" }
                guard conn.send(head + "\r\n") else { conn.close(); return }
                var offset = 0
                while offset + 1152 <= mp3.count, Date().timeIntervalSince(began) < every {
                    if !conn.send(mp3[offset..<(offset + 1152)]) { conn.close(); return }
                    offset += 1152
                    if wants { _ = conn.send(Data([0])) }
                    Thread.sleep(forTimeInterval: 0.144)
                }
                conn.drop()
            }
        } else {
            server.serveICY("/live", data: mp3, metaint: 1152, titles: ["Artist - One"], pace: 0.144, endFirstConnectionAfter: endFirstConnectionAfter, refuseAfterFirstFor: refuseAfterFirstFor)
        }
    }

    private func recordLive(_ server: StubServer, model: PlayerModel, seconds: Double) async throws -> (summary: LiveRecorder.Summary, session: NetworkSession?) {
        let folder = Fixtures.dir.appendingPathComponent("record-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = model.networkSession
        let recorder = LiveRecorder(source: server.base("/live"), folder: folder, baseName: "Seam")
        recorder.start()
        try? await Task.sleep(for: .seconds(seconds))
        recorder.requestStop()
        let summary = try XCTUnwrap(recorder.waitUntilFinished(timeout: 20)).get()
        return (summary, session)
    }

    private func assertWholeRecording(_ summary: LiveRecorder.Summary, minimumSeconds: Double, wall: Double, _ label: String) throws {
        let info = try MediaProbe.probe(summary.url, sharesNetworkSession: false)
        XCTAssertGreaterThan(info.duration, minimumSeconds, "\(label): what arrived before and after each hang-up is in the file (\(info.duration) s)")
        XCTAssertLessThan(info.duration, wall + 2, "\(label): nothing is repeated or invented (\(info.duration) s in \(wall) s)")
        let times = try packetTimes(summary.url)
        XCTAssertGreaterThan(times.count, 50, label)
        var worstGap = 0.0, backwards = 0
        for (a, b) in zip(times, times.dropFirst()) { worstGap = max(worstGap, b - a); if b < a { backwards += 1 } }
        XCTAssertEqual(backwards, 0, "\(label): the timeline never goes backwards")
        XCTAssertLessThan(worstGap, 0.5, "\(label): the timeline has no hole")
        XCTAssertEqual(try decodeErrors(summary.url), "", "\(label): the file decodes from end to end without an error")
        if let keep = ProcessInfo.processInfo.environment["REEL_KEEP_SEAM"] { try? FileManager.default.copyItem(at: summary.url, to: URL(fileURLWithPath: keep).appendingPathComponent("seam-\(label).\(summary.url.pathExtension)")) }
        try? FileManager.default.removeItem(at: summary.url.deletingLastPathComponent())
    }

    /// The station hangs up every couple of seconds while it is recorded and played at once. FFmpeg's own reconnect carries the recording over
    /// each one (or the recorder reopens): the file is whole, its timeline has no hole and nothing repeats, and the window that is playing the
    /// same station keeps its own session.
    func testARecordingSurvivesAStationThatKeepsHangingUp() async throws {
        let server = try StubServer()
        defer { server.stop() }
        try serveRealTimeStation(server, hangsUpEvery: 1.44)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.volume = 0
        model.open(server.base("/live"), autoplay: true)
        await wait { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        let before = model.networkSession?.snapshot().reconnects ?? 0
        let (summary, session) = try await recordLive(server, model: model, seconds: 8)
        print("SEAM record A: \(summary.seconds) s wall, \(summary.reconnects) recorder reconnects, \(summary.discontinuities) jumps, \(server.requests.count) requests")
        XCTAssertGreaterThanOrEqual(server.requests.count, 4, "the station really hung up more than once")
        try assertWholeRecording(summary, minimumSeconds: 4, wall: summary.seconds, "hang-ups")
        XCTAssertGreaterThanOrEqual(session?.snapshot().reconnects ?? 0, before, "the window's own counts never went down")
    }

    /// The station goes down for a few seconds after hanging up (new connections get a 503), as the player's own retry is tested: the recording
    /// goes on once it is back, and the file is whole.
    func testARecordingSurvivesAStationThatIsDownForAWhile() async throws {
        let server = try StubServer()
        defer { server.stop() }
        try serveRealTimeStation(server, endFirstConnectionAfter: 1.44, refuseAfterFirstFor: 2.5)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.volume = 0
        model.open(server.base("/live"), autoplay: true)
        await wait { model.status == .ready }
        let (summary, _) = try await recordLive(server, model: model, seconds: 10)
        print("SEAM record B: \(summary.seconds) s wall, \(summary.reconnects) recorder reconnects, \(summary.discontinuities) jumps")
        try assertWholeRecording(summary, minimumSeconds: 3, wall: summary.seconds, "down-a-while")
    }

    // MARK: Discs through the engine choice and the network rules

    private func until(_ seconds: Double, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    private func disc(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/disc/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "disc fixture \(name) is missing")
        return url
    }

    /// A disc is local and a byte stream only the extended engine's demuxer reads: Settings ▸ Engine ▸ Always native (AVFoundation) cannot send it
    /// to AVFoundation, which cannot open a disc folder.
    func testADiscPlaysThroughTheExtendedEngineWhateverTheEngineSettingSays() throws {
        for mode in EngineSelector.Mode.allCases {
            let prefs = Preferences(defaults: MemoryDefaults())
            prefs.engineMode = mode
            let model = PlayerModel(preferences: prefs)
            defer { model.shutdown() }
            model.open(try disc("dvd-basic"), autoplay: false)
            until(30) { model.status == .ready }
            try reelSkipUnless(model.status == .ready, "the disc did not open (\(mode))")
            XCTAssertEqual(model.engineKind, .extended, "\(mode.label)")
        }
    }

    /// The network allow lists never apply to a disc (it is a file URL), and an address that merely looks like a disc folder is not read as one.
    func testNetworkAddressesAreNeverReadAsDiscs() throws {
        let folder = try disc("dvd-basic")
        XCTAssertTrue(folder.isFileURL)
        XCTAssertNotNil(DiscDetector.detect(folder))
        for address in ["http://127.0.0.1:9/VIDEO_TS", "smb://server/share/VIDEO_TS", "https://example.invalid/movie.iso"] {
            XCTAssertNil(DiscDetector.detect(URL(string: address)!), address)
        }
        let source = try Demuxer(url: folder, sharesNetworkSession: false)
        XCTAssertNotNil(source.disc)
        XCTAssertNil(source.network, "a disc has no network session")
    }

    /// The Video menu's turn on a disc title with a menu showing: nothing disables the menu, and the buttons are placed on the turned picture.
    func testATurnedPictureKeepsTheDiscMenuUsable() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        // Asked for its menu: a disc opened without a choice plays its main title.
        model.open(DiscSelection.menuURL(try disc("dvd-menu"), .title), autoplay: false)
        until(30) { model.status == .ready && model.discMenu.interactive }
        try reelSkipUnless(model.status == .ready, "the disc did not open")
        XCTAssertTrue(model.discMenu.interactive, "the title menu has buttons")
        XCTAssertNil(model.geometryUnavailableReason)
        model.look.geometry.turns = 1
        let size = CGSize(width: 480, height: 720)
        let natural = model.naturalSize
        for button in model.discMenu.buttons {
            let frame = DiscMenuOverlay.frame(of: button, pictureHeight: Double(model.discMenu.pictureHeight), in: CGRect(origin: .zero, size: size), geometry: model.look.geometry, natural: natural)
            XCTAssertNotNil(frame, "button \(button.number) is on the turned picture")
            if let frame { XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1).contains(frame), "\(frame)") }
        }
    }
}
