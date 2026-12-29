import XCTest
@testable import Reel

/// The independent check of 2.0.2: the qualities of a library while other things happen at the same time.
final class HuntP202QualityTests: XCTestCase {
    private static let shows = PlexLibrary(id: "1", title: "Shows", kind: .show, changedAt: 1)

    /// `count` shows with one episode each, every one in 4K. Lists and episodes can be held back one by one.
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var stampKept = 1, holdsList = false, holdsEpisodes = false, isBroken = false
        let count: Int
        init(_ count: Int) { self.count = count }
        var stamp: Int { get { lock.withLock { stampKept } } set { lock.withLock { stampKept = newValue } } }
        /// Every page of the shows but the first waits.
        var listWaits: Bool { get { lock.withLock { holdsList } } set { lock.withLock { holdsList = newValue } } }
        var episodesWait: Bool { get { lock.withLock { holdsEpisodes } } set { lock.withLock { holdsEpisodes = newValue } } }
        var broken: Bool { get { lock.withLock { isBroken } } set { lock.withLock { isBroken = newValue } } }

        func answer(_ one: PXData.Asked) async throws -> Data {
            if broken { throw PlexError.noNetwork }
            if one.path == "/library/sections/all" { return PXData.json(["Directory": [["key": "1", "title": "Shows", "type": "show", "contentChangedAt": stamp]]]) }
            let start = one.start ?? 0, size = one.size ?? count
            if one.query["type"] == "2" {
                for _ in 0..<1_000 where start > 0 && listWaits { try await Task.sleep(for: .milliseconds(5)) }
                let page = (0..<count).dropFirst(start).prefix(size).map { PXData.item(10_000 + $0, "Show \($0)", ["type": "show", "leafCount": 1]) }
                return PXData.json(["Metadata": Array(page), "totalSize": count])
            }
            for _ in 0..<1_000 where episodesWait { try await Task.sleep(for: .milliseconds(5)) }
            let page = (0..<count).dropFirst(start).prefix(size).map {
                PXData.item(50_000 + $0, "Part \($0)", ["type": "episode", "grandparentRatingKey": "\(10_000 + $0)", "parentIndex": 1, "index": 1,
                                                        "Media": [["id": 1, "width": 3840, "height": 2160, "Part": [["id": 1, "key": "/library/parts/1/1/file.mkv"]]]]])
            }
            return PXData.json(["Metadata": Array(page), "totalSize": count])
        }
    }

    private func make(_ count: Int) -> (Server, PXData, PlexDisk, PlexTitleStore) {
        let world = Server(count), server = PXData(), disk = PXData.disk(self)
        server.reply = { try await world.answer($0) }
        return (world, server, disk, PlexTitleStore(library: Self.shows, client: server, disk: disk, writesAfter: 0.05))
    }

    /// Load Again (or news of the library) while the episodes are being read: every show that is there in 4K must be found afterward, also after a restart.
    func testLoadAgainWhileTheEpisodesAreReadLosesNoShow() async throws {
        let (world, server, disk, store) = make(200)
        var all = await store.arranged(.title, show: .everything).titles.count
        _ = await PXData.until { await store.arranged(.title, show: .everything).titles.count == 200 }
        all = await store.arranged(.title, show: .everything).titles.count
        XCTAssertEqual(all, 200)
        world.episodesWait = true
        let first = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(first.qualities, .looking)
        // The person presses Load Again: the first page of the shows is here, the second is on its way, and the episodes come in between.
        world.listWaits = true
        let before = server.asked.count { $0.query["type"] == "2" }
        async let again: Void = { try? await store.loadAgain() }()
        _ = await PXData.until { server.asked.count { $0.query["type"] == "2" } >= before + 2 }
        world.episodesWait = false
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).titles.count == 200 }
        world.listWaits = false
        _ = await again
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        let found = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(found.qualities, .known)
        XCTAssertEqual(found.titles.count, 200, "every show is there in 4K")
        let label = await store.arranged(.quality, show: .everything, quality: nil).titles.count { $0.quality.isEmpty }
        XCTAssertEqual(label, 0, "shows with a dash under them although their quality is known")

        try await Task.sleep(for: .milliseconds(200))
        let next = PlexTitleStore(library: Self.shows, client: server, disk: disk, writesAfter: 0.05)
        _ = await PXData.until { await next.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        let later = await next.arranged(.title, show: .everything, quality: .uhd).titles.count
        print("P202 after a restart: \(later); asked for episodes \(server.asked.count { $0.query["type"] == "4" })")
        XCTAssertEqual(later, 200, "after a restart")
        // And Load Again puts it right at the latest.
        try await store.loadAgain()
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        let cured = await store.arranged(.title, show: .everything, quality: .uhd).titles.count
        XCTAssertEqual(cured, 200, "after another Load Again")
    }

    /// The same with news of the library in place of Load Again (a window comes to the front while the server scans).
    func testNewsOfTheLibraryWhileTheEpisodesAreReadLosesNoShow() async throws {
        let (world, server, _, store) = make(200)
        _ = await PXData.until { await store.arranged(.title, show: .everything).titles.count == 200 }
        world.episodesWait = true
        _ = await store.arranged(.title, show: .everything, quality: .uhd)
        world.stamp = 2
        world.listWaits = true
        let before = server.asked.count { $0.query["type"] == "2" }
        async let news: Void = store.check()
        _ = await PXData.until { server.asked.count { $0.query["type"] == "2" } >= before + 2 }
        world.episodesWait = false
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).titles.count == 200 }
        world.listWaits = false
        await news
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        let found = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(found.qualities, .known)
        XCTAssertEqual(found.titles.count, 200, "every show is there in 4K")
    }

    /// While a film library is read for the first time, "nothing in 4K" is not known yet.
    func testNothingIsSaidOfAFilmLibraryThatIsStillBeingRead() async throws {
        let server = PXData(), door = PXData.Door()
        let films = (0..<300).map { PXData.item(1_000 + $0, String(format: "Film %04d", $0), ["Media": [["id": 1, "width": $0 < 200 ? 1920 : 3840, "height": $0 < 200 ? 1080 : 2160]]]) }
        server.reply = { one in
            if one.path == "/library/sections/all" { return PXData.json(["Directory": [["key": "1", "title": "Films", "type": "movie", "contentChangedAt": 1]]]) }
            if (one.start ?? 0) > 0 { try await door.pass() }
            return PXData.json(["Metadata": Array(films.dropFirst(one.start ?? 0).prefix(one.size ?? 300)), "totalSize": films.count])
        }
        let store = PlexTitleStore(library: PXData.library(), client: server, disk: PXData.disk(self), writesAfter: 0.05)
        let early = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(early.titles.count, 0)
        XCTAssertNotEqual(early.qualities, .known, "the wall says: \(PlexWallWords.nothing(.everything, quality: .uhd, known: early.qualities))")
        door.isOpen = true
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).titles.count == 100 }
        let done = await store.arranged(.title, show: .everything, quality: .uhd)
        XCTAssertEqual(done.titles.count, 100)
        XCTAssertEqual(done.qualities, .known)
    }

    /// Signing out while the episodes are read: nothing is written afterward, nothing asks again.
    func testSigningOutInTheMiddleLeavesNothingBehind() async throws {
        let (world, server, disk, store) = make(200)
        _ = await PXData.until { await store.arranged(.title, show: .everything).titles.count == 200 }
        world.episodesWait = true
        _ = await store.arranged(.title, show: .everything, quality: .uhd)
        _ = await PXData.until { server.asked.contains { $0.query["type"] == "4" } }
        disk.forget(server.server)
        world.episodesWait = false
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .unknown }
        let asked = server.asked.count
        for _ in 0..<20 { _ = await store.arranged(.title, show: .everything, quality: .uhd) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.asked.count, asked)
        XCTAssertEqual(disk.bytes(.titles), 0)
    }

    /// Two windows on one library, one with a filter: the other one keeps its order, and both agree on what is there.
    @MainActor func testTwoWindowsOnOneLibrary() async throws {
        let (_, server, _, store) = make(200)
        let one = PlexCatalog(store: store), two = one.companion()
        one.arrange(.title, show: .everything)
        two.arrange(.quality, show: .everything, quality: .uhd)
        _ = await PXData.until { one.count == 200 && two.count == 200 && two.qualities == .known }
        XCTAssertEqual(one.count, 200)
        XCTAssertEqual(two.count, 200)
        XCTAssertNil(one.quality)
        XCTAssertEqual(server.asked.count { $0.query["type"] == "4" }, 1)
        try await Task.sleep(for: .milliseconds(400))   // (the last page is known a moment before its news has gone round)
        let versions = (one.version, two.version)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(one.version, versions.0, "nothing goes on by itself")
        XCTAssertEqual(two.version, versions.1)
    }

    /// Somebody asked for the qualities once and then looked at all shows again: news of the library read the shows, not all episodes once more.
    func testTheEpisodesAreNotReadForANewsNobodyFilters() async throws {
        let (world, server, _, store) = make(130)
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).qualities == .known }
        let before = server.asked.count { $0.query["type"] == "4" }
        for stamp in 2...4 {
            world.stamp = stamp
            await store.check()
            _ = await store.arranged(.title, show: .everything)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(server.asked.count { $0.query["type"] == "4" }, before)
    }
}

/// What no other test noticed when it was switched off.
final class HuntP202KeptTests: XCTestCase {
    private static func shows(_ stamp: Int = 1) -> PlexLibrary { PlexLibrary(id: "1", title: "Shows", kind: .show, changedAt: stamp) }
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var value = (width: 1920, stamp: 1, hole: false, waits: false)
        func change(_ body: (inout (width: Int, stamp: Int, hole: Bool, waits: Bool)) -> Void) { lock.withLock { body(&value) } }
        var now: (width: Int, stamp: Int, hole: Bool, waits: Bool) { lock.withLock { value } }
    }

    /// One show, one episode in `width`. `hole`: a full page of episodes, and then nothing, though there is more. `waits`: the list of the shows is held back.
    private func server(_ state: State) -> PXData {
        let server = PXData()
        server.reply = { one in
            if one.path == "/library/sections/all" { return PXData.json(["Directory": [["key": "1", "title": "Shows", "type": "show", "contentChangedAt": state.now.stamp]]]) }
            if one.query["type"] == "2" {
                for _ in 0..<1_000 where state.now.waits { try await Task.sleep(for: .milliseconds(5)) }
                return PXData.json(["Metadata": (one.start ?? 0) > 0 ? [] : [PXData.item(10, "Show", ["type": "show", "leafCount": 1])], "totalSize": 1])
            }
            let count = state.now.hole ? 1_000 : 1, width = state.now.width
            let page = (one.start ?? 0) > 0 ? [] : (0..<count).map {
                PXData.item(50_000 + $0, "Part \($0)", ["type": "episode", "grandparentRatingKey": "10", "parentIndex": 1, "index": $0 + 1, "Media": [["id": 1, "width": width, "height": width * 9 / 16]]])
            }
            return PXData.json(["Metadata": page, "totalSize": state.now.hole ? 2_000 : count])
        }
        return server
    }
    private func questions(_ server: PXData) -> Int { server.asked.count { $0.query["type"] == "4" } }
    private func known(_ store: PlexTitleStore, _ quality: PlexQuality = .uhd) async -> Bool {
        await PXData.until { await store.arranged(.title, show: .everything, quality: quality).qualities == .known }
    }

    func testAHoleInTheEpisodesIsNotTheirEnd() async throws {
        let state = State(), server = server(state)
        state.change { $0.hole = true }
        let store = PlexTitleStore(library: Self.shows(), client: server, disk: PXData.disk(self), writesAfter: 0.05)
        _ = await PXData.until { let now = await store.arranged(.title, show: .everything, quality: .uhd).qualities; return now != .looking }
        let qualities = await store.arranged(.title, show: .everything, quality: .uhd).qualities
        XCTAssertEqual(qualities, .unknown)
    }

    func testLoadAgainReadsTheEpisodesAgain() async throws {
        let state = State(), server = server(state), store = PlexTitleStore(library: Self.shows(), client: server, disk: PXData.disk(self), writesAfter: 0.05)
        let first = await known(store)
        XCTAssertTrue(first)
        state.change { $0.width = 3840 }
        try await store.loadAgain()
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).titles.count == 1 }
        let found = await store.arranged(.title, show: .everything, quality: .uhd).titles.count
        XCTAssertEqual(found, 1)
        XCTAssertEqual(questions(server), 2)
    }

    /// The mark of the Watch page on a library that is on disk and that nobody has opened in this run.
    func testAMarkOnALibraryFromDiskIsThereWhenItIsOpened() async throws {
        let state = State(), server = server(state), disk = PXData.disk(self)
        _ = await known(PlexTitleStore(library: Self.shows(), client: server, disk: disk, writesAfter: 0.05))
        let store = PlexTitleStore(library: Self.shows(), client: server, disk: disk, writesAfter: 0.05), before = server.asked.count
        await store.set(.yes, place: 0, of: [PlexItemID("10")!])
        let title = await store.arranged(.title, show: .everything).titles.first
        XCTAssertEqual(title?.watched, .yes)
        XCTAssertEqual(server.asked.count, before)
    }

    func testAServerThatDoesNotSayWhenItChangedIsAskedAgainAfterARestart() async throws {
        let state = State(), server = server(state), disk = PXData.disk(self)
        state.change { $0.stamp = 0 }
        _ = await known(PlexTitleStore(library: Self.shows(0), client: server, disk: disk, writesAfter: 0.05))
        state.change { $0.width = 3840 }
        let store = PlexTitleStore(library: Self.shows(0), client: server, disk: disk, writesAfter: 0.05)
        _ = await PXData.until { await store.arranged(.title, show: .everything, quality: .uhd).titles.count == 1 }
        let found = await store.arranged(.title, show: .everything, quality: .uhd).titles.count
        XCTAssertEqual(found, 1)
    }

    /// A filter that is chosen while the list is asked for once more, and nothing turns out to be new: the wall must not say "Looking…" for good.
    @MainActor func testTheWallDoesNotGoOnLookingForGood() async throws {
        let state = State(), server = server(state)
        state.change { $0.stamp = 0 }
        let store = PlexTitleStore(library: Self.shows(0), client: server, disk: PXData.disk(self), writesAfter: 0.05), catalog = PlexCatalog(store: store)
        catalog.arrange(.title, show: .everything, quality: .hd1080)
        _ = await PXData.until { catalog.qualities == .known && catalog.count == 1 }
        XCTAssertEqual(catalog.qualities, .known)
        state.change { $0.waits = true }
        catalog.check()
        try await Task.sleep(for: .milliseconds(100))
        catalog.arrange(.title, show: .everything, quality: .sd)
        try await Task.sleep(for: .milliseconds(100))
        state.change { $0.waits = false }
        _ = await PXData.until { catalog.qualities == .known }
        XCTAssertEqual(catalog.qualities, .known, "the wall says: \(PlexWallWords.nothing(.everything, quality: .sd, known: catalog.qualities))")
    }
}

/// The look at the first picture of a film from a server.
@MainActor
final class HuntP202LookTests: XCTestCase {
    private var px: PXPlay!
    override func tearDown() { px?.end(); px = nil }

    private func address(_ px: PXPlay) throws -> URL {
        let media = try XCTUnwrap(px.item("100000")["Media"] as? [[String: Any]]), part = try XCTUnwrap(media.first?["Part"] as? [[String: Any]]).first
        let key = try XCTUnwrap(part?["key"] as? String)
        return try XCTUnwrap(URL(string: key + "?X-Plex-Token=\(px.standIn.serverToken)", relativeTo: px.standIn.server)?.absoluteURL)
    }

    /// The packets of the first two seconds after a jump to `place`, in words.
    private func packets(_ demuxer: Demuxer, _ count: Int = 60) -> [String] {
        var found: [String] = []
        while found.count < count, case .packet(let packet) = demuxer.readPacket() { found.append("\(packet.streamIndex) \(packet.pts) \(packet.pointer.pointee.size)") }
        return found
    }

    /// What is read after the look is what was read without it, at the start and in the middle.
    func testNothingOfTheFilmIsMissingAfterTheLook() throws {
        for file in ["pattern-h264-aac.mkv", "pattern-h264-aac.mp4", "pattern-mpeg2-mp2.ts", "pattern-xvid-mp3.avi", "pattern-flv1-mp3.flv", "hdr10-vp9.webm", "hdr10-pq.mp4", "pattern-hevc10-ac3-vorbis.mkv"] {
            let px = try PXPlay(media: [try PXSeam.fixture(file)])
            defer { px.end() }
            let url = try address(px)
            for place in [0.0, 5] {
                let plain = try Demuxer(url: url), looked = try MediaProbe.open(url).demuxer
                XCTAssertTrue(plain.isFilmFromServer, file)
                if place == 0 { XCTAssertEqual(packets(looked), packets(try Demuxer(url: url)), "\(file): without a jump") }
                try plain.seek(to: place)
                try looked.seek(to: place)
                XCTAssertEqual(packets(looked), packets(plain), "\(file) at \(place)")
            }
        }
    }

    /// The server goes away in the middle of the look: the opening ends in a time a person waits, and the film is HDR when it goes on.
    func testAServerThatGoesAwayDuringTheLook() throws {
        px = try PXPlay(media: [try PXSeam.fixture("hdr10-pq.mkv")])
        let standIn = px.standIn, first = P202Once()
        Demuxer.beforeReadOf = { demuxer in
            guard !demuxer.url.isFileURL, first.take() else { return }
            try? standIn.fault("gone")
        }
        defer { Demuxer.beforeReadOf = nil }
        let back = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in try? standIn.faultsOff() }
        defer { back.invalidate() }
        let began = Date(), model = px.play(["100000"], from: .beginning)
        print(String(format: "P202 gone for 3 s in the look: %.1f s, %@, %@", Date().timeIntervalSince(began), "\(model.status)", model.info?.primaryVideo?.hdr.formatLabel ?? "-"))
        K6.spin(20) { model.isPlaying && model.currentTime > 0.2 }
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.info?.primaryVideo?.hdr.format, .hdr10)
        XCTAssertLessThan(Date().timeIntervalSince(began), 25)
    }

    /// The same when the server only breaks this one connection and answers the next.
    func testAConnectionThatBreaksDuringTheLook() throws {
        for after in 0...4 {
            let px = try PXPlay(media: [try PXSeam.fixture("hdr10-pq.mkv")])
            defer { px.end() }
            try px.standIn.fault("close", ["bytes": "30000", "after": "\(after)", "next": "1", "path": "/library/parts*"])
            let began = Date(), model = px.play(["100000"], from: .beginning)
            print(String(format: "P202 broken at request %d: %.1f s, %@, %@", after, Date().timeIntervalSince(began), "\(model.status)", model.info?.primaryVideo?.hdr.formatLabel ?? "-"))
            XCTAssertTrue(model.isPlaying, "\(after)")
            XCTAssertEqual(model.info?.primaryVideo?.hdr.format, .hdr10, "\(after)")
            XCTAssertLessThan(model.currentTime, 4, "\(after): from the start")
            model.close()
        }
    }

    /// Closed while it looks: the opening is over at once.
    func testAClosedWindowEndsTheLook() throws {
        px = try PXPlay(media: [try PXSeam.fixture("hdr10-pq.mkv")])
        let url = try address(px), token = IOInterruptToken(), first = P202Once()
        Demuxer.beforeReadOf = { _ in if first.take() { token.cancel() } }
        defer { Demuxer.beforeReadOf = nil }
        let began = Date()
        _ = try? MediaProbe.open(url, interrupt: token)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
    }

    /// Without ranges nothing is read twice: the film plays as before.
    func testAServerWithoutRangesIsNotLookedAt() throws {
        px = try PXPlay(media: [try PXSeam.fixture("hdr10-pq.mkv")])
        try px.standIn.fault("noranges")
        let url = try address(px), demuxer = try Demuxer(url: url)
        XCTAssertFalse(demuxer.isFilmFromServer)
        XCTAssertEqual(packets(try MediaProbe.open(url).demuxer), packets(demuxer))
    }
}

private final class P202Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
}
