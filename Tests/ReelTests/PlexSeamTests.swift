import AVFoundation
import MediaPlayer
import XCTest
@testable import Reel

/// Lane PX-SEAM: the hooks between the player and a source of titles. With a source each does what the plan says; for a file and a web address none does anything.
/// The row numbers are those of PLAN.md 3.2.
@MainActor
final class PlexSeamTests: XCTestCase {
    private var px: PXSeam!

    override func setUp() { px = PXSeam() }
    override func tearDown() {
        px.end()
        px = nil
        PlexFeature.forced = nil
    }

    private let file = URL(fileURLWithPath: "/Films/Harbor.Street.S01E02.mkv")
    private let web = URL(string: "https://media.example.com/films/evening.mkv?token=abc")!

    // MARK: Files and web addresses: nothing (all rows with "+")

    func testAFileAndAWebAddressAreAskedNothing() {
        for url in [file, web, URL(string: "rtsp://10.0.0.5/camera")!, URL(string: "http://127.0.0.1:1/0")!] {
            XCTAssertFalse(url.isSourceItem)
            XCTAssertNil(SourceItems.provider(for: url))
            XCTAssertNil(SourceItems.openable(url))
            XCTAssertEqual(SourceItems.addressForSystem(url), url)
            XCTAssertEqual(url.shownName, url.lastPathComponent)
            XCTAssertEqual(url.shownFileName, url.lastPathComponent)
            XCTAssertEqual(url.shownStem, url.deletingPathExtension().lastPathComponent)
            XCTAssertEqual(url.fileStem, url.deletingPathExtension().lastPathComponent)
            XCTAssertEqual("\(NetworkSource.decisionToOpen(url))", "\(NetworkSource.decision(for: url))")
        }
        XCTAssertEqual(px.source.calls, [])
    }

    /// The whole list for libavformat, in its order, as 1.1.1 gave it.
    func testTheOptionsForAWebAddressAreThoseOf111() throws {
        guard case .allowed(let entry) = NetworkSource.decision(for: web) else { return XCTFail("the web is not allowed") }
        let list = NetworkOptions.pairs(for: web, entry: entry, mode: .normal, useSystemProxy: true, proxy: "http://127.0.0.1:9")
        XCTAssertEqual(list.map(\.0).filter { !["probesize", "analyzeduration"].contains($0) },
                       ["protocol_whitelist", "rw_timeout", "timeout", "reconnect", "reconnect_streamed", "reconnect_delay_max", "reconnect_max_retries", "reconnect_delay_total_max",
                        "max_redirects", "multiple_requests", "user_agent", "http_proxy"])
        let values = Dictionary(uniqueKeysWithValues: list)
        XCTAssertEqual(values["max_redirects"], "5")
        XCTAssertTrue(values["protocol_whitelist"]?.contains("crypto") == true, "\(values)")
    }

    func testThePlacesOfFilesAndWebAddressesAreKeptAsBefore() {
        let preferences = Preferences(defaults: MemoryDefaults())
        for url in [file, web] {
            preferences.savePosition(120, for: url, duration: 3_000)
            XCTAssertEqual(preferences.savedPosition(for: url), 120)
        }
        XCTAssertEqual(px.source.calls, [])
    }

    func testAFileAndAStreamPlayWithoutTheSourceBeingAsked() throws {
        let file = try PXSeam.fixture("chapters-titled.mkv"), server = try px.server()
        server.serve("/films/evening.mkv", data: try Data(contentsOf: file), StubServer.FileBehavior(contentType: "video/x-matroska", chunk: 65_536))
        for url in [file, server.base("/films/evening.mkv")] {
            let model = px.player()
            model.preferences.savePosition(20, for: url, duration: 40)
            XCTAssertTrue(px.play(url, in: model), "\(String(describing: PXSeam.failure(model)))")
            XCTAssertGreaterThan(model.currentTime, 19.5, "the place of a file is Reel's own")
            XCTAssertEqual(model.title, url.deletingPathExtension().lastPathComponent)
            XCTAssertEqual(model.chapters.count, 6)
            XCTAssertNil(model.sourceProvider)
            XCTAssertNil(model.fromSourceReason)
            XCTAssertTrue(model.sourceRows.isEmpty)
            model.pause()
            model.close()
        }
        XCTAssertEqual(px.source.calls, [])
        XCTAssertEqual(px.source.events, [])
    }

    // MARK: From outside (row 1)

    /// Also with a source that could open it: a title is opened from Reel's own window and from nowhere else.
    func testATitleIsRefusedFromALinkAPlaylistTheClipboardAndTheCommandLine() async throws {
        try px.offer()
        try await px.source.prepare(PXSeam.film, again: false, interrupt: IOInterruptToken())
        XCTAssertNotNil(SourceItems.openable(PXSeam.film), "this test shows nothing")
        let text = PXSeam.film.absoluteString
        if case .allowed = NetworkSource.decision(for: PXSeam.film) { XCTFail("the list of protocols takes it") }
        for policy in [OpenRequest.Policy.automation, .link] {
            if case .success = OpenRequest.resolve(text, policy: policy) { XCTFail("\(policy)") }
        }
        let link = "reel://play?url=" + (text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text)
        if case .success = ReelLink.parse(try XCTUnwrap(URL(string: link))) { XCTFail("a reel:// link carried it") }
        let copied = ClipboardOpen.classify(text, fileExists: { _ in false })
        if case .stream = copied { XCTFail("the clipboard: \(copied)") }
        XCTAssertThrowsError(try LaunchParser.parse([text], workingDirectory: "/work", exists: { _ in false }, stdin: { "" }))
        for remote in [false, true] {
            let list = try? PlaylistFile.parse(Data("#EXTM3U\n#EXTINF:10,A film\n\(text)\n".utf8), fileExtension: "m3u8", base: URL(fileURLWithPath: "/Films"), remote: remote, exists: { _ in true })
            XCTAssertEqual(list?.entries.compactMap(\.url).filter(\.isSourceItem) ?? [], [], "a playlist file")
        }
    }

    func testOneTitleHasOneAddressAndEverythingElseIsNone() {
        let address = PlexItemAddress(server: PlexServerKey(machineIdentifier: "m"), item: PlexItemID("../a b?c#d%00://x")!, part: 2)
        XCTAssertEqual(PlexItemAddress(address.url), address, "what is in a ratingKey stays in its place: \(address.url)")
        XCTAssertEqual(address.url.pathComponents.count, 3)
        let key = PlexServerKey(machineIdentifier: "m").raw
        for bad in ["reelplex://\(key)/1", "reelplex://\(key)/1/0/0", "reelplex://\(key)/1/0?x=1", "reelplex://\(key)/1/0#t", "reelplex://u@\(key)/1/0", "reelplex://\(key):80/1/0", "reelplex://\(key)/1/00",
                    "reelplex://\(key)//0", "reelplex://\(key.uppercased())x/1/0", "reelplex://short/1/0", "https://\(key)/1/0"] {
            XCTAssertNil(URL(string: bad).flatMap(PlexItemAddress.init), bad)
        }
    }

    // MARK: Opening (rows 2, 3, 4, 5, 6, 26)

    func testATitleIsPreparedFirstAndOpenedAtItsRealAddress() throws {
        let server = try px.offer()
        let model = px.player()
        XCTAssertNil(SourceItems.openable(PXSeam.film), "nothing is known before it is prepared")
        XCTAssertTrue(px.play(in: model), "\(String(describing: PXSeam.failure(model)))")
        XCTAssertEqual(px.source.calls.first, "prepare")
        XCTAssertEqual(server.requests.first?.query["X-Plex-Token"], PXSeam.token)
        XCTAssertEqual(server.requests.first?.headers["user-agent"], "Reel", "it says what it is")
        XCTAssertEqual(model.url, PXSeam.film, "the player holds the address without access data")
        XCTAssertEqual(NetworkSource.address(for: PXSeam.film), PXSeam.address(on: server).absoluteString)
    }

    func testTheOptionsForATitle() throws {
        px.source.offer(PXSeam.film, .init(media: OpenableMedia(url: URL(string: "https://127.0.0.1:1/0")!, certificateFile: "/tmp/chain.pem")))
        let done = expectation(description: "prepared")
        Task { try? await px.source.prepare(PXSeam.film, again: false, interrupt: IOInterruptToken()); done.fulfill() }
        wait(for: [done], timeout: 5)
        guard case .allowed(let entry) = NetworkSource.decisionToOpen(PXSeam.film) else { return XCTFail("not allowed") }
        let values = Dictionary(uniqueKeysWithValues: NetworkOptions.pairs(for: PXSeam.film, entry: entry, mode: .normal, useSystemProxy: false))
        XCTAssertEqual(values["max_redirects"], "0")
        XCTAssertEqual(values["tls_verify"], "1")
        XCTAssertEqual(values["ca_file"], "/tmp/chain.pem")
        XCTAssertEqual(values["protocol_whitelist"], "http,https,tls,tcp", "one file, never a list of parts")
    }

    /// 0 means "none" to FFmpeg: the address the server sends one to is never asked, so no token travels.
    func testARedirectIsNotFollowed() throws {
        let stranger = try px.server(), server = try px.server()
        stranger.serve("/", data: try Data(contentsOf: PXSeam.fixture("chapters-titled.mkv")))
        server.route("/library") { _, conn in server.respond(conn, status: "302 Found", type: "text/plain", text: "", extra: "Location: \(stranger.base("/film.mkv?X-Plex-Token=\(PXSeam.token)").absoluteString)\r\n") }
        px.source.offer(PXSeam.film, .init(media: OpenableMedia(url: PXSeam.address(on: server)), name: PXSeam.title))
        for mode in [EngineSelector.Mode.extended, .automatic] {
            let model = px.player(mode)
            XCTAssertFalse(px.play(in: model))
            XCTAssertNotNil(PXSeam.failure(model))
        }
        XCTAssertGreaterThan(server.requests.count, 0)
        XCTAssertEqual(stranger.requests.count, 0, "the stranger was asked: \(stranger.requests.map(\.path))")
    }

    /// A list of parts can name other hosts, and FFmpeg gives those none of Reel's options.
    func testAListOfPartsInPlaceOfTheFilmIsRefusedAndNoPartIsAsked() throws {
        let stranger = try px.server(), server = try px.server()
        let list = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n\(stranger.base("/p0.ts").absoluteString)\n#EXT-X-ENDLIST\n"
        server.route("/library") { _, conn in server.respond(conn, type: "application/vnd.apple.mpegurl", text: list) }
        px.source.offer(PXSeam.film, .init(media: OpenableMedia(url: PXSeam.address(on: server)), name: PXSeam.title))
        for mode in [EngineSelector.Mode.extended, .automatic] {
            let model = px.player(mode)
            XCTAssertFalse(px.play(in: model))
            XCTAssertNotNil(PXSeam.failure(model))
        }
        XCTAssertEqual(stranger.requests.count, 0, "a part was asked for: \(stranger.requests.map(\.path))")
    }

    func testAnMP4GoesToTheSystemPlayerUnlessItsSourceSaysNo() throws {
        for needsExtended in [false, true] {
            let server = try px.offer(file: "chapters-titled.mp4", needsExtendedEngine: needsExtended)
            try px.serveExactly("chapters-titled.mp4", on: server)
            let model = px.player(.automatic)
            XCTAssertTrue(px.play(in: model), "\(needsExtended): \(String(describing: PXSeam.failure(model)))")
            XCTAssertEqual(model.engineKind, needsExtended ? .extended : .native, "\(server.requests.map { ($0.headers["user-agent"] ?? "-", $0.headers["range"] ?? "-") })")
            if let engine = model.engine as? NativeEngine {
                XCTAssertEqual((engine.player.currentItem?.asset as? AVURLAsset)?.url, PXSeam.address(on: server))
                XCTAssertFalse(engine.player.allowsExternalPlayback, "a receiver would get the address with its access data")
            }
            model.close()
        }
    }

    /// After "no" the system player must not ask again: it follows a redirect (to a film it can play, here) and judges certificates by rules of its own.
    func testTheSystemPlayerIsNoLastTryAfterARefusal() throws {
        let server = try px.server(), other = try px.server()
        try px.serveExactly("chapters-titled.mp4", on: other)
        let elsewhere = other.base("/library/film.mp4")
        server.route("/library") { [server] _, conn in server.respond(conn, status: "302 Found", type: "text/plain", text: "", extra: "Location: \(elsewhere.absoluteString)\r\n") }
        px.source.offer(PXSeam.film, .init(media: OpenableMedia(url: PXSeam.address(on: server)), name: PXSeam.title))
        let model = px.player(.automatic)
        XCTAssertFalse(px.play(in: model), "\(model.engineKind as Any)")
        XCTAssertEqual(other.requests.count, 0, "it went where the server sent it")
        XCTAssertGreaterThan(server.requests.count, 0)
        XCTAssertTrue(server.requests.allSatisfy { $0.headers["user-agent"] == "Reel" }, "\(server.requests.compactMap { $0.headers["user-agent"] })")
        XCTAssertTrue(PlayerModel.isContentFailure(FFmpegError(NetworkError.invalidData, "x")))
        for code in [NetworkError.unauthorized, NetworkError.server, NetworkError.protocolNotFound, -5] { XCTAssertFalse(PlayerModel.isContentFailure(FFmpegError(code, "x")), "\(code)") }
        XCTAssertFalse(PlayerModel.isContentFailure(PlexError.gone))
    }

    func testWhatThePreparationThrowsIsAFailedOpen() throws {
        try px.offer()
        px.source.refuse(with: PlexError.unreachable(server: "Den Server"))
        let model = px.player()
        XCTAssertFalse(px.play(in: model))
        XCTAssertEqual(PXSeam.failure(model), "Den Server does not answer. It may be asleep.")
        XCTAssertEqual(px.source.failures.count, 1)
        // Try Again asks anew.
        px.source.refuse(with: nil)
        XCTAssertTrue(model.retryFailedOpen())
        K6.spin(15) { model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }

    /// Closing while the server is asked: nothing opens afterwards.
    func testClosingDuringThePreparation() throws {
        let server = try px.offer()
        px.source.takesTime(1)
        let model = px.player()
        model.open(PXSeam.film)
        K6.spin(0.3)
        let began = Date()
        model.close()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.3, "closing waited for the server")
        K6.spin(1.5)
        XCTAssertNil(model.url)
        XCTAssertEqual(server.requests.count, 0)
    }

    // MARK: Where a film starts (rows 9, 25, 30)

    func testAFilmStartsAtThePlaceThatIsKnownAfterThePreparation() throws {
        try px.offer(place: 8)
        // Another device moved the place while this one was asking.
        px.source.whilePreparing { [source = px.source] url, _ in source.change(url) { $0.place = 21 } }
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        XCTAssertGreaterThan(model.currentTime, 20.5, "it did not start at the place the server has now")
        XCTAssertLessThan(model.currentTime, 26)
        XCTAssertEqual(px.source.calls.filter { $0 == "prepare" || $0 == "resumePlace" }, ["prepare", "resumePlace"])
    }

    func testFromTheBeginningStartsAtTheBeginning() throws {
        try px.offer(place: nil)
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        XCTAssertLessThan(model.currentTime, 5)
    }

    func testTheSettingForFilesDoesNotOverruleWhatWasAskedFor() throws {
        try px.offer(place: 21)
        let model = px.player()
        model.preferences.resumePlayback = false
        XCTAssertTrue(px.play(in: model))
        XCTAssertGreaterThan(model.currentTime, 20.5)
    }

    func testReelKeepsNoPlaceOfATitle() throws {
        try px.offer(place: 21)
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        model.pause()
        model.close()
        XCTAssertTrue(model.preferences.resumePoints().isEmpty)
        model.preferences.savePosition(30, for: PXSeam.film, duration: 40)
        XCTAssertTrue(model.preferences.resumePoints().isEmpty)
        XCTAssertEqual(model.preferences.savedPosition(for: PXSeam.film), 21, "a list may show what the source knows")
    }

    // MARK: Failures (rows 7, 27)

    func testACardOfTheSourceEndsIt() throws {
        try px.offer()
        px.source.refuse(with: PlexError.refused(code: 4_000, serverSays: "Playback was refused."))
        px.source.answer { _ in .card }
        px.source.show(card: SourceCard(heading: "The server does not play this film", text: "Playback was refused.", button: "Another Version"))
        let model = px.player()
        XCTAssertFalse(px.play(in: model))
        XCTAssertEqual(PXSeam.failure(model), "Playback was refused.")
        XCTAssertFalse(model.networkPlayback.isAwaitingRetry)
        XCTAssertEqual(model.sourceCard(for: PXSeam.failure(model) ?? "")?.heading, "The server does not play this film")
        XCTAssertEqual(px.source.calls.filter { $0.hasPrefix("prepare") }, ["prepare"])
    }

    /// The server goes away in the middle and is back at another address with another token: the film goes on where it was.
    func testTryAgainPreparesAnewAndGoesOnAtTheSamePlace() throws {
        let slow = StubServer.FileBehavior(chunk: 16_384, pace: 0.25)
        let first = try px.offer(place: 12, slow)
        px.source.answer { _ in .tryAgain }
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        let second = try px.server()
        second.serve("/library/parts/0/1700000000/0", data: try Data(contentsOf: PXSeam.fixture("chapters-titled.mkv")), StubServer.FileBehavior(contentType: "video/x-matroska", chunk: 65_536))
        let moved = second.base("/library/parts/0/1700000000/0?X-Plex-Token=STAND-IN-TOKEN-2")
        px.source.change(PXSeam.film) { $0.media = OpenableMedia(url: moved); $0.place = 3 }   // (what the server has now is older than what is on the screen)
        first.stop()
        K6.spin(60) { px.source.calls.contains("prepare again") && model.isPlaying && second.requests.count > 0 }
        XCTAssertTrue(model.isPlaying, "\(model.status), \(model.hud?.text ?? "-")")
        XCTAssertGreaterThan(model.currentTime, 12, "it began anew")
        XCTAssertEqual(second.requests.first?.query["X-Plex-Token"], "STAND-IN-TOKEN-2")
        XCTAssertEqual(px.source.calls.filter { $0 == "resumePlace" }.count, 1, "the place of the film on the screen is not asked for")
        guard let broke = px.source.events.firstIndex(where: { if case .failed(let place) = $0 { place > 12 } else { false } }) else { return XCTFail("\(px.source.events)") }
        XCTAssertTrue(px.source.events[broke...].contains(.opening) && px.source.events[broke...].contains(.ready), "\(px.source.events)")
        XCTAssertFalse(px.source.events.contains { if case .closed = $0 { true } else { false } }, "a break is no leaving")
    }

    /// The server restarts and wants a new token in the middle of a film. In 1.1.1 a 401 opened the sheet for a name and a password; a plain "no" would end the film.
    func testATokenThatEndsInTheMiddleOfAFilmIsRenewedAndTheFilmGoesOn() throws {
        let server = try px.offer(place: 12), data = try Data(contentsOf: PXSeam.fixture("chapters-titled.mkv")), old = StubServer.Box(true)
        server.route("/library") { [server] request, conn in
            let good = old.value ? PXSeam.token : "STAND-IN-TOKEN-2"
            guard request.query["X-Plex-Token"] == good else { server.respond(conn, status: "401 Unauthorized", type: "text/plain", text: "no", extra: "WWW-Authenticate: Basic realm=\"x\"\r\n"); return }
            let from = request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0
            conn.send("HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\nAccept-Ranges: bytes\r\nContent-Length: \(data.count - from)\r\nContent-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\nConnection: close\r\n\r\n")
            var at = from
            while at < data.count {
                if good == PXSeam.token, !old.value { conn.drop(); return }
                guard conn.send(data[at..<min(data.count, at + 16_384)]) else { break }
                at += 16_384
                if good == PXSeam.token { Thread.sleep(forTimeInterval: 0.25) }
            }
            conn.close()
        }
        px.source.answer { ($0 as? FFmpegError)?.code == NetworkError.unauthorized ? .tryAgain : .ordinary }
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        // The first preparation still finds the old token (the break itself says nothing about it: `PlainFailure`); the open then says 401.
        let renewed = PXSeam.address(on: server, token: "STAND-IN-TOKEN-2"), again = StubServer.Counter()
        px.source.whilePreparing { [source = px.source] url, isAgain in
            if isAgain, again.next() == 2 { source.change(url) { $0.media = OpenableMedia(url: renewed) } }
        }
        old.value = false
        K6.spin(60) { again.value >= 2 && model.isPlaying }
        XCTAssertTrue(px.source.failures.contains { ($0 as? FFmpegError)?.code == NetworkError.unauthorized }, "this test shows nothing: \(px.source.failures)")
        XCTAssertTrue(again.value == 2 && model.isPlaying, "\(again.value) \(model.status), \(model.hud?.text ?? "-")")
        XCTAssertGreaterThan(model.currentTime, 12)
        XCTAssertFalse(model.isPresentingSheet)
    }

    /// 401 in an answer that the source leaves to Reel: no sheet for a name and a password, whose words would go to nobody.
    func testNoLoginSheetForATitle() throws {
        let server = try px.server()
        server.route("/library") { _, conn in server.respond(conn, status: "401 Unauthorized", type: "text/plain", text: "no", extra: "WWW-Authenticate: Basic realm=\"x\"\r\n") }
        px.source.offer(PXSeam.film, .init(media: OpenableMedia(url: PXSeam.address(on: server)), name: PXSeam.title))
        let model = px.player()
        var asked = false
        NetworkLoginSheet.testAnswer = { _, _ in asked = true; return nil }   // (the real sheet would wait for somebody)
        defer { NetworkLoginSheet.testAnswer = nil }
        XCTAssertFalse(px.play(in: model))
        XCTAssertFalse(asked, "the sheet for a name and a password")
        XCTAssertEqual(PXSeam.failure(model), "The server did not accept the sign-in")
        XCTAssertFalse(model.isPresentingSheet)
        XCTAssertEqual(px.source.failures.compactMap { ($0 as? FFmpegError)?.code }, [NetworkError.unauthorized], "the source is told the code first")
    }

    func testWithoutACardOfTheSourceReelSaysWhatItCanWithTheNameAndNoAddress() throws {
        let server = try px.offer()
        server.stop()
        let model = px.player()
        XCTAssertFalse(px.play(in: model))
        let card = try XCTUnwrap(model.sourceCard(for: PXSeam.failure(model) ?? ""))
        XCTAssertEqual(card.heading, "“\(PXSeam.title)” cannot be played right now")
        XCTAssertEqual(card.button, "Try Again")
        for text in [card.heading, card.text, PXSeam.failure(model) ?? ""] { assertClean(text) }
    }

    func testTheCurtainIsTheSourcesPictureAndOnlyForATitle() throws {
        try px.offer()
        let picture = try XCTUnwrap(PlexSamplePictures.picture("wide", size: (320, 180)))
        px.source.show(curtain: picture)
        px.source.takesTime(0.5)
        let model = px.player()
        XCTAssertNil(model.sourceCurtain)
        model.open(PXSeam.film)
        XCTAssertTrue(model.sourceCurtain === picture)
        XCTAssertFalse(model.sourceAnswered, "the line under the spinner: asking the server")
        K6.spin(15) { model.isPlaying }
        XCTAssertTrue(model.sourceAnswered)
        model.open(try PXSeam.fixture("chapters-titled.mkv"))
        XCTAssertNil(model.sourceCurtain)
    }

    // MARK: Names (rows 8, 13, 28)

    /// The film's file is called "0" and its server is a hash: neither is shown anywhere.
    private func assertClean(_ text: String, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.isEmpty, what, file: file, line: line)
        XCTAssertFalse(text.contains(PXSeam.serverKey), "\(what): the server's hash is shown: \(text)", file: file, line: line)
        XCTAssertFalse(text.contains("4711") || text.contains("reelplex"), "\(what): the address is shown: \(text)", file: file, line: line)
        XCTAssertFalse(text.split(whereSeparator: { " “”\"'\n:,".contains($0) }).contains { $0 == "0" || $0.hasPrefix("0.") && $0.dropFirst(2).allSatisfy(\.isLetter) }, "\(what): it is called 0: \(text)", file: file, line: line)
        XCTAssertFalse(text.contains("STAND-IN-TOKEN"), "\(what): the token is shown: \(text)", file: file, line: line)
    }

    func testATitleIsCalledByItsNameEverywhere() throws {
        for name in [PXSeam.title, nil] {
            try px.offer(name: name)
            let wanted = name ?? "Video from your server"
            let model = px.player()
            XCTAssertTrue(px.play(in: model))
            let info = try XCTUnwrap(model.info)
            let json = String(data: try MediaInfoReport.json(info: info, details: nil, engine: nil, decoding: nil, hardware: nil, speed: nil), encoding: .utf8) ?? ""
            for (what, text) in [("window", model.title), ("row of the list", PlaylistText.title(for: PXSeam.film)), ("scripts", ExternalControl.snapshot(of: model).title), ("Media Info", info.displayTitle),
                                 ("a file's name", PXSeam.film.fileStem), ("the name to look subtitles up", PXSeam.film.shownFileName),
                                 ("Now Playing", NowPlayingController.info(for: model, artwork: nil)[MPMediaItemPropertyTitle] as? String ?? "")] {
                XCTAssertTrue(text.contains(wanted), "\(what): \(text)")
                assertClean(text, what)
            }
            XCTAssertTrue(json.contains("\"\(wanted)\""), json)
            XCTAssertFalse(json.contains(PXSeam.serverKey), json)
            XCTAssertEqual(PlaylistText.place(of: PXSeam.film), PlexFeature.shortName)
            XCTAssertNil(ExternalControl.snapshot(of: model).fileURL)
            XCTAssertEqual(NetworkSource.scheme(of: PXSeam.film), "reelplex", "(what the statistics must not say)")
            for row in model.networkStatisticsRows + model.sourceRows { XCTAssertFalse((row.0 + row.1).lowercased().contains("reelplex"), "\(row)"); XCTAssertFalse(row.1.contains(PXSeam.serverKey), "\(row)") }
            XCTAssertEqual(model.sourceRows.map(\.0), [PlexFeature.shortName, "Reached"])
            model.close()
        }
    }

    func testATitleWithDotsAndSlashesMakesAProperFileName() throws {
        try px.offer(name: "Dr. Harbor: The 2/3 Film")
        XCTAssertEqual(PXSeam.film.shownStem, "Dr. Harbor: The 2/3 Film")
        XCTAssertFalse(PXSeam.film.fileStem.contains("/"))
        XCTAssertTrue(PXSeam.film.fileStem.hasPrefix("Dr. Harbor"), PXSeam.film.fileStem)
        XCTAssertTrue(PXSeam.film.shownFileName.hasSuffix(".mkv"))
    }

    /// The save panels, the subtitle search, the HDR report and "Skipped …" take the name too, and no test sees those: a last path component that comes (back) into one of the
    /// files of row 28 has to be looked at. These are not the playing address, or only ever a file's.
    func testNoLastPathComponentOfThePlayingAddressIsLeft() throws {
        let known: [String: [String]] = [
            "Captions/CaptionFiles.swift": ["is too large to be a caption file"],
            "Engine/FFmpeg/Demuxer.swift": ["is not a regular file", "FFmpeg.check(openResult, \"Could not open", "follower.releaseAVIO(); throw", "FFmpeg.check(openResult, \"Could not open", "DiscAVIO.free(io); throw"],
            "Engine/FFmpeg/SpeechAudioReader.swift": [], "Engine/Loudness.swift": [], "HDRCheck/HDRPatternWindow.swift": [],
            "Integration/ExternalControl.swift": ["folder.appendingPathComponent(url.lastPathComponent)", "let base = url.deletingPathExtension()"],
            "Metadata/MediaDetails.swift": ["\"CUE sheet\""], "Metadata/MediaInfoExtras.swift": [], "Metadata/MediaInfoReport.swift": [], "Models/MediaInfo.swift": [],
            "Player/PlayerModel.swift": ["var name: String { title ?? url.lastPathComponent }"],
            "Player/PlayerModel+Bookmarks.swift": [], "Player/PlayerModel+CaptionExport.swift": [], "Player/PlayerModel+GeneratedSubtitles.swift": [],
            "Player/PlayerModel+OnlineSubtitles.swift": ["saved.lastPathComponent"], "Player/PlayerModel+SubtitleSync.swift": ["file.url.lastPathComponent"],
            "Player/PlayerModel+TranslatedSubtitles.swift": ["nameCode($0.url.lastPathComponent)", "nameCode(file.url.lastPathComponent)"],
            "Views/PlaylistRow.swift": ["let name = url.deletingPathExtension()", "if url.isFileURL { return"],
        ]
        for (file, allowed) in known {
            let lines = try String(contentsOf: sourcesRoot.appendingPathComponent(file), encoding: .utf8).split(separator: "\n").filter { $0.contains("lastPathComponent") }.map { $0.trimmingCharacters(in: .whitespaces) }
            XCTAssertEqual(lines.count, allowed.count, "\(file): \(lines)")
            for (line, part) in zip(lines, allowed) { XCTAssertTrue(line.contains(part), "\(file): \(line)") }
        }
    }

    // MARK: Chapters, Now Playing (rows 11, 12)

    func testMarkersOfTheServerAreChapters() throws {
        try px.offer { $0.chapters = [ChapterInfo(start: 36, end: 40, title: "Next Week")] }
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        XCTAssertEqual(model.chapters.count, 7)
        XCTAssertEqual(model.chapters.last?.title, "Next Week")
    }

    private final class Center: NowPlayingPublishing, RemoteCommandSurface {
        var published: [[String: Any]] = []
        func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) { published.append(info) }
        func clear() {}
        func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) {}
        func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) {}
    }

    func testNowPlayingHasTheSourcesPictureAndNoAddress() throws {
        try px.offer()
        px.source.show(curtain: PlexSamplePictures.picture("poster", size: (200, 300)))
        let center = Center(), controller = NowPlayingController(center: center, commands: center)
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        controller.attach(model)
        K6.spin(5) { center.published.last?[MPMediaItemPropertyArtwork] != nil }
        let card = try XCTUnwrap(center.published.last)
        XCTAssertNotNil(card[MPMediaItemPropertyArtwork])
        XCTAssertEqual(card[MPMediaItemPropertyTitle] as? String, PXSeam.title)
        XCTAssertNil(card[MPNowPlayingInfoPropertyAssetURL], "other programs can read this card")
        controller.detach(model)
    }

    // MARK: What the source is told (row 10)

    func testTheEventsOfAnEvening() throws {
        try px.offer()
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        model.seek(to: 20)
        K6.spin(3) { px.source.events.contains(.moved(20)) }
        model.pause()
        K6.spin(3) { px.source.events.last.map { if case .place = $0 { true } else { false } } == true || px.source.events.contains(.paused) }
        model.play()
        K6.spin(3) { model.isPlaying }
        model.seek(to: 38.5)
        K6.spin(8) { px.source.events.contains(.ended) }
        let events = px.source.events
        var from = 0
        for wanted in ["opening", "ready", "playing", "moved(20.0)", "paused", "playing", "moved(38.5)", "ended"] {
            guard let at = events[from...].firstIndex(where: { "\($0)" == wanted }) else { return XCTFail("\(wanted) is missing after \(from): \(events)") }
            from = at + 1
        }
        XCTAssertTrue(events.contains { if case .place(let place) = $0 { abs(place - 20) < 2 } else { false } }, "the place of the pause: \(events)")
        model.close()
        guard case .closed(let place?) = px.source.events.last else { return XCTFail("\(px.source.events)") }
        XCTAssertGreaterThan(place, 38)
    }

    func testAnotherTitleClosesTheFirst() throws {
        try px.offer()
        try px.offer(PXSeam.other, name: "The Second Film")
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        XCTAssertTrue(px.play(PXSeam.other, in: model))
        XCTAssertEqual(px.source.events.filter { if case .closed = $0 { true } else { false } }.count, 1)
        XCTAssertEqual(model.title, "The Second Film")
    }

    // MARK: Languages through a show (row 29)

    private func offerEpisodes(tracks: SourceTracks?) throws {
        for (item, name) in [(PXSeam.film, "Harbor Street, part 1"), (PXSeam.other, "Harbor Street, part 2")] {
            try px.offer(item, file: "subs-movtext.mp4", name: name) { $0.seriesKey = "5h0w"; $0.tracks = tracks }
        }
    }

    private func track(_ model: PlayerModel, audio: Bool, _ language: String) -> String? { model.seriesCandidates(audio: audio).first { LanguageCodes.normalize($0.language) == language }?.id }

    /// Without the key every episode is a film of its own, and the choice made last night is gone.
    func testALanguageChosenInOneEpisodeHoldsInTheNextAndBeatsTheServers() throws {
        try offerEpisodes(tracks: SourceTracks(audioLanguage: "eng", subtitlesOff: true))
        let model = px.player()
        model.open(PXSeam.film, autoplay: false)
        K6.spin(15) { model.status == .ready }
        let german = try XCTUnwrap(track(model, audio: true, "de")), english = try XCTUnwrap(track(model, audio: true, "en"))
        XCTAssertEqual(model.selectedAudioTrackID, english, "the server's selected stream is the start")
        XCTAssertNil(model.selectedSubtitleTrackID, "subtitles are off on the server; the file's own default is German")
        model.selectAudioTrack(german)
        K6.spin(0.5)
        model.open(PXSeam.other, autoplay: false)
        K6.spin(15) { model.status == .ready && model.url == PXSeam.other }
        K6.spin(3) { model.selectedAudioTrackID == german }
        XCTAssertEqual(model.selectedAudioTrackID, german, "the choice of the last episode is gone")
        // Nothing of it names the show or the title.
        let kept = "\(model.preferences.defaults.dictionary(forKey: "seriesChoices")?.keys.sorted() ?? [])"
        XCTAssertEqual(kept, "[\"reelplex://series/5h0w\"]")
    }

    func testTheServersSubtitleIsTheStartWhileNobodyChose() throws {
        try offerEpisodes(tracks: SourceTracks(audioLanguage: "ger", subtitleLanguage: "eng"))
        let model = px.player()
        model.open(PXSeam.film, autoplay: false)
        K6.spin(15) { model.status == .ready }
        K6.spin(2) { model.selectedSubtitleTrackID != nil }
        XCTAssertEqual(model.selectedAudioTrackID, try XCTUnwrap(track(model, audio: true, "de")))
        XCTAssertEqual(model.selectedSubtitleTrackID, try XCTUnwrap(track(model, audio: false, "en")))
    }

    // MARK: Lists, drops, what is off (rows 14 to 17)

    func testASavedPlaylistLeavesTitlesOutAndSaysSo() throws {
        try px.offer()
        let song = try PXSeam.fixture("tone.flac"), model = px.player()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("px-seam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.open(PXSeam.film, playlist: Playlist.explicit([PXSeam.film, song]), autoplay: false)
        K6.spin(15) { model.status == .ready }
        for format in PlaylistFormat.allCases {
            let target = folder.appendingPathComponent("evening." + format.fileExtension)
            try model.savePlaylist(as: format, to: target)
            let text = try String(contentsOf: target, encoding: .utf8)
            XCTAssertTrue(text.contains("tone.flac"))
            XCTAssertFalse(text.contains("reelplex") || text.contains(PXSeam.title) || text.contains("X-Plex"), text)
            XCTAssertEqual(model.hud?.text, "Saved without 1 video from your server")
        }
        model.open(PXSeam.film, playlist: Playlist.explicit([PXSeam.film]), autoplay: false)
        XCTAssertThrowsError(try model.savePlaylist(as: .m3u8, to: folder.appendingPathComponent("none.m3u8"))) { XCTAssertTrue($0.localizedDescription.contains("cannot be kept"), "\($0.localizedDescription)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("none.m3u8").path))
    }

    func testATitleCanBeDroppedAndAnUnknownAddressCannot() {
        XCTAssertEqual(WindowManager.dropPlan(for: [PXSeam.film], windowHasMedia: true)?.media, [PXSeam.film])
        XCTAssertEqual(WindowManager.mediaURLs(in: [PXSeam.film]), [PXSeam.film])
        SourceItems.remove()
        XCTAssertEqual(WindowManager.dropPlan(for: [PXSeam.film], windowHasMedia: true)?.media ?? [], [], "nobody can open it")
    }

    func testATitleIsNeverOpenedAhead() throws {
        try px.offer()
        try px.offer(PXSeam.other)
        let song = try PXSeam.fixture("tone.flac"), model = px.player()
        model.open(song, playlist: Playlist.explicit([song, PXSeam.other]))
        K6.spin(15) { model.isPlaying }
        XCTAssertNil(model.gaplessNextURL)
        XCTAssertEqual(px.source.calls, [])
    }

    // MARK: Sign Out (row 31)

    func testSigningOutForgetsOnlyWhatBelongsToTheServer() {
        let preferences = Preferences(defaults: MemoryDefaults())
        px.source.offer(PXSeam.film, .init(media: OpenableMedia(url: web), seriesKey: "5h0w"))
        for url in [file, web, PXSeam.film] {
            preferences.savePosition(120, for: url, duration: 3_000)
            preferences.updateRememberedTracks(for: url) { $0.audioDelay = 0.2 }
            preferences.updateSeriesChoices(for: url) { $0.rate = 1.5 }
        }
        XCTAssertNotNil(preferences.rememberedTracks(for: PXSeam.film))
        XCTAssertNotNil(preferences.seriesChoices(for: PXSeam.film))
        preferences.forgetEntries(prefix: PlexItemAddress.scheme + "://")
        XCTAssertNil(preferences.rememberedTracks(for: PXSeam.film))
        XCTAssertNil(preferences.seriesChoices(for: PXSeam.film))
        for url in [file, web] {
            XCTAssertEqual(preferences.savedPosition(for: url), 120)
            XCTAssertNotNil(preferences.rememberedTracks(for: url))
        }
        XCTAssertNotNil(preferences.seriesChoices(for: file))
        let everything = "\(preferences.defaults.dictionary(forKey: "positions") ?? [:])\(preferences.defaults.stringArray(forKey: "trackChoicesOrder") ?? [])\(preferences.defaults.stringArray(forKey: "seriesChoicesOrder") ?? [])"
        XCTAssertFalse(everything.contains("reelplex"), everything)
        preferences.forgetEntries(prefix: "")
        XCTAssertEqual(preferences.savedPosition(for: file), 120, "an empty prefix is no order to forget everything")
    }

    // MARK: Menus, pane, debug commands, quitting (rows 19, 20, 22)

    func testNothingOfItIsShownUntilItIsSwitchedOn() {
        XCTAssertFalse(PlexFeature.isShown)
        XCTAssertEqual(SettingsView.Pane.allCases.count, 11)
        XCTAssertFalse(SettingsView.Pane.allCases.contains(.plex))
        XCTAssertFalse(SettingsView.groups.flatMap(\.panes).contains(.plex))
        PlexHouse.shared.show()
        XCTAssertTrue(PlexHouse.shared.windows.isEmpty)
        PlexFeature.forced = true
        XCTAssertEqual(SettingsView.Pane.allCases.count, 12)
        XCTAssertEqual(Set(SettingsView.groups.flatMap(\.panes)), Set(SettingsView.Pane.allCases))
        XCTAssertEqual(SettingsView.Pane.plex.title, "Xelp Streaming")
    }

    func testForgetSavedLoginsForgetsTheServerToo() {
        PlexHouse.shared.desk = PlexSample.desk(films: 3)
        PlexHouse.shared.libraries = PlexSample.libraries
        defer { PlexHouse.shared.forget() }
        NetworkSettingsPane.forgetSavedLogins()
        XCTAssertNotNil(PlexHouse.shared.desk, "switched off, nothing of it is touched")
        PlexFeature.forced = true
        NetworkSettingsPane.forgetSavedLogins()
        XCTAssertNil(PlexHouse.shared.desk)
        XCTAssertTrue(PlexHouse.shared.libraries.isEmpty)
    }

    func testTheDebugCommandsRunOnThrowawaySettingsAndSpeakToThisMacOnly() {
        for flag in ["--plex-only", "--plex-bench", "--plex-report"] { XCTAssertTrue(StateIsolation.debugFlags.contains(flag), flag) }
        XCTAssertNotNil(PlexLoopback.address(after: "--plex-bench", in: ["Reel", "--plex-bench", "http://127.0.0.1:52114"]))
        for bad in ["https://app.example.com", "http://192.168.1.10:32400", "http://127.0.0.1", "http://localhost:80", "http://127.0.0.1.example.com:80", "http://a@127.0.0.1:80", "ftp://127.0.0.1:80",
                    "http://127.0.0.1:32400", "https://127.0.0.1:32400/", ""] {
            XCTAssertNil(PlexLoopback.address(after: "--plex-bench", in: ["Reel", "--plex-bench", bad]), bad)
        }
        // A real server may run on the Mac that tests Reel, at the port they all use: the invented one is never there.
        for place in PlexSample.server.connections { XCTAssertNotEqual(place.port, 32400); XCTAssertNotEqual(place.uri.port, 32400) }
    }

    func testQuittingHandsOverWhatIsUnsent() throws {
        try px.offer()
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        QuitCleanup.run()
        XCTAssertEqual(px.source.calls.last, "flush")
        XCTAssertFalse(px.source.events.contains { if case .closed = $0 { true } else { false } })
    }

    // MARK: What is blanked (row 21)

    func testTokensInEveryFormAndTheServersNameAreBlanked() {
        let token = PXSeam.token
        for line in ["X-Plex-Token: \(token)", "x-plex-token=\(token)", "{\"authToken\":\"\(token)\",\"id\":1}", "\"accessToken\" : \"\(token)\"", "<Device accessToken=\"\(token)\" name=\"Den\"/>", "authenticationToken='\(token)'",
                     "https://203-0-113-7.0123456789abcdef.plex.direct:32400/library/parts/1/2/f.mkv?X-Plex-Token=\(token)", "http://127.0.0.1:1/0?X-Plex-Token=\(token)&x=1"] {
            XCTAssertTrue(NetworkSource.mayHoldSecrets(line), line)
            XCTAssertFalse(NetworkSource.redactLogLine(line).contains(token), NetworkSource.redactLogLine(line))
        }
        let line = NetworkSource.redactLogLine("[tls] certificate of 203-0-113-7.0123456789abcdef.plex.direct refused")
        XCTAssertEqual(line, "[tls] certificate of a Xelp server refused")
        for plain in ["The film goes on", "[http] Opening 'https://media.example.com/a.mkv' for reading", "token bucket is full"] { XCTAssertEqual(NetworkSource.redactLogLine(plain), plain) }
    }

    // MARK: The trial copy (rows 23, 24)

    func testTheNamesOfTheRealAppAreTheOnesItAlwaysHad() {
        XCTAssertFalse(TrialCopy.isRunning)
        XCTAssertEqual(KeychainSecrets.service, "local.reel.network")
        XCTAssertEqual(KeychainTokenStore.service, "local.reel.network.tokens")
        XCTAssertEqual(ActivityDonation.activityType, "local.reel.app.playing")
        XCTAssertEqual(LaunchHandoff.requestName("main").rawValue, "local.reel.launch.request.main")
        XCTAssertEqual(LaunchHandoff.acknowledgementName("main").rawValue, "local.reel.launch.ack.main")
        XCTAssertEqual(LaunchHandoff.defaultDirectory.lastPathComponent, "ReelLaunch-\(getuid())")
        XCTAssertEqual(TimeShiftFolders.base.lastPathComponent, "ReelTimeShift")
        XCTAssertEqual(ExportPreferences.defaultRecordingFolder.lastPathComponent, "Reel")
        XCTAssertEqual(GeneratedSubtitleStore.defaultDirectory?.pathComponents.suffix(2), ["Reel", "Generated Subtitles"])
        for name in ["Reel", "ReelTimeShift"] { XCTAssertNotEqual(TrialCopy.name(name, trial: true), name) }
        XCTAssertEqual(TrialCopy.identifier("local.reel.app.playing", trial: true), "local.reel.app.playing.trial")
    }

    /// A name both copies would use must go through `TrialCopy`; a new one written down plainly is found here.
    func testNoOtherSharedNameIsWrittenDownInTheSource() throws {
        let sources = HDRWholeInterfaceTests.sources
        let shared = try NSRegularExpression(pattern: #""(?:local\.reel\.[a-z.]*|ReelTimeShift|ReelLaunch[^"]*)"|appendingPathComponent\("Reel""#)
        var found: [String] = []
        for url in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!.compactMap({ $0 as? URL }) where url.pathExtension == "swift" && !url.path.contains("/Debug/") {
            for line in try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n") where shared.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                // Notifications inside this process, the file types of Info.plist, and names that hold the identifier already.
                if line.contains("TrialCopy") || line.contains("networkTitleChanged") || line.contains("bundleIdentifier") || line.trimmingCharacters(in: .whitespaces).hasPrefix("//") || url.lastPathComponent == "PlexFeature.swift" { continue }
                found.append("\(url.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertEqual(found.filter { !$0.contains("UTType") && !$0.contains("DispatchQueue") && !$0.contains("queue") }, [])
    }

    func testTheTrialsInfoTakesNothingFromTheInstalledReel() throws {
        let root = sourcesRoot.deletingLastPathComponent().deletingLastPathComponent()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("px-trial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("Info.plist")
        try FileManager.default.copyItem(at: root.appendingPathComponent("Resources/Info.plist"), to: copy)
        func plist(_ url: URL) throws -> [String: Any] { try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]) }
        let real = try plist(copy)
        XCTAssertEqual(real[PlexFeature.infoKey] as? Bool, true, "on in the real app since 2.0")
        XCTAssertEqual(real["CFBundleIdentifier"] as? String, "local.reel.app")
        XCTAssertTrue((real["NSLocalNetworkUsageDescription"] as? String)?.contains("or from your server after you sign in to \(PlexFeature.name)") == true)
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/bash")
        script.arguments = [root.appendingPathComponent("tools/trial-plist.sh").path, copy.path]
        script.standardOutput = Pipe()
        try script.run()
        script.waitUntilExit()
        XCTAssertEqual(script.terminationStatus, 0)
        let trial = try plist(copy)
        XCTAssertEqual(trial["CFBundleIdentifier"] as? String, TrialCopy.identifier)
        XCTAssertEqual(trial["CFBundleName"] as? String, "Reel 2 Trial")
        XCTAssertEqual(trial[PlexFeature.infoKey] as? Bool, true)
        for key in ["CFBundleDocumentTypes", "CFBundleURLTypes", "NSServices", "SUFeedURL"] { XCTAssertNil(trial[key], key) }
        XCTAssertEqual(trial["NSUserActivityTypes"] as? [String], [TrialCopy.identifier("local.reel.app.playing", trial: true)])
        // It has no extensions: a loop over them would run once, over the pattern itself, and end the build.
        let loops = try String(contentsOf: root.appendingPathComponent("build-app.sh"), encoding: .utf8).split(separator: "\n").filter { $0.contains("for appex in") }
        XCTAssertFalse(loops.isEmpty)
        for loop in loops { XCTAssertTrue(loop.contains("[ \"${REEL_TRIAL:-}\" = \"1\" ] && continue"), "\(loop)") }
    }

    private var sourcesRoot: URL { HDRWholeInterfaceTests.sources }
}

/// Row 16, by itself: a class that names the recorders is run one at a time.
@MainActor
final class PlexSeamRecordTests: XCTestCase {
    private var px: PXSeam!

    override func setUp() { px = PXSeam() }
    override func tearDown() { px.end(); px = nil }

    func testNothingIsCopiedFromATitle() throws {
        try px.offer()
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        XCTAssertEqual(model.fromSourceReason, MenuReasons.fromPlex)
        XCTAssertEqual(MenuReasons.fromPlex, "Not available for a video from your server")
        XCTAssertEqual(RecordingRegistry.shared.unavailableReason(for: model), MenuReasons.fromPlex)
        XCTAssertEqual(model.gifExportReason, MenuReasons.fromPlex)
        XCTAssertEqual(ExportFileMenuItems(model: model).sourceReason, MenuReasons.fromPlex, "Convert, Clip and Extract Audio")
        XCTAssertFalse(LastSecondsMenuItems(model: model).canKeep)
    }

    /// The menu is not the only way in (a script, a shortcut, a window that changed while a menu was open): each of these refuses by itself.
    func testNothingBehindTheMenuCopiesATitle() throws {
        let folder = try X5.scratch("px-seam"), preferences = ExportPreferences(defaults: MemoryDefaults()), registry = RecordingRegistry.shared, before = registry.preferences
        preferences.chooseRecordingFolder(folder)
        registry.preferences = preferences
        try px.offer()
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        defer {
            registry.endForSnapshot(model)
            registry.preferences = before
            try? FileManager.default.removeItem(at: folder)
        }
        let windows = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        for mode in [ConvertSheetModel.Mode.convert, .clip, .extractAudio] { model.showConvertSheet(mode) }
        XCTAssertFalse(model.isPresentingSheet)
        let opened = NSApplication.shared.windows.filter { !windows.contains(ObjectIdentifier($0)) }
        XCTAssertTrue(opened.isEmpty, "a sheet for converting a title")
        opened.forEach { $0.close() }

        registry.start(model)
        K6.spin(1) { registry.isRecording(model) }
        XCTAssertFalse(registry.isRecording(model))

        let background = BackgroundRecordings()
        background.preferences = preferences
        var told: [String] = []
        background.tell = { told.append("\($0): \($1)") }
        var answers: [String?] = []
        Task { answers = [await background.start(PXSeam.film), await background.keepLastSeconds(of: model)] }
        K6.spin(10) { answers.count == 2 }
        XCTAssertEqual(answers, [MenuReasons.fromPlex + ".", MenuReasons.fromPlex + "."])
        XCTAssertFalse(background.isActive)
        background.stopAllForQuit(timeout: 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    /// The list of File, Open URL…: a title is no address anybody typed, and could not be opened from there.
    func testATitleIsNotInTheHistoryOfAddresses() {
        let history = StreamHistory(defaults: MemoryDefaults())
        history.note(PXSeam.film)
        XCTAssertEqual(history.entries, [])
        history.note(URL(string: "https://media.example.com/evening.mkv")!)
        XCTAssertEqual(history.entries, ["https://media.example.com/evening.mkv"])
    }
}
