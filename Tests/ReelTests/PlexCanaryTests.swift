import MediaPlayer
import XCTest
@testable import Reel

/// Lane PX-SEAM: a marked token is planted in the address of a film. The film is played, fails, goes on at another server, is paused and left, Reel quits;
/// then every place that shows, keeps or hands on words is searched for it. Found once = red.
@MainActor
final class PlexCanaryTests: XCTestCase {
    private var px: PXSeam!
    private var controller: PlayerWindowController?
    private let began = Date()
    /// Where, and what stood there.
    private var found: [(place: String, text: String)] = []

    override func setUp() { px = PXSeam(); LogStore.shared.clear() }
    override func tearDown() {
        controller?.close()
        controller = nil
        px.end()
        px = nil
    }

    private static let secrets = ["STAND-IN-TOKEN", PlexSample.machineIdentifier, "X-Plex-Token=S"]
    /// Of this run only: the temporary folder belongs to all tests, those beside it and those before it.
    private var planted: [String] = []

    private func plant(on server: StubServer) {
        let token = "STAND-IN-TOKEN-\(Int.random(in: 1_000_000...999_999_999))"
        planted.append(token)
        let media = OpenableMedia(url: PXSeam.address(on: server, token: token))
        px.source.change(PXSeam.film) { $0.media = media }
    }

    private func look(_ place: String, _ text: String?) { found.append((place, text ?? "")) }

    private func collect(_ moment: String, _ model: PlayerModel, _ window: NSWindow?) {
        look("\(moment): window", "\(window?.title ?? "") \(window?.representedURL?.absoluteString ?? "") \(model.title)")
        look("\(moment): the state", "\(model.status) \(model.hud?.text ?? "")")
        if let card = model.sourceCard(for: PXSeam.failure(model) ?? "") { look("\(moment): card", "\(card.heading) \(card.text) \(card.button ?? "")") }
        look("\(moment): Now Playing", "\(NowPlayingController.info(for: model, artwork: nil))")
        look("\(moment): scripts", "\(ExternalControl.snapshot(of: model))")
        look("\(moment): statistics", "\(model.networkStatisticsRows) \(model.sourceRows) \(model.statistics)")
        look("\(moment): list", model.playlist.items.map { "\($0.absoluteString) \(PlaylistText.title(for: $0)) \(PlaylistText.place(of: $0))" }.joined(separator: "\n"))
        look("\(moment): report", DiagnosticReport.text(model: model))
        if let info = model.info {
            look("\(moment): Media Info", "\(info)")
            look("\(moment): Media Info export", (try? MediaInfoReport.json(info: info, details: nil, engine: "x", decoding: nil, hardware: nil, speed: nil)).flatMap { String(data: $0, encoding: .utf8) })
        }
        // Whatever prints the player's own things.
        if let media = SourceItems.openable(PXSeam.film) { look("\(moment): printed", "\(media) \(String(reflecting: media)) \(String(describing: Optional(media)))"); var text = ""; dump(media, to: &text); look("\(moment): dumped", text) }
    }

    private func collectWhatIsKept(_ model: PlayerModel) {
        for (name, preferences) in [("the window's settings", model.preferences), ("the settings", Preferences.shared)] { look(name, "\(preferences.defaults.dictionaryRepresentation())") }
        look("the shared settings", "\(StateIsolation.defaults.dictionaryRepresentation())")
        look("recent files", RecentFiles.shared.existingURLs.map(\.absoluteString).joined(separator: "\n"))
        let lines = LogStore.shared.snapshot()
        look("the log", lines.map { "\($0.subsystem) \($0.message)" }.joined(separator: "\n"))
        for names in [false, true] {
            look("the exported log", LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: names, header: DiagnosticReport.text(model: model), now: Date()))
        }
        for format in PlaylistFormat.allCases { look("a saved playlist", String(decoding: PlaylistFile.write(model.playlistFileItems(), format: format, relativeTo: URL(fileURLWithPath: "/Films/a.m3u8")), as: UTF8.self)) }
    }

    /// Files this process (the test program, not Reel) has written since the beginning.
    private func collectFiles() {
        let manager = FileManager.default, name = Bundle.main.bundleIdentifier ?? "com.apple.dt.xctest.tool"
        var length = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0), text = [CChar](repeating: 0, count: length)
        length = confstr(_CS_DARWIN_USER_CACHE_DIR, &text, length)
        let library = manager.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let folders = [library.appendingPathComponent("Caches/\(name)"), library.appendingPathComponent("HTTPStorages/\(name)"), URL(fileURLWithPath: String(cString: text)).appendingPathComponent(name), manager.temporaryDirectory]
        var count = 0
        for folder in folders {
            let files = manager.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey], options: [.skipsPackageDescendants])
            while let file = files?.nextObject() as? URL {
                guard let facts = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]), facts.isRegularFile == true, (facts.contentModificationDate ?? .distantPast) >= began.addingTimeInterval(-1),
                      (facts.fileSize ?? 0) < 50_000_000, let data = try? Data(contentsOf: file) else { continue }
                count += 1
                for secret in planted where data.range(of: Data(secret.utf8)) != nil { XCTFail("\(secret) is in \(file.path)") }
            }
        }
        print("canary: \(count) files looked through")
    }

    private func judge(also names: [String] = [], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(found.count, 10, file: file, line: line)
        for (place, text) in found {
            for secret in Self.secrets + names {
                guard let range = text.range(of: secret, options: .caseInsensitive) else { continue }
                let from = text.index(range.lowerBound, offsetBy: -80, limitedBy: text.startIndex) ?? text.startIndex, to = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
                XCTFail("\(secret) is in \(place): …\(text[from..<to])…", file: file, line: line)
            }
        }
    }

    // MARK: The evening

    func testNoTokenIsLeftBehindByAWholeEvening() throws {
        let slow = StubServer.FileBehavior(chunk: 16_384, pace: 0.25)
        let first = try px.offer(place: 12, slow)
        plant(on: first)
        px.source.answer { _ in .tryAgain }
        let controller = WindowManager.shared.newWindow(), model = controller.model
        self.controller = controller
        model.volume = 0
        let song = try PXSeam.fixture("tone.flac")
        model.open(PXSeam.film, playlist: Playlist.explicit([PXSeam.film, song]))
        model.showsStatistics = true
        K6.spin(15) { model.isPlaying && model.currentTime > 12.2 }
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        K6.spin(1.5)
        collect("playing", model, controller.window)

        // The server goes away and is back elsewhere, with another token.
        let second = try px.server()
        second.serve("/library/parts/0/1700000000/0", data: try Data(contentsOf: PXSeam.fixture("chapters-titled.mkv")), StubServer.FileBehavior(contentType: "video/x-matroska", chunk: 65_536))
        plant(on: second)
        first.stop()
        var words: Set<String> = []
        K6.spin(60) { if let word = model.hud?.text { words.insert(word) }; return px.source.calls.contains("prepare again") && model.isPlaying && second.requests.count > 0 }
        XCTAssertTrue(model.isPlaying && second.requests.count > 0, "it did not go on: \(model.status)")
        look("what stood on the picture", words.joined(separator: "\n"))
        collect("after the break", model, controller.window)

        model.pause()
        K6.spin(0.5)
        collect("paused", model, controller.window)

        // It fails for good: the error of FFmpeg itself, with nobody's card.
        second.stop()
        px.source.answer { _ in .ordinary }
        NetworkSettings.shared.reconnectAutomatically = false
        defer { NetworkSettings.shared.reconnectAutomatically = true }
        model.close()
        model.open(PXSeam.film)
        K6.spin(20) { PXSeam.failure(model) != nil }
        XCTAssertNotNil(PXSeam.failure(model))
        for error in px.source.failures { look("an error", "\(error) \(error.localizedDescription)") }
        collect("failed", model, controller.window)

        QuitCleanup.run()
        collectWhatIsKept(model)
        collectFiles()
        judge()
        XCTAssertGreaterThan(LogStore.shared.snapshot().count, 0, "an empty log proves nothing")
    }

    /// An MP4 is read by macOS itself, with the address in its hands: what does it keep?
    func testNoTokenIsLeftBehindByTheSystemPlayer() throws {
        let server = try px.offer(file: "chapters-titled.mp4")
        try px.serveExactly("chapters-titled.mp4", on: server)
        plant(on: server)
        let model = px.player(.automatic)
        XCTAssertTrue(px.play(in: model), "\(model.status)")
        XCTAssertEqual(model.engineKind, .native, "this test shows nothing")
        XCTAssertEqual(server.requests.last?.query["X-Plex-Token"], planted.first)
        K6.spin(2)
        collect("playing", model, nil)
        model.seek(to: 30)
        K6.spin(2)
        server.stop()
        K6.spin(3)
        collect("after the server went", model, nil)
        model.close()
        K6.spin(1)
        collectWhatIsKept(model)
        collectFiles()
        judge()
    }

    /// The two other places that hand the address to macOS, each without a player beside it: small pictures, and the question whether a film stays black.
    func testNoTokenIsLeftBehindBySmallPictures() async throws { try await system { try await NativeFrameGenerator(url: PXSeam.film).frame(FrameRequest(seconds: 10, maxDimension: 160, exact: false)).image.width > 0 } }
    func testNoTokenIsLeftBehindByTheQuestionWhetherAFilmStaysBlack() async throws { try await system { await !SystemPlayerCheck.staysBlack(PXSeam.film, at: 5) } }

    private func system(_ reads: @escaping @Sendable () async throws -> Bool) async throws {
        let server = try px.offer(file: "chapters-titled.mp4")
        try px.serveExactly("chapters-titled.mp4", on: server)
        plant(on: server)
        try await px.source.prepare(PXSeam.film, again: false, interrupt: IOInterruptToken())
        let well = try await reads()
        XCTAssertTrue(well)
        XCTAssertEqual(server.requests.last?.query["X-Plex-Token"], planted.first, "this test shows nothing")
        try await Task.sleep(for: .seconds(2))
        collectFiles()
    }

    // MARK: The server's own name

    /// A name under plex.direct holds the server's address, at home or in public. What FFmpeg writes about it goes this way into the log.
    /// (Written down here and not looked up: a name is asked for outside this Mac.)
    func testTheServersNameIsInNoLogAndNoReport() {
        let host = "203-0-113-7.0123456789abcdef0123456789abcdef.plex.direct"
        for line in ["[tls] Unable to verify \(host)", "Opening 'https://\(host):32400/library/parts/1/2/f.mkv?X-Plex-Token=\(PXSeam.token)' for reading", "Connection to tcp://\(host):32400?timeout=5 failed: Connection refused",
                     "HTTP error 401 from \(host.uppercased())", "Host: \(host):32400"] {
            LogStore.shared.record(.error, "https", line)
        }
        let lines = LogStore.shared.snapshot()
        XCTAssertEqual(lines.count, 5)
        look("the log", lines.map(\.message).joined(separator: "\n"))
        for names in [false, true] { look("the exported log", LogExport.text(lines: lines, level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: names, header: DiagnosticReport.text(), now: Date())) }
        found += (0..<10).map { ("filler \($0)", "") }
        judge(also: ["plex.direct", "203-0-113-7", "0123456789abcdef"])
        XCTAssertTrue(lines.allSatisfy { $0.message.contains("a Xelp server") }, "\(lines.map(\.message))")
    }
}
