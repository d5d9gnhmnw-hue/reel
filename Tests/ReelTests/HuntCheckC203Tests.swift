import AppKit
import XCTest
@testable import Reel

/// 2.0.3, by the checker of these changes: the shortcut editor, an episode from search, Load Again.
@MainActor
final class HuntCheckC203MenuTests: XCTestCase {
    nonisolated static func printed(_ flags: [String]) throws -> [[String]] {
        let binary = Bundle(for: HuntCheckC203MenuTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = flags
        process.environment = ProcessInfo.processInfo.environment.merging(["REEL_SHOWS_XELP": "1"]) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.components(separatedBy: "\t") }
    }

    /// The editor as it is with the feature shown: no two rows of it read alike, and no default key belongs to two commands.
    func testNoTwoRowsOfTheShortcutEditorReadAlike() throws {
        let lines = try Self.printed(["--shortcuts", "--shortcut-editor-check"])
        let rows = lines.filter { $0[0] == "editor" }
        XCTAssertGreaterThan(rows.count, 80)
        let names = Dictionary(grouping: rows) { $0[2] }.filter { $0.value.count > 1 }
        XCTAssertEqual(names.mapValues { $0.map { $0[1] } }, [:])
        XCTAssertTrue(rows.contains { $0[1] == PlexFeature.shortName && $0[2] == "Play" })
        XCTAssertTrue(lines.contains { $0[0] == "editor-summary" && $0.contains("collisions=0") }, "\(lines.last ?? [])")
    }

    @objc private func nothing(_ sender: Any?) {}

    private func bar() -> NSMenu {
        let bar = NSMenu()
        for name in ["Playback", PlexFeature.shortName] {
            let top = NSMenuItem(title: name, action: nil, keyEquivalent: ""), sub = NSMenu(title: name)
            for title in ["Play", "Start from Beginning"] {
                let item = NSMenuItem(title: title, action: #selector(nothing(_:)), keyEquivalent: "")
                item.target = self
                sub.addItem(item)
            }
            top.submenu = sub
            bar.addItem(top)
        }
        return bar
    }

    /// What 2.0.2 stored for Xelp, Play under its old name works on the item in 2.0.3, and nothing else gets it. A new choice is kept over it.
    func testAKeyChosenIn202GoesOnWorking() throws {
        let old = "\(PlexFeature.shortName) ▸ Play or Pause", new = "\(PlexFeature.shortName) ▸ Play"
        let key = ShortcutBinding(key: "y", flags: [.command, .option])
        let defaults = MemoryDefaults()
        ShortcutOverrides(defaults: defaults).set(key, for: old, default: .none)
        let store = ShortcutOverrides(defaults: defaults)
        XCTAssertEqual(store.overrides, [new: key])
        let bar = bar()
        ShortcutApplier(store: store) { bar }.applyNow()
        XCTAssertEqual(bar.items[1].submenu?.items[0].keyEquivalent, "y")
        XCTAssertEqual(bar.items[0].submenu?.items[0].keyEquivalent, "", "Playback, Play or Pause keeps its own")
        let other = ShortcutBinding(key: "j", flags: [.command, .option])
        store.set(other, for: new, default: .none)
        XCTAssertEqual(ShortcutOverrides(defaults: defaults).overrides, [new: other])
        // Both names in one file: the new one wins.
        let both = try ShortcutOverrides.parse(ShortcutOverrides(defaults: {
            let d = MemoryDefaults(), s = ShortcutOverrides(defaults: d)
            s.set(key, for: old, default: .none); s.set(other, for: new, default: .none)
            return d
        }()).exportData())
        XCTAssertEqual(both.accepted, [new: other])
    }
}

@MainActor
final class HuntCheckC203SearchTests: PlexHouseCase {
    final class Queries: PlexQuerying, @unchecked Sendable {
        private let lock = NSLock()
        private var _asked = 0
        var asked: Int { lock.withLock { _asked } }
        let answers = PlexSampleQueries(films: 3)
        /// How long an answer takes; nil: never (30 s, whatever is asked of it).
        nonisolated(unsafe) var takes: Double? = 0
        func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
            lock.withLock { _asked += 1 }
            let end = Date().addingTimeInterval(takes ?? 30)
            // (Does not hear that it is given up.)
            while Date() < end { await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { done.resume() } } }
            var one = PlexDetails(title: HuntCheckC203SearchTests.episode)
            one.episode = PlexEpisodePlace(show: PlexSample.id(3_000_000), showTitle: "Northline", season: 2, number: 5)
            return one
        }
        func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
        func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
    }

    nonisolated static let episode = PlexTitle(id: PlexSample.id(2_000_000), kind: .episode, title: "The Long Way", sortTitle: "Long Way", duration: 2_700)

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

    private func url(_ title: PlexTitle) -> URL { PlexItemAddress(server: PlexSample.server.id, item: title.id, part: 0).url }
    private var shown: String? { provider.name(url(Self.episode)) }

    /// A second before the patience ends: the name is there, and nothing more opens when the patience is over.
    func testASlowAnswerOpensItOnceWithItsName() async {
        queries.takes = 1
        let start = Date()
        PlexFind.play(.title(Self.episode), from: .resume, desk: desk)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05, "the main thread does not wait")
        await wait({ shown != nil }, "the title", seconds: 6)
        XCTAssertEqual(shown, "Northline · S2 E5 · The Long Way")
        let windows = WindowManager.shared.controllers.count
        await pause(1.6)
        XCTAssertEqual(WindowManager.shared.controllers.count, windows, "opened a second time")
        XCTAssertEqual(shown, "Northline · S2 E5 · The Long Way")
    }

    func testHeldKeysOpenItOnce() async {
        queries.takes = 0.3
        for _ in 0..<12 { PlexFind.play(.title(Self.episode), from: .resume, desk: desk) }
        await wait({ shown != nil }, "the title", seconds: 6)
        await pause(0.6)
        XCTAssertEqual(WindowManager.shared.controllers.count, 1)
    }

    func testSignedOutMeanwhileNothingOpens() async {
        queries.takes = 0.5
        PlexFind.play(.title(Self.episode), from: .resume, desk: desk)
        await pause(0.1)
        provider.forgetAll(but: [])
        let windows = WindowManager.shared.controllers.count
        await pause(2.5)
        XCTAssertNil(shown)
        XCTAssertEqual(WindowManager.shared.controllers.count, windows)
    }

    nonisolated static let show = PlexTitle(id: PlexSample.id(3_000_000), kind: .show, title: "Northline", sortTitle: "Northline", duration: 0)

    /// Whoever is impatient does not wait longer for it.
    func testPressingAgainDoesNotMakeItWaitLonger() async {
        queries.takes = nil
        let start = Date()
        for _ in 0..<3 { PlexFind.play(.title(Self.episode), from: .resume, desk: desk); await pause(1.2) }
        await wait({ shown != nil }, "the title", seconds: 8)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3.9)
    }

    /// Command-Return on a show does nothing, and so it calls nothing off.
    func testAKeyThatDoesNothingCallsNothingOff() async {
        queries.takes = 0.5
        PlexFind.play(.title(Self.episode), from: .resume, desk: desk)
        PlexFind.play(.title(Self.show), from: .resume, desk: desk)
        await pause(2.5)
        XCTAssertNotNil(shown, "the episode never opens")
    }
}

/// The whole way, with the stand-in server.
@MainActor
final class HuntCheckC203StandInTests: XCTestCase {
    private var standIn: PlexStandIn!
    private var transport: PlexURLTransport!
    private var saved: PlexHouseServices!
    private var savedHDR = InterfaceHDRStrength.off
    private let house = PlexHouse.shared

    override func setUp() {
        _ = NSApplication.shared
        PlexFeature.forced = true
        savedHDR = Preferences.shared.interfaceHDR
        Preferences.shared.interfaceHDR = .off
        saved = house.services
    }

    override func tearDown() {
        WindowManager.shared.controllers.forEach { $0.window?.close() }
        house.windows.forEach { $0.close() }
        house.forget()
        K6.spin(6) { !PlexHouse.isLeaving }
        house.services = saved
        transport?.close()
        standIn?.stop()
        (standIn, transport) = (nil, nil)
        Preferences.shared.interfaceHDR = savedHDR
        PlexFeature.forced = nil
    }

    @discardableResult
    private func wait(_ what: String, _ seconds: Double = 12, line: UInt = #line, _ done: () -> Bool) -> Bool {
        K6.spin(seconds) { done() }
        let isDone = done()
        XCTAssertTrue(isDone, "waited for \(what)", line: line)
        return isDone
    }

    private func signIn() throws -> PlexWindow {
        var options = PlexStandIn.Options()
        options.media = [try PXSeam.fixture("chapters-titled.mkv")]
        options.realDurations = true
        let standIn = try PlexStandIn(options), transport = PlexURLTransport(), secrets = PlexMemorySecrets()
        (self.standIn, self.transport) = (standIn, transport)
        let account = PlexAccount(transport: transport, secrets: secrets, tv: standIn.tv, clients: standIn.tv)
        house.services = PlexHouseServices(
            account: account,
            client: { server, justSignedIn in await PlexNet.client(for: server, justSignedIn: justSignedIn, transport: transport, secrets: secrets, account: account) },
            desk: saved.desk, browse: { _ in try? standIn.claim() }, retryWaits: [0.3, 0.3])
        house.show()
        let window = try XCTUnwrap(house.windows.first)
        wait("the first page") { house.entry == .signIn(nil) }
        house.startSignIn()
        wait("the question about encryption", 25) { if case .unencrypted = house.entry { true } else { false } }
        guard case .unencrypted(let server) = house.entry else { throw reelSkip("no question: \(house.entry)") }
        house.allowUnencrypted(server)
        wait("the server") { house.showsServer && !house.libraries.isEmpty }
        return window
    }

    private func shows(_ window: PlexWindow) throws -> PlexCatalog {
        window.navigation.go(to: .library("2"))
        wait("the shows") { (PlexCommands.catalog(window)?.count ?? 0) > 0 }
        let catalog = try XCTUnwrap(PlexCommands.catalog(window))
        K6.spin(1)
        return catalog
    }

    private func episodeLists() throws -> Int { try standIn.requests(last: 1_000).filter { $0.path == "/library/sections/2/all" && $0.query["type"] == "4" && $0.query["sort"] == "titleSort" }.count }

    /// Load Again, as the menu does it, brings the filter back in both windows; while the server still fails it says so again and does not ask on and on.
    func testLoadAgainBringsTheQualityBackThroughTheMenusOwnWay() throws {
        let window = try signIn()
        let catalog = try shows(window)
        house.show(.library("2"), inNewWindow: true)
        let second = try XCTUnwrap(house.windows.last)
        XCTAssertFalse(second === window)
        wait("the second wall") { (PlexCommands.catalog(second)?.count ?? 0) > 0 }
        let other = try XCTUnwrap(PlexCommands.catalog(second))
        XCTAssertFalse(other === catalog)
        K6.spin(0.5)
        try standIn.fault("close", ["path": "/library/sections/2/all"])
        catalog.arrange(.title, show: .everything, quality: .hd720)
        other.arrange(.quality, show: .everything)
        wait("that it is not known", 30) { catalog.qualities == .unknown && other.qualities == .unknown }
        XCTAssertTrue(PlexWallWords.nothing(.everything, quality: .hd720, known: catalog.qualities).contains("Load Again"))
        // The server still fails.
        for round in 0..<3 {
            let version = catalog.version
            PlexCommands.loadAgain(window)
            // (Looked for, and told how it ended: two new versions at least. The looking itself may be too short to be seen.)
            wait("that it is not known again \(round)", 30) { catalog.version >= version + 2 && catalog.qualities == .unknown }
        }
        K6.spin(1)
        let before = try standIn.counts().total
        K6.spin(3)
        let after = try standIn.counts().total
        XCTAssertLessThanOrEqual(after - before, 3, "it is asked on and on")
        try standIn.faultsOff()
        PlexCommands.loadAgain(window)
        wait("the qualities", 30) { catalog.qualities == .known && other.qualities == .known }
        XCTAssertGreaterThan(catalog.count, 0)
    }

    /// Whoever never uses the filter: Load Again reads no episodes.
    func testLoadAgainWithoutAFilterReadsNoEpisodes() throws {
        let window = try signIn()
        let catalog = try shows(window)
        let before = try episodeLists()
        PlexCommands.loadAgain(window)
        K6.spin(2)
        XCTAssertEqual(try episodeLists(), before)
        XCTAssertEqual(catalog.qualities, .known)
    }

    /// Search, Return on an episode: the player's title has the show, at once and with a slow server; and without an answer it plays all the same.
    func testAnEpisodeFromTheServersSearchPlaysWithItsShow() throws {
        let window = try signIn()
        let desk = try XCTUnwrap(house.desk)
        var found: [PlexTitle] = []
        for word in ["the", "a", "e"] where found.isEmpty {
            var done = false
            Task { found = ((try? await desk.queries.search(word, in: nil)) ?? []).filter { $0.kind == .episode && !$0.title.isEmpty }; done = true }
            wait("the search") { done }
        }
        let episode = try XCTUnwrap(found.first)
        let model = WindowManager.shared.newWindow().model
        model.volume = 0
        PlexFind.open(.title(episode), in: window, desk: desk)
        wait("the title", 5) { model.title.contains(" · S") && model.title.hasSuffix(" · " + episode.title) }
        wait("that it plays", 25) { model.isPlaying && model.currentTime > 0.1 }
        XCTAssertNotNil(PlexPlayer.provider.seriesKey(PlexItemAddress(server: desk.server.id, item: episode.id, part: 0).url))
        model.windowController?.window?.close()
        // The question about its show is never answered (the player's own is): it plays under its own name.
        try standIn.fault("silent", ["path": "/library/metadata/\(episode.id.raw)", "next": "1"])
        let second = WindowManager.shared.newWindow().model
        second.volume = 0
        PlexFind.open(.title(episode), in: window, desk: desk)
        wait("that it plays without its answer", 25) { second.isPlaying && second.currentTime > 0.1 }
    }
}
