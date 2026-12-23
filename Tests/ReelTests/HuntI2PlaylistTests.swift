import XCTest
@testable import Reel

/// Lane I2: playlist files (audit-INPUT findings 4, 7, 8, 9 and 17).
@MainActor
final class HuntI2PlaylistTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-i2p-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(folder)
        folder = folder.resolvingSymlinksInPath()
    }

    @discardableResult
    private func write(_ name: String, _ text: String = "x") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: 4, the command line

    func testAPlaylistFileOnTheCommandLineGivesItsEntries() async throws {
        try write("a.mkv"); try write("b.mkv"); try write("odd.zzz")
        let list = try write("list.m3u", "#EXTM3U\n#EXTINF:12,The First\na.mkv\nodd.zzz\nb.mkv\n")
        let plan = await LaunchPlan.load(options: LaunchOptions(), inputs: [list], languages: [])
        XCTAssertEqual(plan.media.map(\.lastPathComponent), ["a.mkv", "odd.zzz", "b.mkv"])
        XCTAssertEqual(plan.declared[plan.media.first ?? list]?.title, "The First")
    }

    func testAPlaylistBesideAVideoOnTheCommandLineIsNotDropped() async throws {
        try write("a.mkv")
        let movie = try write("m.mp4")
        let list = try write("list.pls", "[playlist]\nFile1=a.mkv\n")
        let plan = await LaunchPlan.load(options: LaunchOptions(), inputs: [movie, list], languages: [])
        XCTAssertEqual(plan.media.map(\.lastPathComponent), ["m.mp4", "a.mkv"])
    }

    // MARK: 7, playlists inside playlists

    private func expand(_ files: [String: [String]], budget start: Int = 5000) throws -> ParsedPlaylist {
        var visited = Set<String>(), budget = start
        return try PlaylistFile.expand(URL(fileURLWithPath: "/L/top.m3u"), visited: &visited, budget: &budget,
                                       readFile: { files[$0.lastPathComponent].map { Data($0.joined(separator: "\n").utf8) } }, exists: { _ in true })
    }

    private func songs(_ prefix: String, _ count: Int) -> [String] { (0..<count).map { "\(prefix)\($0).mp3" } }

    func testANestedListKeepsAllItsSongs() throws {
        let list = try expand(["top.m3u": ["sub.m3u"], "sub.m3u": songs("s", 3000)])
        XCTAssertEqual(list.entries.count, 3000)
        XCTAssertFalse(list.truncated)
    }

    func testSeveralNestedListsAreCutAtTheLimitAndSaySo() throws {
        let list = try expand(["top.m3u": ["a.m3u", "b.m3u", "c.m3u", "own.mp3"], "a.m3u": songs("a", 2000), "b.m3u": songs("b", 2000), "c.m3u": songs("c", 2000)])
        XCTAssertEqual(list.entries.count, 5000)
        XCTAssertTrue(list.truncated)
    }

    func testEverythingDroppedTogetherSharesOneLimit() throws {
        let lines = songs("s", 20_000).joined(separator: "\n")
        let one = try write("one.m3u", lines), two = try write("two.m3u", "\n" + lines.replacingOccurrences(of: "s", with: "t"))
        let contents = PlaylistImport.contents(of: [one, two], languages: [])
        XCTAssertLessThanOrEqual(contents.groups.reduce(0) { $0 + $1.urls.count }, PlaylistFile.maximumEntries)
        XCTAssertTrue(contents.truncated)
    }

    // MARK: 8, reading back what was saved

    private func roundTrip(_ count: Int, _ format: PlaylistFormat, name: String = "Track") throws -> ParsedPlaylist {
        let items = (0..<count).map { PlaylistFile.Item(url: URL(fileURLWithPath: "/Music/\(name) \($0).mp3"), title: nil, duration: 61) }
        let data = PlaylistFile.write(items, format: format, relativeTo: nil)
        return try PlaylistFile.parse(data, fileExtension: format.fileExtension, base: URL(fileURLWithPath: "/L/list.\(format.fileExtension)"), remote: false, exists: { _ in true })
    }

    func testASavedListOfSixThousandTracksReadsBackWhole() throws {
        for format in PlaylistFormat.allCases {
            XCTAssertEqual(try roundTrip(6000, format).entries.count, 6000, format.rawValue)
        }
    }

    func testASavedListOverFourMegabytesIsStillAPlaylist() throws {
        let long = String(repeating: "A rather long name of a song ", count: 6)
        XCTAssertEqual(try roundTrip(20_000, .m3u8, name: long).entries.count, 20_000)
    }

    func testAPLSThatIsCutSaysSo() throws {
        let count = PlaylistFile.maximumEntries + 5
        let list = try roundTrip(count, .pls)
        XCTAssertLessThan(list.entries.count, count)
        XCTAssertTrue(list.truncated)
    }

    // MARK: 17, names as written

    func testAFileNameWithABackslashReadsBack() throws {
        let file = folder.appendingPathComponent("AC\\DC.mp3")
        let data = PlaylistFile.write([.init(url: file, title: nil, duration: nil)], format: .m3u8, relativeTo: folder.appendingPathComponent("l.m3u8"))
        let list = try PlaylistFile.parse(data, fileExtension: "m3u8", base: folder.appendingPathComponent("l.m3u8"), remote: false, exists: { $0.path == file.path })
        XCTAssertEqual(list.entries.first?.url?.path, file.path)
        XCTAssertEqual(list.entries.first?.isMissing, false)
    }

    func testANameWithAColonIsAFileWhenItIsThere() throws {
        let base = folder.appendingPathComponent("l.m3u")
        let file = folder.appendingPathComponent("Mission: Impossible.mkv").path
        let local = try PlaylistFile.parse(Data("Mission: Impossible.mkv\nftp://host/x.mkv\n".utf8), fileExtension: "m3u", base: base, remote: false,
                                           exists: { $0.path == file })
        XCTAssertEqual(local.entries.first?.url?.path, file)
        XCTAssertNil(local.entries.last?.url, "an address stays refused")
        let remote = try PlaylistFile.parse(Data("Mission: Impossible.mkv\nAC\\DC.mp3\n".utf8), fileExtension: "m3u", base: URL(string: "http://127.0.0.1/l.m3u")!,
                                            remote: true, exists: { _ in true })
        XCTAssertFalse(remote.entries.contains { $0.url?.isFileURL == true }, "a list from the web never names a file here")
    }

    // MARK: 9, a playlist read while something else was opened

    func testAPlaylistFileDoesNotReplaceWhatWasOpenedAfterIt() async throws {
        let movie = fixture("bands-sdr.mp4")
        let list = try write("list.m3u", "a.mkv\n")
        try write("a.mkv")
        let model = PlayerModel()
        defer { model.shutdown() }
        model.openPlaylistFile(list)
        model.open(movie, autoplay: false)
        await wait(1.0)
        XCTAssertEqual(model.url?.lastPathComponent, movie.lastPathComponent)
    }

    func testAPlaylistAndAVideoOpenedTogetherEachGetAWindow() async throws {
        let movie = fixture("bands-sdr.mp4")
        let list = try write("list.m3u", "a.mkv\n")
        try write("a.mkv")
        let manager = WindowManager.shared
        manager.controllers.map { $0 }.forEach { $0.window?.close() }
        defer { manager.controllers.map { $0 }.forEach { $0.window?.close() } }
        manager.newWindow()
        let before = manager.controllers.count
        manager.open([list, movie])
        XCTAssertEqual(manager.controllers.count, before + 1)
        await wait(1.0)
        XCTAssertEqual(Set(manager.controllers.compactMap { $0.model.url?.lastPathComponent }), ["a.mkv", movie.lastPathComponent])
    }

    func testManyPlaylistsOpenedTogetherMakeAtMostTenWindows() throws {
        let lists = try (0..<14).map { try write("l\($0).m3u", "a.mkv\n") }
        let manager = WindowManager.shared
        manager.controllers.map { $0 }.forEach { $0.window?.close() }
        defer { manager.controllers.map { $0 }.forEach { $0.window?.close() } }
        manager.open(lists)
        XCTAssertLessThanOrEqual(manager.controllers.count, WindowManager.maximumSeparateWindows)
    }

    func testReelMovingOnByItselfDoesNotCancelARequestButTheViewerDoes() {
        let model = PlayerModel()
        defer { model.shutdown() }
        var ticket = model.newOpenRequest()
        model.openingByItself { model.open(fixture("bands-sdr.mp4"), autoplay: false) }
        XCTAssertTrue(model.claimOpenRequest(ticket))
        ticket = model.newOpenRequest()
        model.close()
        XCTAssertFalse(model.claimOpenRequest(ticket))
        let older = model.newOpenRequest()
        let newer = model.newOpenRequest()
        XCTAssertFalse(model.claimOpenRequest(older))
        XCTAssertTrue(model.claimOpenRequest(newer))
    }
}
