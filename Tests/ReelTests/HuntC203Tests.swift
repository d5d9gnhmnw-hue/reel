import AppKit
import XCTest
@testable import Reel

/// 2.0.3: the menu Xelp opens its window, and no two rows of the shortcut editor read alike.
final class HuntC203MenuTests: XCTestCase {
    /// What the app prints about itself with the server's feature shown, as the real app has it. Columns by tabs.
    private func printed(_ flag: String) throws -> [[String]] {
        let binary = Bundle(for: HuntC203MenuTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = [flag]
        process.environment = ProcessInfo.processInfo.environment.merging(["REEL_SHOWS_XELP": "1"]) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.components(separatedBy: "\t") }
    }

    func testTheMenuXelpHasAnItemThatOpensItsWindow() throws {
        let lines = try printed("--menus").filter { $0[0].hasPrefix(PlexFeature.shortName + " ▸ ") }
        XCTAssertEqual(lines.first?[0], "\(PlexFeature.shortName) ▸ Open \(PlexFeature.name)", "\(lines)")
        XCTAssertEqual(lines.first?.dropFirst(2).first, "yes", "signed in or not")
    }

    /// The command of the menu Xelp is "Play"; only the one that pauses too is "Play or Pause".
    @MainActor func testPlayInTheMenuXelpHasAName() {
        let menu = NSMenu()
        for name in ["Playback", PlexFeature.shortName] {
            let top = NSMenuItem(title: name, action: nil, keyEquivalent: ""), sub = NSMenu(title: name)
            sub.addItem(NSMenuItem(title: "Play", action: nil, keyEquivalent: ""))
            top.submenu = sub
            menu.addItem(top)
        }
        let leaves = ShortcutMenuWalker.leaves(of: menu)
        XCTAssertEqual(leaves.map(\.stableName), ["Play or Pause", "Play"])
        XCTAssertEqual(leaves.map(\.id), ["Playback ▸ Play or Pause", "\(PlexFeature.shortName) ▸ Play"])
        XCTAssertEqual(ShortcutOverrides.movedCommands["\(PlexFeature.shortName) ▸ Play or Pause"], "\(PlexFeature.shortName) ▸ Play", "a key somebody gave it stays")
    }
}

/// An episode played from search carries the name of its show.
final class HuntC203SearchTests: PlexHouseCase {
    private final class Queries: PlexQuerying, @unchecked Sendable {
        let answers = PlexSampleQueries(films: 3)
        var failure: PlexError?
        /// The answer comes only when whoever asked has given up.
        var sleeps = false
        func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
            if sleeps { try? await Task.sleep(for: .seconds(30)); throw .canceled }
            if let failure { throw failure }
            var one = PlexDetails(title: HuntC203SearchTests.episode)
            one.episode = PlexEpisodePlace(show: PlexSample.id(3_000_000), showTitle: "Northline", season: 2, number: 5)
            return one
        }
        func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
        func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
    }

    static let episode = PlexTitle(id: PlexSample.id(2_000_000), kind: .episode, title: "The Long Way", sortTitle: "Long Way", duration: 2_700)

    private var queries: Queries!
    private var provider: PlexProvider!
    private var desk: PlexDesk!

    override func setUp() async throws {
        try await super.setUp()
        queries = Queries()
        provider = PlexProvider()
        PlexPlayer.provider = provider
        desk = PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: PlexSampleReports()) { PlexSampleStore(PlexSample.titles(in: $0, films: 3)) }
        provider.connect(PlexLink(server: PlexSample.server.id, client: Task { PXData() as any PlexServing }, queries: queries, pictures: desk.pictures, reports: desk.reports))
    }

    override func tearDown() async throws {
        SourceItems.remove()
        PlexPlayer.provider = .shared
        for controller in WindowManager.shared.controllers { controller.window?.close() }
        try await super.tearDown()
    }

    private var url: URL { PlexItemAddress(server: PlexSample.server.id, item: Self.episode.id, part: 0).url }

    private func played() async -> String? {
        PlexFind.play(.title(Self.episode), from: .resume, desk: desk)
        await wait({ provider.name(url) != nil }, "the title in the player", seconds: 6)
        return provider.name(url)
    }

    func testAnEpisodeFromSearchHasTheNameOfItsShow() async {
        let name = await played()
        XCTAssertEqual(name, "Northline · S2 E5 · The Long Way")
        XCTAssertNotNil(provider.seriesKey(url), "and the show comes along")
    }

    func testItPlaysWhenTheServerCannotSayWhichShow() async {
        queries.failure = .unreachable(server: "Den Server")
        let name = await played()
        XCTAssertEqual(name, "The Long Way")
    }

    func testItDoesNotWaitLongForTheShow() async {
        queries.sleeps = true
        let start = Date()
        let name = await played()
        XCTAssertEqual(name, "The Long Way")
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
    }
}

/// The wall that could not read the qualities says what to do, and what it says works.
final class HuntC203QualityTests: XCTestCase {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var broken = true
        var isBroken: Bool { get { lock.withLock { broken } } set { lock.withLock { broken = newValue } } }
    }

    func testTheWordsSayWhatToDo() {
        XCTAssertEqual(PlexWallWords.nothing(.everything, quality: .uhd, known: .unknown),
                       "The quality could not be read from the server. Choose \(PlexFeature.shortName) ▸ Load Again to try once more.")
    }

    @MainActor func testLoadAgainReadsTheEpisodesThatCouldNotBeRead() async throws {
        let state = State(), server = PXData()
        server.reply = { one in
            if one.path == "/library/sections/all" { return PXData.json(["Directory": [["key": "1", "title": "Shows", "type": "show", "contentChangedAt": 1]]]) }
            if one.query["type"] == "2" { return PXData.json(["Metadata": (one.start ?? 0) > 0 ? [] : [PXData.item(10, "Show", ["type": "show", "leafCount": 1])], "totalSize": 1]) }
            if state.isBroken { throw PlexError.noNetwork }
            return PXData.json(["Metadata": (one.start ?? 0) > 0 ? [] : [PXData.item(50, "Part", ["type": "episode", "grandparentRatingKey": "10", "parentIndex": 1, "index": 1,
                                                                                              "Media": [["id": 1, "width": 3840, "height": 2160]]])], "totalSize": 1])
        }
        let store = PlexTitleStore(library: PlexLibrary(id: "1", title: "Shows", kind: .show, changedAt: 1), client: server, disk: PXData.disk(self), writesAfter: 0.05)
        let catalog = PlexCatalog(store: store)
        catalog.arrange(.title, show: .everything, quality: .uhd)
        _ = await PXData.until { await MainActor.run { catalog.version > 0 && catalog.qualities == .unknown } }
        XCTAssertEqual(catalog.qualities, .unknown)
        state.isBroken = false
        // What the menu item does with the wall in front.
        catalog.loadAgain()
        PlexCommands.askForQualities(catalog)
        _ = await PXData.until { await MainActor.run { catalog.qualities == .known } }
        XCTAssertEqual(catalog.qualities, .known)
        XCTAssertEqual(catalog.count, 1)
    }
}
