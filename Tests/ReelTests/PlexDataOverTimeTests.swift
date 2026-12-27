import XCTest
@testable import Reel

/// What has to stay right while Reel stays open: marks from other devices, Clear, a list with a hole, a server that says little, a mark that was taken.
final class PlexDataOverTimeTests: XCTestCase {
    private func films(_ count: Int) -> PXData.World { PXData.World((0..<count).map { PXData.item($0) }) }

    private func store(_ server: PXData, _ disk: PlexDisk, stamp: Int = 1) -> PlexTitleStore {
        PlexTitleStore(library: PXData.library(stamp), client: server, disk: disk, writesAfter: 0.05)
    }

    private func all(_ store: PlexTitleStore, _ show: PlexShow = .everything) async -> [PlexTitle] { await store.arranged(.title, show: show).titles }
    private func watched(_ number: Int, _ store: PlexTitleStore) async -> PlexWatched? { await all(store).first { $0.id == id(number) }?.watched }
    private func id(_ number: Int) -> PlexItemID { PlexItemID("\(number)")! }

    /// Reports that are taken, or refused with an error. `during` runs while one is on its way.
    private struct Reports: PlexReporting {
        var error: PlexError?
        var during: @Sendable () async -> Void = {}
        func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
        func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {
            await during()
            if let error { throw error }
        }
        func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
        func sendWaiting() async {}
        func waiting() async -> Int { 0 }
    }

    // MARK: Marks from other devices

    /// The window comes to the front an hour after a film was watched on the television. The library itself did not change.
    @MainActor func testWhatWasWatchedElsewhereAppearsWithTheNextLook() async throws {
        for fromDisk in [false, true] {
            let world = films(50), disk = PXData.disk(self), server = PXData.server(world)
            if fromDisk { try await store(PXData.server(world), disk).loadAgain() }
            let catalog = PlexCatalog(store: store(server, disk))
            catalog.arrange(.title, show: .everything)
            var ok = await PXData.until { await MainActor.run { catalog.count == 50 } }
            XCTAssertTrue(ok)
            catalog.wants(0..<20, velocity: 0)
            ok = await PXData.until { !fromDisk || server.asked.count == 1 }
            XCTAssertTrue(ok)
            try await Task.sleep(for: .milliseconds(100))
            for (look, number) in [5, 6].enumerated() {
                let before = server.asked.count
                world.change(number, ["viewCount": 1, "lastViewedAt": Date().timeIntervalSince1970])
                catalog.check()
                ok = await PXData.until { await MainActor.run { (0..<20).contains { catalog.title(at: $0)?.id.raw == "\(number)" && catalog.title(at: $0)?.watched == .yes } } }
                XCTAssertTrue(ok, "from disk \(fromDisk), look \(look)")
                XCTAssertEqual(server.asked.count - before, 2, "did it change, and the marks of what is in view")
                // The wall says again what it shows: nothing more to ask.
                catalog.wants(0..<20, velocity: 0)
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertEqual(server.asked.count - before, 2)
            }
        }
    }

    @MainActor func testMoreTitlesInViewThanOneQuestionHoldsAreAllAskedAbout() async throws {
        let world = films(400), disk = PXData.disk(self), server = PXData.server(world)
        try await store(PXData.server(world), disk).loadAgain()
        let catalog = PlexCatalog(store: store(server, disk))
        catalog.arrange(.title, show: .everything)
        var ok = await PXData.until { await MainActor.run { catalog.count == 400 } }
        XCTAssertTrue(ok)
        for _ in 0..<3 { catalog.wants(0..<184, velocity: 0) }
        ok = await PXData.until { server.asked.count == 2 }
        XCTAssertTrue(ok)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.asked.map { $0.path.split(separator: ",").count }, [120, 64])
        let asked = Set(server.asked.flatMap { $0.path.dropFirst("/library/metadata/".count).split(separator: ",").map(String.init) })
        XCTAssertEqual(asked, Set((0..<184).compactMap { catalog.title(at: $0)?.id.raw }))
    }

    // MARK: Clear

    func testAfterClearAnOpenWindowGoesOn() async throws {
        let world = films(50), disk = PXData.disk(self), server = PXData(), picture = PlexPicturesTests.png(380, 570)
        server.reply = { $0.path.hasPrefix("/photo") ? picture : world.answer($0) }
        let pictures = PlexPictures(client: server, disk: disk), store = store(server, disk)
        func key(_ number: Int) -> PlexPictureKey { PlexPictureKey(server: server.server, path: "/library/metadata/\(number)/thumb/1", size: .standard) }
        try await store.loadAgain()
        _ = await pictures.load(key(1), urgency: .inView)
        // What a film that plays may still need.
        let certificate = disk.root.appendingPathComponent("Certificates/one.pem")
        try FileManager.default.createDirectory(at: certificate.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("chain".utf8).write(to: certificate)
        var size = await PlexData.size(disk: disk)
        XCTAssertGreaterThan(size, picture.count)

        await PlexData.clear(disk: disk)
        size = await PlexData.size(disk: disk)
        XCTAssertEqual(size, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: certificate.path))
        for number in 2..<12 {
            let image = await pictures.load(key(number), urgency: .inView)
            XCTAssertNotNil(image, "\(number)")
        }
        XCTAssertGreaterThan(disk.bytes(.picture), 0, "kept again")
        world.items += [PXData.item(900, "New")]
        try await store.loadAgain()
        let found = await all(store).count
        XCTAssertEqual(found, 51)
        XCTAssertGreaterThan(disk.bytes(.titles), 0)
    }

    // MARK: The main thread

    /// A page is made while somebody's files are being removed.
    @MainActor func testAPageNeverWaitsForTheDisk() async {
        let disk = PXData.disk(self), server = PXData(), data = Data(repeating: 7, count: 100)
        var best = (wait: Double.infinity, work: 0.0)
        for _ in 0..<3 {
            await Task.detached { for number in 0..<3_000 { disk.write(data, server.server, PlexDisk.name(["\(number)"]), .picture, generation: disk.generation(server.server)) } }.value
            let done = PXNet.Switch(false), took = PXNet.Switch(0.0)
            let work = Task.detached { took.value = await PXData.seconds { PlexData.forgetAll(disk: disk) }; done.value = true }
            var longest = 0.0
            while !done.value {
                let began = CACurrentMediaTime()
                let desk = PlexData.desk(server: PXNet.server([]), client: server, reports: Reports(), disk: disk)
                _ = desk.catalog(PXData.library())
                longest = max(longest, CACurrentMediaTime() - began)
                usleep(200)
            }
            await work.value
            if longest < best.wait { best = (longest, took.value) }
        }
        print("PX-DATA removing 3,000 files takes \(best.work) s, a page waits \(best.wait) s at most")
        XCTAssertLessThan(best.wait, best.work / 4)
    }

    /// The pages ask on the main thread for what was seen last.
    @MainActor func testWhatWasSeenLastIsReadAwayFromTheMainThread() async throws {
        let disk = PXData.disk(self), queries = PlexQueries(client: PXData.server(films(5)), disk: disk)
        let library = try await queries.libraries()[0]
        _ = try await queries.newest(in: library, limit: 5)
        let desk = PlexData.desk(server: PXNet.server([]), client: PXData(), reports: Reports(), disk: disk)
        let seen = try XCTUnwrap(desk.queries as? any PlexRemembering)
        let libraries = await seen.seenLibraries(), newest = await seen.seenNewest(in: library), started = await seen.seenStarted()
        XCTAssertEqual(libraries, [library])
        XCTAssertEqual(newest?.count, 5)
        XCTAssertNil(started)
        XCTAssertEqual(disk.onMainThread, 0)
    }

    // MARK: Lists

    /// One page comes back without titles: that is no smaller library.
    func testAHoleInTheListLeavesTheOldOne() async throws {
        for hole in [#"{"MediaContainer":{}}"#, #"{"MediaContainer":{"totalSize":5000,"Metadata":[]}}"#] {
            let world = films(5_000), disk = PXData.disk(self), broken = PXNet.Switch(false), server = PXData()
            server.reply = { one in broken.value && (one.start ?? 0) > 2_000 ? Data(hole.utf8) : world.answer(one) }
            let store = store(server, disk)
            try await store.loadAgain()
            broken.value = true
            world.stamp = 2
            await store.check()
            var found = await all(store).count
            XCTAssertEqual(found, 5_000)
            let trouble = await store.trouble()
            XCTAssertEqual(trouble, .notUnderstood(what: "list"))
            // The file still holds the old list with the old stamp: the next look reads it again.
            broken.value = false
            world.items += [PXData.item(9_000)]
            await store.check()
            found = await all(store).count
            XCTAssertEqual(found, 5_001)
        }
    }

    /// The same in the very first reading: what came is shown, and it does not count as all.
    func testAHoleInTheFirstReadingIsFilledWithTheNextLook() async throws {
        let world = films(5_000), disk = PXData.disk(self), broken = PXNet.Switch(true), server = PXData()
        server.reply = { one in broken.value && (one.start ?? 0) > 2_000 ? Data(#"{"MediaContainer":{}}"#.utf8) : world.answer(one) }
        let first = store(server, disk)
        try? await first.loadAgain()
        var found = await all(first).count
        XCTAssertEqual(found, 2_120)
        broken.value = false
        // In this run, and in one that starts from the file.
        let second = store(server, disk)
        await second.check()
        found = await all(second).count
        XCTAssertEqual(found, 5_000)
        await first.check()
        found = await all(first).count
        XCTAssertEqual(found, 5_000)
    }

    /// The window opens with the remembered libraries, whose number may be older than the one the titles were read with.
    func testARememberedLibraryIsNoReasonToReadEverythingAgain() async throws {
        let world = films(2_500), disk = PXData.disk(self), first = PXData.server(world)
        let library = try await PlexQueries(client: first, disk: disk).libraries()[0]
        let store = PlexTitleStore(library: library, client: first, disk: disk)
        try await store.loadAgain()
        world.stamp = 7
        await store.check()
        // The next run.
        let server = PXData.server(world), queries = PlexQueries(client: server, disk: disk)
        let seen = await queries.seenLibraries()
        let remembered = try XCTUnwrap(seen?.first)
        XCTAssertEqual(remembered.changedAt, 1)
        let second = PlexTitleStore(library: remembered, client: server, disk: disk)
        let found = await all(second).count
        XCTAssertEqual(found, 2_500)
        await second.check()
        XCTAssertEqual(server.asked.count, 1)
        await second.check()
        XCTAssertEqual(server.asked.count, 2)
        // A newer number is a change, as before.
        let later = PXData.server(world), third = PlexTitleStore(library: PXData.library(8), client: later, disk: disk)
        _ = await all(third)
        let reads = await PXData.until { later.asked.count == 4 }
        XCTAssertTrue(reads)
    }

    func testALibraryThatDoesNotSayWhenItChangedIsReadAgain() async throws {
        let world = films(50), disk = PXData.disk(self), server = PXData()
        server.reply = { one in one.path == "/library/sections/all" ? PXData.json(["Directory": [["key": "1", "title": "Films", "type": "movie"]]]) : world.answer(one) }
        let library = try await PlexQueries(client: server, disk: disk).libraries()[0]
        XCTAssertEqual(library.changedAt, 0)
        let first = PlexTitleStore(library: library, client: server, disk: disk)
        try await first.loadAgain()
        world.items += [PXData.item(900, "Brand new")]
        await first.check()
        var found = await all(first).count
        XCTAssertEqual(found, 51)
        world.items += [PXData.item(901, "Newer still")]
        // The next run shows the old list at once and finds the new one by itself.
        let second = PlexTitleStore(library: library, client: server, disk: disk)
        found = await all(second).count
        XCTAssertEqual(found, 51)
        let read = await PXData.until { await self.all(second).count == 52 }
        XCTAssertTrue(read)
    }

    // MARK: Marks set here

    /// Marked as watched, taken by the server, and then three new episodes come before Reel has read the show again.
    func testAShowThatWasMarkedShowsItsNewEpisodes() async throws {
        let world = PXData.World([["ratingKey": "1", "type": "show", "title": "Northline", "leafCount": 10, "viewedLeafCount": 4]]), disk = PXData.disk(self), server = PXData.server(world)
        let library = PlexLibrary(id: "1", title: "Shows", kind: .show, changedAt: 1)
        let store = PlexTitleStore(library: library, client: server, disk: disk, writesAfter: 0.05)
        try await store.loadAgain()
        let catalog = await PlexCatalog(store: store)
        try await catalog.mark([id(1)], watched: true, through: Reports(during: { world.change(1, ["viewedLeafCount": 10]) }))
        var now = await watched(1, store)
        XCTAssertEqual(now, .yes)
        world.change(1, ["leafCount": 13])
        world.stamp = 2
        await store.check()
        now = await watched(1, store)
        XCTAssertEqual(now, .partly(left: 3))
        let unwatched = await all(store, .unwatched).count
        XCTAssertEqual(unwatched, 1)
    }

    /// Marked here, taken by the server, taken back on the television; in this run and, from the file, in the next.
    func testAMarkTheServerTookCanBeTakenBackElsewhere() async throws {
        for nextRun in [false, true] {
            let world = films(3), disk = PXData.disk(self), server = PXData.server(world), first = store(server, disk)
            try await first.loadAgain()
            try await PlexCatalog(store: first).mark([id(1)], watched: true, through: Reports(during: { world.change(1, ["viewCount": 1]) }))
            let name = PlexDisk.name([server.server.raw, "1"])
            let written = await PXData.until { disk.read(server.server, name, .titles, limit: 1 << 20).flatMap { PlexTitleFile.read($0, owner: name) }?.marks.isEmpty == true }
            XCTAssertTrue(written, "a mark the server has is no open mark any more")
            world.change(1, ["viewCount": 0])
            world.stamp = 2
            let store = nextRun ? store(server, disk) : first
            var now = await watched(1, store)
            XCTAssertEqual(now, .yes)
            await store.check()
            now = await watched(1, store)
            XCTAssertEqual(now, .no, "next run \(nextRun)")
        }
    }

    /// Without a word from the server a mark holds, and so it does against pages that were asked for before the server had it.
    func testAMarkHoldsAgainstOlderAnswers() async throws {
        let world = films(2_500), disk = PXData.disk(self)
        try await store(PXData.server(world), disk).loadAgain()
        world.stamp = 2
        let door = PXData.Door(), server = PXData()
        server.reply = { one in if (one.start ?? 0) > 1_500 { try await door.pass() }; return world.answer(one) }
        let store = store(server, disk, stamp: 2)
        _ = await all(store)
        let isReading = await PXData.until { server.asked.count == 4 }
        XCTAssertTrue(isReading)
        // The pages with these films are here already, and they say "not watched".
        try await PlexCatalog(store: store).mark([id(1), id(2)], watched: true, through: Reports(during: { for number in [1, 2] { world.change(number, ["viewCount": 1]) } }))
        await store.set(.yes, place: 0, of: [id(3)])
        world.change(4, ["viewCount": 1])
        await store.set(.yes, place: 0, of: [id(4)])
        await store.seen([id(2), id(4)])   // seen in between: the server says the same
        door.isOpen = true
        await store.check()
        for number in [1, 2, 3, 4] {
            let now = await watched(number, store)
            XCTAssertEqual(now, .yes, "\(number)")
        }
    }

    func testAMarkTheServerRefusesIsTakenBack() async throws {
        let world = films(5), disk = PXData.disk(self), server = PXData.server(world), store = store(server, disk)
        world.change(1, ["viewOffset": 600_000])
        try await store.loadAgain()
        let catalog = await PlexCatalog(store: store), during = PXNet.Switch<PlexWatched?>(nil)
        await store.set(.yes, place: 0, of: [id(1)])   // (a page may show it by itself first)
        let refusal = PlexError.refused(code: 403, serverSays: nil)
        let error = await PXNet.error { try await catalog.mark([self.id(1)], watched: true, through: Reports(error: refusal, during: { during.value = await self.watched(1, store) })) }
        XCTAssertEqual(error, refusal)
        XCTAssertEqual(during.value, .yes, "shown at once")
        let now = await all(store).first { $0.id == id(1) }
        XCTAssertEqual(now?.watched, .partly(left: 0))
        XCTAssertEqual(now?.place, 600)
        // And it is not in the file either.
        let later = await watched(1, self.store(server, disk))
        XCTAssertEqual(later, .partly(left: 0))
    }

    // MARK: Pictures

    /// Four pictures the server never answers, with the real client (which asks each twice): the others come soon, and the four get no turn for a while.
    func testPicturesThatNeverComeLetTheOthersPass() async throws {
        let standIn = try PlexStandIn(), transport = PlexURLTransport()
        defer { transport.close(); standIn.stop() }
        let (client, _, _) = try await PXNet.client(standIn, transport: transport)
        let pictures = PlexPictures(client: client, disk: PXData.disk(self), patience: 0.5, rests: 3)
        func key(_ number: Int) -> PlexPictureKey { PlexPictureKey(server: client.server, path: "/library/metadata/\(100_000 + number)/thumb/1", size: .standard) }
        try standIn.fault("silent", ["seconds": "60", "path": "/photo/:/transcode", "next": "8"])
        let silent = (0..<4).map { number in Task { await pictures.load(key(number), urgency: .inView) } }
        let ok = await PXData.until { pictures.counts.fetched == 4 }
        XCTAssertTrue(ok)
        var began = ContinuousClock.now
        let next = await pictures.load(key(50), urgency: .inView)
        XCTAssertNotNil(next)
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(5))
        for one in silent {
            let image = await one.value
            XCTAssertNil(image)
        }
        // Their cells are made again: no turn, no wait.
        began = .now
        for number in 0..<4 {
            let image = await pictures.load(key(number), urgency: .inView)
            XCTAssertNil(image)
        }
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(0.4))
        XCTAssertEqual(pictures.counts.fetched, 5)
        // After the rest they are asked for again, and now the server answers.
        try await Task.sleep(for: .seconds(3))
        let late = await pictures.load(key(0), urgency: .inView)
        XCTAssertNotNil(late)
    }

    /// What the server is given: less for a poster, which everything else waits behind, than for the one wide picture.
    func testHowLongAPictureMayTake() async {
        let server = PXData()
        server.reply = { _ in PlexPicturesTests.png(38, 57) }
        let pictures = PlexPictures(client: server, disk: PXData.disk(self))
        _ = await pictures.load(PlexPictureKey(server: server.server, path: "/a", size: .large), urgency: .inView)
        _ = await pictures.load(PlexPictureKey(server: server.server, path: "/a", size: .wide(2_560)), urgency: .inView)
        XCTAssertEqual(server.patience, [10, 20])
    }
}
