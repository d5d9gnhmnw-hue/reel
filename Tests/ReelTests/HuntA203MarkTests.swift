import XCTest
@testable import Reel

/// Lane A203: a mark the person sets is the last word. The stand-in server, the real player and reporter.
@MainActor
final class HuntA203MarkTests: XCTestCase {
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

    /// A mark asked for while something else is going on. `wait` returns when the server has answered it (10 s at most).
    private func begin(_ items: [PlexItemID], watched: Bool) -> Done {
        let done = Done(), reporter = px.reporter
        Task.detached {
            try? await reporter.mark(items, watched: watched, when: Date())
            done.isDone = true
        }
        return done
    }
    private func wait(_ done: Done) { K6.spin(10) { done.isDone }; XCTAssertTrue(done.isDone) }

    /// A pause report that waited in the queue behind another title's when the mark was asked for.
    func testAReportThatWaitedInTheQueueDoesNotUndoAMark() throws {
        for watched in [true, false] {
            px = try PXPlay(long: true)
            let server = px.server.id
            px.outbox.put(server: server.raw, item: "100001", session: "other", state: "paused", place: 8, length: 40, when: Date().addingTimeInterval(-3), ended: false, continuing: false)
            px.outbox.put(server: server.raw, item: "100000", session: PlexSessions.id(server, film), state: "paused", place: 12, length: 40,
                          when: Date().addingTimeInterval(-2), ended: false, continuing: false)
            try slow("/:/timeline", 700)
            try slow("/:/scrobble", 1200)
            try slow("/:/unscrobble", 1200)
            let reporter = px.reporter
            Task.detached { await reporter.sendWaiting() }
            waitUntilAsked("/:/timeline")
            wait(begin([film], watched: watched))
            K6.spin(2)
            XCTAssertEqual(try place("100000"), 0, "watched \(watched)")
            XCTAssertFalse(try isStarted("100000"), "watched \(watched)")
            XCTAssertGreaterThan(try place("100001"), 7, "the other title's report is not lost")
            px.end()
        }
    }

    /// The film is closed while the mark is on its way: the last report must not land after the mark, and the session is closed all the same.
    func testAFilmClosedWhileTheMarkIsOnItsWayStaysMarked() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        try slow("/:/scrobble", 600)
        try slow("/:/timeline", 1200)
        let done = begin([film], watched: true)
        waitUntilAsked("/:/scrobble")
        closed(model)
        wait(done)
        K6.spin(2.5)
        XCTAssertEqual(try place("100000"), 0)
        XCTAssertEqual(try px.item("100000")["viewCount"] as? Int, 1)
        XCTAssertFalse(try isStarted("100000"))
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    /// A film that plays on after the mark still says where it is, also what it said while the mark was on its way.
    func testAFilmThatPlaysOnStillTellsItsPlace() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        try slow("/:/scrobble", 1200)
        wait(begin([film], watched: true))
        K6.spin(2)
        XCTAssertGreaterThan(try place("100000"), 2)
        closed(model)
        XCTAssertGreaterThan(try place("100000"), 2)
    }

    /// The mark does not arrive: what was held back is sent then, nothing is lost.
    func testARefusedMarkLosesNoPlace() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 20)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        try slow("/:/scrobble", 800)
        try px.standIn.fault("status", ["code": "503", "path": "/:/scrobble"])
        let done = begin([film], watched: true)
        waitUntilAsked("/:/scrobble")
        closed(model)
        wait(done)
        K6.spin(1.5)
        XCTAssertEqual(try place("100000"), 20, accuracy: 1.5)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    // MARK: A whole show

    private func episode() throws -> (model: PlayerModel, show: PlexItemID) {
        px = try PXPlay(long: true)
        let model = px.play(["4000000"], from: .beginning)
        let show = try XCTUnwrap(PlexItemID(try XCTUnwrap(px.item("4000000")["grandparentRatingKey"] as? String)))
        return (model, show)
    }

    /// The report of an episode that is on its way when its whole show is marked.
    func testAReportOfAnEpisodeDoesNotUndoAMarkOnItsShow() throws {
        let (model, show) = try episode()
        model.seek(to: 15)
        K6.spin(1)
        try slow("/:/timeline", 700)
        let before = try px.reports("4000000").count
        model.pause()
        K6.spin(5) { (try? px.reports("4000000").count) ?? 0 > before }
        wait(begin([show], watched: true))
        K6.spin(2)
        XCTAssertEqual(try place("4000000"), 0)
        try px.standIn.faultsOff()
        closed(model)
        XCTAssertEqual(try place("4000000"), 0, "after closing")
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    /// An episode that stands paused: its clock says nothing more after its show was marked.
    func testAPausedEpisodeLeavesTheMarkOnItsShowAlone() throws {
        let (model, show) = try episode()
        model.seek(to: 15)
        K6.spin(1)
        model.pause()
        K6.spin(2)
        wait(begin([show], watched: false))
        K6.spin(2)
        XCTAssertEqual(try place("4000000"), 0, "the clock of the paused episode brings its place back")
        closed(model)
        XCTAssertEqual(try place("4000000"), 0, "after closing")
    }
}

/// Lane A203: the main thread does not wait for the disk while unsent reports are written.
final class HuntA203OutboxTests: XCTestCase {
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let began = DispatchSemaphore(value: 0), free = DispatchSemaphore(value: 0)
        var writes: Int { lock.withLock { count } }
        /// The first write takes until the test lets it go (5 s at most).
        func write(_ data: Data, _ url: URL) throws {
            if lock.withLock({ count += 1; return count }) == 1 { began.signal(); _ = free.wait(timeout: .now() + 5) }
            try data.write(to: url, options: .atomic)
        }
    }

    private func put(_ box: PlexOutbox, _ item: String) {
        box.put(server: "s", item: item, session: "one", state: "paused", place: 10, length: 40, when: Date(), ended: false, continuing: false)
    }

    func testNobodyWaitsForASlowDiskAndTheLastWriteHasEverything() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HuntA203-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = Disk()
        let box = PlexOutbox(folder: folder) { try disk.write($0, $1) }
        put(box, "1")
        let first = expectation(description: "first write"), second = expectation(description: "second write")
        DispatchQueue.global().async { box.save(); first.fulfill() }
        XCTAssertEqual(disk.began.wait(timeout: .now() + 3), .success)
        // What the main thread does meanwhile.
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [self] in
            put(box, "2")
            _ = box.last(server: "s", item: "2")
            _ = box.count(server: "s")
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success, "it waited for the disk")
        // Quit, while the first write is still under way.
        DispatchQueue.global().async { box.save(); second.fulfill() }
        disk.free.signal()
        wait(for: [first, second], timeout: 10)
        XCTAssertEqual(PlexOutbox(folder: folder).all.map(\.item).sorted(), ["1", "2"])
    }
}
