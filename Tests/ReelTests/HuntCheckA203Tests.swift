import XCTest
@testable import Reel

/// The independent check of lane A203. The stand-in server, the real player and reporter; every wait has a limit.
@MainActor
final class HuntCheckA203MarkTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    private var film: PlexItemID { PlexItemID("100000")! }
    private func place(_ number: String) throws -> Double { ((try px.item(number)["viewOffset"] as? NSNumber)?.doubleValue ?? 0) / 1000 }
    private func isStarted(_ number: String) throws -> Bool { try px.standIn.get("/hubs/continueWatching/items").items.contains { $0["ratingKey"] as? String == number } }
    private func slow(_ path: String, _ milliseconds: Int) throws { try px.standIn.fault("slow", ["delay": "\(milliseconds)", "path": path]) }
    private func closed(_ model: PlayerModel) { model.close(); K6.spin(4) { (try? px.standIn.counts().openSessions.isEmpty) == true } }
    private func waitUntilAsked(_ path: String, _ count: Int = 1) { K6.spin(5) { (try? px.requests(path).count) ?? 0 >= count } }

    private final class Done: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isDone: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    private func begin(_ items: [PlexItemID], watched: Bool) -> Done {
        let done = Done(), reporter = px.reporter
        Task.detached {
            try? await reporter.mark(items, watched: watched, when: Date())
            done.isDone = true
        }
        return done
    }
    private func wait(_ done: Done) { K6.spin(15) { done.isDone }; XCTAssertTrue(done.isDone) }
    private func episode(_ number: String = "4000000") throws -> (model: PlayerModel, show: PlexItemID) {
        px = try PXPlay(long: true)
        let model = px.play([number], from: .beginning)
        return (model, try XCTUnwrap(PlexItemID(try XCTUnwrap(px.item(number)["grandparentRatingKey"] as? String))))
    }

    /// A film that PLAYS (nobody pressed Pause), is marked, and is closed while the mark is on its way.
    func testAPlayingFilmClosedWhileTheMarkIsOnItsWay() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 15)
        K6.spin(1.5)
        try slow("/:/scrobble", 600)
        let done = begin([film], watched: true)
        waitUntilAsked("/:/scrobble")
        closed(model)
        wait(done)
        K6.spin(2)
        XCTAssertEqual(try place("100000"), 0)
        XCTAssertFalse(try isStarted("100000"))
    }

    /// The same with an episode that plays, and a mark on its whole show.
    func testAPlayingEpisodeClosedWhileTheMarkOfItsShowIsOnItsWay() throws {
        let (model, show) = try episode()
        model.seek(to: 15)
        K6.spin(1.5)
        try slow("/:/scrobble", 600)
        let done = begin([show], watched: true)
        waitUntilAsked("/:/scrobble")
        closed(model)
        wait(done)
        K6.spin(2)
        XCTAssertEqual(try place("4000000"), 0)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    /// And when the server does not take the mark, the last place is told all the same. (The clock is slow here: the server knows only the jump.)
    func testAPlayingFilmClosedWhileARefusedMarkIsOnItsWayKeepsItsPlace() throws {
        px = try PXPlay(long: true, clock: 30)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 15)
        K6.spin(3.5)
        let last = model.currentTime
        XCTAssertGreaterThan(last, 17)
        try slow("/:/scrobble", 600)
        try px.standIn.fault("status", ["code": "503", "path": "/:/scrobble"])
        let done = begin([film], watched: true)
        waitUntilAsked("/:/scrobble")
        closed(model)
        wait(done)
        K6.spin(2)
        XCTAssertEqual(try place("100000"), last, accuracy: 1.5)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    /// An episode stands paused, its show is marked, and it is closed while that is on its way.
    func testAPausedEpisodeClosedWhileTheMarkOfItsShowIsOnItsWay() throws {
        for watched in [true, false] {
            let (model, show) = try episode()
            let before = try px.item("4000000")["viewCount"] as? Int ?? 0
            model.seek(to: 15)
            K6.spin(1)
            model.pause()
            K6.spin(1)
            try slow("/:/scrobble", 700)
            try slow("/:/unscrobble", 700)
            let done = begin([show], watched: watched)
            waitUntilAsked(watched ? "/:/scrobble" : "/:/unscrobble")
            closed(model)
            wait(done)
            K6.spin(2)
            XCTAssertEqual(try place("4000000"), 0, "watched \(watched)")
            XCTAssertEqual(try px.item("4000000")["viewCount"] as? Int, watched ? before + 1 : nil)
            XCTAssertEqual(try px.standIn.counts().openSessions, [], "watched \(watched)")
            px.end()
        }
    }

    /// A season goes out as its episodes, one after the other; one of them stands paused and is closed in the middle.
    func testASeasonIsMarkedWhileOneOfItsEpisodesIsClosed() throws {
        let (model, _) = try episode("4000003")
        model.seek(to: 15)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        try slow("/:/scrobble", 250)
        let ids = (0..<6).map { PlexItemID("400000\($0)")! }
        let before = try ids.map { try px.item($0.raw)["viewCount"] as? Int ?? 0 }
        let done = begin(ids, watched: true)
        waitUntilAsked("/:/scrobble", 4)
        closed(model)
        wait(done)
        K6.spin(2)
        for (id, old) in zip(ids, before) {
            XCTAssertEqual(try place(id.raw), 0, id.raw)
            XCTAssertEqual(try px.item(id.raw)["viewCount"] as? Int, old + 1, id.raw)
        }
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    /// Reel is quit while a mark of a paused film is on its way. What stays on disk must not undo it at the next start, and quitting must not take longer than it may.
    func testQuitWhileAMarkIsOnItsWay() throws {
        for watched in [true, false] {
            px = try PXPlay(long: true)
            let model = px.play(["100000"], from: .beginning)
            model.seek(to: 15)
            K6.spin(1)
            model.pause()
            K6.spin(1)
            try slow("/:/scrobble", 2500)
            try slow("/:/unscrobble", 2500)
            let done = begin([film], watched: watched)
            waitUntilAsked(watched ? "/:/scrobble" : "/:/unscrobble")
            let began = Date()
            px.provider.flush(within: 1)
            XCTAssertLessThan(Date().timeIntervalSince(began), 1.5)
            let next = px.folder.appendingPathComponent("next", isDirectory: true)
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: px.folder.appendingPathComponent("unsent.json"), to: next.appendingPathComponent("unsent.json"))
            wait(done)
            K6.spin(1)
            let later = PlexOutbox(folder: next), client = px.client
            try PXPlay.finish { await PlexReporter(client: client, outbox: later).sendWaiting() }
            XCTAssertEqual(try place("100000"), 0, "watched \(watched)")
            XCTAssertEqual(later.all, [])
            px.end()
        }
    }

    /// A film that plays is closed and Reel quit while a mark hangs, and the mark never arrives: the place is on disk and is told at the next start.
    func testQuitWhileAMarkHangsLosesNoPlace() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 20)
        K6.spin(1)
        try slow("/:/scrobble", 2500)
        try px.standIn.fault("status", ["code": "503", "path": "/:/scrobble"])
        let done = begin([film], watched: true)
        waitUntilAsked("/:/scrobble")
        px.provider.flush(within: 1)
        let kept = PlexOutbox(folder: px.folder).all
        let told = try place("100000")
        XCTAssertTrue(told > 19 || kept.contains { $0.item == "100000" && $0.place > 19 }, "told \(told)")
        wait(done)
    }

    /// Watched, then at once Unwatched, while a report is on its way: the second is the last word.
    func testTheSecondOfTwoMarksIsTheLastWord() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        try slow("/:/timeline", 700)
        let before = try px.reports("100000").count
        model.pause()
        K6.spin(5) { (try? px.reports("100000").count) ?? 0 > before }
        let one = begin([film], watched: true)
        K6.spin(0.05)
        let two = begin([film], watched: false)
        wait(one); wait(two)
        K6.spin(2)
        XCTAssertNil(try px.item("100000")["viewCount"])
        XCTAssertEqual(try place("100000"), 0)
        XCTAssertEqual(px.outbox.all, [])
    }
}

final class HuntCheckA203OutboxTests: XCTestCase {
    private func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HuntCheckA203-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
    private func put(_ box: PlexOutbox, _ item: String, _ place: Double = 10, after: Double = 0) {
        box.put(server: "s", item: item, session: "one", state: "stopped", place: place, length: 40, when: Date().addingTimeInterval(after), ended: false, continuing: false)
    }

    /// Ten threads note and write at the same time: the file ends as the list does, and Sign Out leaves none.
    func testWritesFromManyThreadsEndWithTheNewest() throws {
        for round in 0..<20 {
            let folder = folder(), box = PlexOutbox(folder: folder) { data, url in usleep(UInt32.random(in: 0...800)); try data.write(to: url, options: .atomic) }
            DispatchQueue.concurrentPerform(iterations: 40) { n in
                self.put(box, "\(n)", Double(n))
                if n % 3 == 0 { box.forget(server: "s", item: "\(n)", before: .distantFuture); box.drop(box.last(server: "s", item: "\(n)") ?? box.all[0]) }
                box.save()
            }
            XCTAssertEqual(PlexOutbox(folder: folder).all.map(\.key).sorted(), box.all.map(\.key).sorted(), "round \(round)")
            DispatchQueue.concurrentPerform(iterations: 8) { n in if n == 4 { box.removeAll() } else { box.save() } }
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("unsent.json").path))
        }
    }

    /// A file of 2.0.2 has no show in it; it is read all the same.
    func testTheFileOfAnOlderReelIsRead() throws {
        let folder = folder(), box = PlexOutbox(folder: folder), file = folder.appendingPathComponent("unsent.json")
        box.belongs(server: "s", item: "1", to: "9")
        put(box, "1", 12)
        box.save()
        var all = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertEqual(all[0]["show"] as? String, "9")
        all[0]["show"] = nil
        try JSONSerialization.data(withJSONObject: all).write(to: file)
        XCTAssertEqual(PlexOutbox(folder: folder).all.map(\.place), [12])
    }

    /// Two marks at once hold twice; a title is free when both are over. Another server's title of the same number is not held.
    func testHoldsAreCountedAndOfOneServer() {
        let box = PlexOutbox(folder: nil)
        box.belongs(server: "s", item: "1", to: "9")
        put(box, "1")
        box.hold(server: "s", item: "9"); box.hold(server: "s", item: "1"); box.hold(server: "s", item: "9")
        box.hold(server: "t", item: "1")
        XCTAssertNil(box.next(server: "s"))
        XCTAssertFalse(box.release(server: "s", item: "9"))
        _ = box.release(server: "s", item: "1")
        XCTAssertNil(box.next(server: "s"))
        XCTAssertTrue(box.release(server: "s", item: "9"))
        XCTAssertEqual(box.next(server: "s")?.item, "1")
    }
}

/// Several titles marked from the wall, the way the app does it (PlexCommands.send), and the server takes only two of three.
final class HuntCheckA203WallTests: XCTestCase {
    private struct HalfTaken: PlexReporting {
        let world: PXData.World
        func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {
            for number in [1, 2] { world.change(number, ["viewCount": 1]) }
            throw .refused(code: 403, serverSays: nil)
        }
        func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
        func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
        func sendWaiting() async {}
        func waiting() async -> Int { 0 }
    }

    @MainActor func testTheMenuAsksTheServerAfterAHalfTakenMark() async throws {
        let world = PXData.World((1...5).map { PXData.item($0) }), disk = PXData.disk(self), server = PXData.server(world)
        let store = PlexTitleStore(library: PXData.library(), client: server, disk: disk, writesAfter: 0.05)
        try await store.loadAgain()
        let catalog = PlexCatalog(store: store), house = PlexHouse()
        let desk = PlexDesk(server: PlexSample.server, queries: PlexSampleQueries(films: 5), pictures: PlexSamplePictures(), reports: HalfTaken(world: world)) { _ in store }
        catalog.arrange(.title, show: .everything)
        _ = await PXData.until { catalog.count == 5 }
        catalog.wants(0..<5, velocity: 0)
        try await Task.sleep(for: .milliseconds(100))
        let before = server.asked.count
        PlexCommands.send([1, 2, 3].map { PlexItemID("\($0)")! }, watched: true, to: desk, catalog, house)
        let right = await PXData.until {
            let now = await store.arranged(.title, show: .everything).titles
            return now.filter { $0.watched == .yes }.map(\.id.raw).sorted() == ["1", "2"]
        }
        XCTAssertTrue(right, "the wall shows what was taken back, not what the server has")
        try await Task.sleep(for: .milliseconds(500))
        let paths = server.asked.dropFirst(before).map(\.path)
        XCTAssertEqual(paths.count { $0 == "/library/sections/all" }, 1, "asked once is enough")
    }
}
