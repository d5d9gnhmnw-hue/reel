import QuartzCore
import XCTest
@testable import Reel

/// A server that is a function: what it was asked is written down. Nothing leaves the process. (PX-DATA)
final class PXData: PlexServing, @unchecked Sendable {
    typealias Asked = (path: String, query: [String: String], start: Int?, size: Int?)
    let server = PlexServerKey(machineIdentifier: "stand-in-machine-1")
    private let lock = NSLock()
    private var log: [Asked] = []
    private var busy = 0, most = 0, stopped = 0
    private var limits: [Double] = []
    var reply: @Sendable (Asked) async throws -> Data = { _ in Data(#"{"MediaContainer":{}}"#.utf8) }

    var asked: [Asked] { lock.withLock { log } }
    var peak: Int { lock.withLock { most } }
    var canceled: Int { lock.withLock { stopped } }
    /// The seconds each picture was given.
    var patience: [Double] { lock.withLock { limits } }

    private func answer(_ one: Asked) async throws(PlexError) -> Data {
        lock.withLock { log.append(one); busy += 1; most = max(most, busy) }
        defer { lock.withLock { busy -= 1 } }
        do {
            return try await reply(one)
        } catch is CancellationError {
            lock.withLock { stopped += 1 }
            throw .canceled
        } catch {
            throw error as? PlexError ?? .noNetwork
        }
    }

    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer {
        let headers = Dictionary(request.headers, uniquingKeysWith: { $1 })
        let data = try await answer((request.path, Dictionary(request.query, uniquingKeysWith: { $1 }),
                                     headers["X-Plex-Container-Start"].flatMap(Int.init), headers["X-Plex-Container-Size"].flatMap(Int.init)))
        return try PlexJSON.decode(Answer.self, from: data, maxBytes: request.maxBytes)
    }

    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data {
        lock.withLock { limits.append(seconds) }
        let data = try await answer((path, Dictionary(query, uniquingKeysWith: { $1 }), nil, nil))
        if data.count > maxBytes { throw .tooLarge }
        return data
    }

    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia { throw .noNetwork }
    func connection() async -> PlexConnection? { nil }

    // MARK: A library that can be changed while a test runs

    static func item(_ number: Int, _ name: String? = nil, _ more: [String: Any] = [:]) -> [String: Any] {
        var item: [String: Any] = ["ratingKey": "\(number)", "type": "movie", "title": name ?? "Film \(number)", "year": 1950 + number % 70, "addedAt": 1_700_000_000 + number,
                                   "duration": (60 + number % 90) * 60_000, "thumb": "/library/metadata/\(number)/thumb/1"]
        item.merge(more) { $1 }
        return item
    }

    static func json(_ body: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: ["MediaContainer": body]) }

    static func library(_ stamp: Int = 1) -> PlexLibrary { PlexLibrary(id: "1", title: "Films", kind: .movie, changedAt: stamp) }

    final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [[String: Any]]
        private var stampKept = 1
        init(_ items: [[String: Any]]) { kept = items }
        var items: [[String: Any]] { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
        var stamp: Int { get { lock.withLock { stampKept } } set { lock.withLock { stampKept = newValue } } }

        func change(_ number: Int, _ values: [String: Any]) {
            lock.withLock {
                for index in kept.indices where kept[index]["ratingKey"] as? String == "\(number)" { kept[index].merge(values) { $1 } }
            }
        }

        /// The sections list, pages of the library and single titles. `paging`: "ignored", "samepage", "nototal", "wrongtotal".
        func answer(_ one: Asked, paging: String = "") -> Data {
            let items = items
            if one.path == "/library/sections/all" { return PXData.json(["Directory": [["key": "1", "title": "Films", "type": "movie", "contentChangedAt": stamp]]]) }
            if one.path.hasPrefix("/library/metadata/") {
                let ids = Set(one.path.dropFirst("/library/metadata/".count).split(separator: ",").map(String.init))
                return PXData.json(["Metadata": items.filter { ids.contains($0["ratingKey"] as? String ?? "") }])
            }
            var start = one.start ?? 0
            let size = one.size ?? items.count
            if paging == "samepage" { start = 0 }
            let page = paging == "ignored" ? items : Array(items.dropFirst(start).prefix(size))
            var body: [String: Any] = ["Metadata": page]
            if paging == "" || paging == "samepage" { body["totalSize"] = items.count }
            if paging == "wrongtotal" { body["totalSize"] = items.count + 5_000 }
            return PXData.json(body)
        }
    }

    static func server(_ world: World, paging: String = "") -> PXData {
        let server = PXData()
        server.reply = { world.answer($0, paging: paging) }
        return server
    }

    static func disk(_ test: XCTestCase, pictures: Int = PlexDisk.pictureLimit) -> PlexDisk {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("px-data-\(UUID().uuidString)", isDirectory: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return PlexDisk(root: root, pictureLimit: pictures)
    }

    static func until(_ yes: () async -> Bool) async -> Bool {
        for _ in 0..<500 { if await yes() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return false
    }

    /// How long the main thread did not answer, at most, since `reset`.
    final class Watch: @unchecked Sendable {
        private let lock = NSLock()
        private var most = 0.0, isGoing = true
        var longest: Double { lock.withLock { most } }
        func reset() { lock.withLock { most = 0 } }
        func stop() { lock.withLock { isGoing = false } }

        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ isGoing }) {
                    let asked = CACurrentMediaTime(), done = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { done.signal() }
                    done.wait()
                    let took = CACurrentMediaTime() - asked
                    lock.withLock { most = max(most, took) }
                    usleep(500)
                }
            }
        }

        /// The longest standstill while `body` runs, in the best of three rounds: a busy Mac can hold the main thread up once, work on it does so each time.
        @MainActor static func best(_ body: () async -> Void) async -> Double {
            let watch = Watch()
            defer { watch.stop() }
            var best = Double.infinity
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(50))
                watch.reset()
                await body()
                try? await Task.sleep(for: .milliseconds(5))
                best = min(best, watch.longest)
            }
            return best
        }
    }

    /// Seconds that some work takes away from the main thread.
    @concurrent static func seconds(_ work: @Sendable () -> Void) async -> Double {
        let began = CACurrentMediaTime()
        work()
        return CACurrentMediaTime() - began
    }

    /// Holds answers back until a test lets them go.
    final class Door: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        var isOpen: Bool { get { lock.withLock { open } } set { lock.withLock { open = newValue } } }
        func pass() async throws {
            for _ in 0..<1_000 where !isOpen { try await Task.sleep(for: .milliseconds(5)) }
        }
    }
}

final class PlexTitleStoreTests: XCTestCase {
    private func store(_ server: PXData, _ disk: PlexDisk, stamp: Int = 1) -> PlexTitleStore {
        PlexTitleStore(library: PXData.library(stamp), client: server, disk: disk, writesAfter: 0.05)
    }

    /// Bytes the program holds from the allocator.
    private func inUse() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }

    private func names(_ store: PlexTitleStore, _ sort: PlexSort = .title, _ show: PlexShow = .everything) async -> [String] {
        await store.arranged(sort, show: show).titles.map(\.title)
    }

    private func films(_ count: Int) -> PXData.World { PXData.World((0..<count).map { PXData.item($0) }) }

    func testTheFirstPageIsThereBeforeTheRest() async throws {
        let world = films(2_500), door = PXData.Door(), server = PXData()
        server.reply = { one in
            if one.start ?? 0 > 0 { try await door.pass() }
            return world.answer(one)
        }
        let store = store(server, PXData.disk(self))
        let first = await names(store)
        XCTAssertEqual(first.count, 120, "the rest has not been answered yet")
        XCTAssertEqual(server.asked.first?.size, 120)
        door.isOpen = true
        let whole = await PXData.until { await self.names(store).count == 2_500 }
        XCTAssertTrue(whole)
        XCTAssertEqual(server.asked.map { $0.size }, [120, 1_000, 1_000, 1_000])
        XCTAssertEqual(server.asked.map { $0.start }, [0, 120, 1_120, 2_120])
    }

    func testALibrarySeenBeforeIsThereWithoutAsking() async throws {
        let world = films(300), server = PXData.server(world), disk = PXData.disk(self)
        let first = store(server, disk)
        _ = await names(first)
        let written = await PXData.until { await self.names(first).count == 300 && disk.writes > 0 }
        XCTAssertTrue(written)
        let again = PXData.server(world), second = store(again, disk)
        let found = await names(second)
        XCTAssertEqual(found.count, 300)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(again.asked.count, 0)
        XCTAssertEqual(disk.onMainThread, 0)
        let original = await names(first)
        XCTAssertEqual(found, original)
    }

    func testOneRequestSaysThatNothingChangedAndNothingIsTouched() async throws {
        let world = films(300), server = PXData.server(world), disk = PXData.disk(self)
        let store = store(server, disk)
        _ = await names(store)
        let read = await PXData.until { disk.writes == 1 }
        XCTAssertTrue(read)
        let before = server.asked.count
        await store.check()
        XCTAssertEqual(server.asked.count, before + 1)
        XCTAssertEqual(disk.writes, 1)
        // The stamp moves but the titles are the same: read again, nothing swapped, only the stamp written.
        let changes = await store.changes()
        let heard = Task { for await _ in changes { return true }; return false }
        world.stamp = 2
        await store.check()
        XCTAssertEqual(disk.writes, 2)
        world.items += [PXData.item(9_000, "Zulu")]
        world.stamp = 3
        await store.check()
        let told = await heard.value
        XCTAssertTrue(told)
        let found = await names(store)
        XCTAssertEqual(found.count, 301)
        XCTAssertEqual(found.last, "Zulu")
    }

    func testNamesAreOrderedAsTheFinderDoesAndTheOtherOrdersHold() async throws {
        let world = PXData.World([PXData.item(1, "Film 10", ["year": 2001, "addedAt": 3, "duration": 100_000]),
                                  PXData.item(2, "film 2", ["year": 2003, "addedAt": 1, "duration": 300_000, "viewOffset": 1_000]),
                                  PXData.item(3, "The Alpha", ["titleSort": "Alpha", "year": 2001, "addedAt": 2, "duration": 200_000, "viewCount": 1])])
        let store = store(PXData.server(world), PXData.disk(self))
        var found = await names(store)
        XCTAssertEqual(found, ["The Alpha", "film 2", "Film 10"])
        found = await names(store, .added)
        XCTAssertEqual(found, ["Film 10", "The Alpha", "film 2"])
        found = await names(store, .year)
        XCTAssertEqual(found, ["film 2", "The Alpha", "Film 10"], "the newest year first, names between equals")
        found = await names(store, .duration)
        XCTAssertEqual(found, ["Film 10", "The Alpha", "film 2"])
        found = await names(store, .title, .unwatched)
        XCTAssertEqual(found, ["Film 10"])
        found = await names(store, .title, .inProgress)
        XCTAssertEqual(found, ["film 2"])
    }

    func testPagingThatGoesWrongEndsAndNoTitleComesTwice() async throws {
        for (paging, expected, atMost) in [("ignored", 1_500, 3), ("samepage", 1_000, 3), ("nototal", 2_300, 6), ("wrongtotal", 2_300, 6)] {
            let server = PXData.server(films(2_300), paging: paging), store = store(server, PXData.disk(self))
            try await store.loadAgain()
            let found = await store.arranged(.title, show: .everything)
            XCTAssertEqual(found.titles.count, expected, paging)
            XCTAssertEqual(Set(found.titles.map(\.id)).count, expected, paging)
            XCTAssertLessThanOrEqual(server.asked.count, atMost, paging)
        }
    }

    func testDamagedForeignAndOlderFilesAreThrownAwayAndReadAnew() async throws {
        let title = PlexTitle(id: PlexItemID("7")!, title: "Old", sortTitle: "Old")
        let good = PlexTitleFile.data(.init(changedAt: 1, titles: [title]), owner: "me")
        XCTAssertEqual(PlexTitleFile.read(good, owner: "me")?.titles, [title])
        XCTAssertNil(PlexTitleFile.read(good, owner: "another server"))
        XCTAssertNil(PlexTitleFile.read(good.dropLast(), owner: "me"))
        XCTAssertNil(PlexTitleFile.read(Data(), owner: "me"))
        XCTAssertNil(PlexTitleFile.read(Data(repeating: 7, count: 500), owner: "me"))
        for at in stride(from: 0, to: good.count, by: 3) {
            var bad = good
            bad[at] ^= 0x40
            XCTAssertNil(PlexTitleFile.read(bad, owner: "me"), "byte \(at)")
        }

        let server = PXData.server(films(30)), disk = PXData.disk(self)
        let name = PlexDisk.name([server.server.raw, "1"])
        disk.write(Data("not a title file".utf8), server.server, name, .titles, generation: disk.generation(PXNet.key))
        let found = await names(store(server, disk))
        XCTAssertEqual(found.count, 30)
        XCTAssertGreaterThan(server.asked.count, 0)
    }

    /// (A later version would have another number: it is made here by hand, with a right checksum.)
    func testAFileOfAnotherVersionReadsAsNothing() {
        var bytes = PlexBytes()
        bytes.add(UInt32(0x5258_5054))
        bytes.add(UInt16(PlexTitleFile.version + 1))
        bytes.add("me")
        bytes.data.append(contentsOf: Data(repeating: 0, count: 64))
        XCTAssertNil(PlexTitleFile.read(bytes.data, owner: "me"))
    }

    func testAMarkShowsAtOnceAndHoldsUntilTheServerSaysTheSame() async throws {
        let world = films(10), server = PXData.server(world), disk = PXData.disk(self)
        let store = store(server, disk)
        _ = await names(store)
        let id = PlexItemID("3")!
        func watched() async -> PlexWatched? { await store.arranged(.title, show: .everything).titles.first { $0.id == id }?.watched }
        await store.set(.yes, place: 0, of: [id])
        var now = await watched()
        XCTAssertEqual(now, .yes)
        // The server does not know yet.
        world.stamp = 2
        await store.check()
        now = await watched()
        XCTAssertEqual(now, .yes, "the mark is not taken back by an answer that has not heard of it")
        // It is kept over a restart.
        let second = self.store(server, disk, stamp: 2)
        let kept = await second.arranged(.title, show: .unwatched).titles.count
        XCTAssertEqual(kept, 9)
        // The server has it; from then on the server is believed again.
        world.change(3, ["viewCount": 1])
        world.stamp = 3
        await store.check()
        world.change(3, ["viewCount": 0])
        world.stamp = 4
        await store.check()
        now = await watched()
        XCTAssertEqual(now, .no)
        // Somebody watched it elsewhere after the mark: that wins.
        await store.set(.no, place: 0, of: [id])
        world.change(3, ["viewCount": 1, "lastViewedAt": Date().timeIntervalSince1970 + 60])
        world.stamp = 5
        await store.check()
        now = await watched()
        XCTAssertEqual(now, .yes)
    }

    func testAPostersColorIsKeptWithItsTitle() async throws {
        let disk = PXData.disk(self), server = PXData.server(films(5)), first = store(server, disk)
        try await first.loadAgain()
        _ = await names(first)
        await first.ground(0x336699, of: "/library/metadata/2/thumb/1")
        var found = await first.arranged(.title, show: .everything).titles.first { $0.id.raw == "2" }
        XCTAssertEqual(found?.ground, 0x336699)
        let written = await PXData.until { disk.writes == 2 }
        XCTAssertTrue(written)
        found = await store(server, disk).arranged(.title, show: .everything).titles.first { $0.id.raw == "2" }
        XCTAssertEqual(found?.ground, 0x336699)
    }

    func testTitlesFromDiskAreAskedAboutOnceWhenTheyAreSeen() async throws {
        let world = films(200), disk = PXData.disk(self)
        let first = store(PXData.server(world), disk)
        try await first.loadAgain()
        world.change(5, ["viewCount": 2])
        let server = PXData.server(world), second = store(server, disk)
        _ = await names(second)
        let ids = (0..<40).map { PlexItemID("\($0)")! }
        await second.seen(ids)
        await second.seen(ids)
        XCTAssertEqual(server.asked.count, 1)
        XCTAssertEqual(server.asked.first?.path.split(separator: ",").count, 40)
        let unwatched = await second.arranged(.title, show: .unwatched).titles.count
        XCTAssertEqual(unwatched, 199)
    }

    func testWithoutAServerWhatWasSeenStaysAndTheReasonIsKnown() async throws {
        let disk = PXData.disk(self), first = store(PXData.server(films(50)), disk)
        try await first.loadAgain()
        let server = PXData()
        server.reply = { _ in throw PlexError.unreachable(server: "Den") }
        let second = store(server, disk, stamp: 9)
        let found = await names(second)
        XCTAssertEqual(found.count, 50)
        await second.check()
        let trouble = await second.trouble()
        XCTAssertEqual(trouble, .unreachable(server: "Den"))
        let still = await names(second)
        XCTAssertEqual(still.count, 50)
    }

    func testAfterForgettingNothingIsWrittenAgain() async throws {
        let server = PXData.server(films(20)), disk = PXData.disk(self)
        let store = store(server, disk)
        try await store.loadAgain()
        XCTAssertTrue(FileManager.default.fileExists(atPath: disk.url(server.server, PlexDisk.name([server.server.raw, "1"]), .titles).path))
        PlexData.forgetAll(disk: disk)
        await store.set(.yes, place: 0, of: [PlexItemID("1")!])
        try? await store.loadAgain()
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.root.path))
    }

    /// 20,000 films of the stand-in: how many requests, how large on disk, and nothing the second time.
    func testTwentyThousandFilmsAreReadOnceAndKeptSmall() async throws {
        let standIn = try PlexStandIn()
        let transport = PlexURLTransport()
        defer { transport.close(); standIn.stop() }
        let (client, _, _) = try await PXNet.client(standIn, transport: transport)
        let found = try await client.send(PlexRequest<PlexAnswer>(path: "/library/sections/all")).MediaContainer.directories.items
        let section = try XCTUnwrap(found.first)
        let library = PlexLibrary(id: section.key, title: section.title, kind: .movie, changedAt: section.changedAt), disk = PXData.disk(self)
        try standIn.reset()
        let store = PlexTitleStore(library: library, client: client, disk: disk)
        try await store.loadAgain()
        let all = await store.arranged(.title, show: .everything)
        // Ten are damaged on purpose, their name a number and their year a word: none is lost for that.
        XCTAssertEqual(all.titles.count, 20_000)
        XCTAssertEqual(all.titles.filter { $0.title == "17" && $0.year == 0 && $0.duration == 0 }.count, 10)
        XCTAssertEqual(try standIn.counts().total, 21)
        let size = disk.bytes(.titles)
        XCTAssertLessThan(size, 4 << 20)
        print("PX-DATA 20,000 titles: \(size) bytes on disk")

        try standIn.reset()
        let held = inUse()
        let second = PlexTitleStore(library: library, client: client, disk: disk)
        let started = ContinuousClock.now
        let again = await second.arranged(.title, show: .everything)
        print("PX-DATA 20,000 titles from disk, ordered (debug build): \(ContinuousClock.now - started)")
        // The store's titles, its search keys, and the arrangement that was handed out.
        let taken = inUse() - held
        print("PX-DATA 20,000 titles in memory: \(taken) bytes")
        XCTAssertLessThan(taken, 16 << 20)
        XCTAssertEqual(again.titles.count, all.titles.count)
        await second.check()
        XCTAssertEqual(try standIn.counts().total, 1)
    }
}
