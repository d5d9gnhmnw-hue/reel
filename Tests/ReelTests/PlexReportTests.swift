import XCTest
@testable import Reel

/// Lane PX-PLAY: what the server is told, in which rhythm, and what becomes of what could not be told.
@MainActor
final class PlexReportTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    private var address: PlexItemAddress { PlexItemAddress(server: px.server.id, item: PlexItemID("100000")!, part: 0) }
    private func send() throws { let reporter = px.reporter; try PXPlay.finish { await reporter.sendWaiting() } }

    func testPlayingPausedAndStoppedAreToldAlsoWhilePaused() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1.5)
        model.pause()
        K6.spin(1)
        let early = try px.reports("100000").count
        K6.spin(3)
        XCTAssertGreaterThanOrEqual(try px.reports("100000").count - early, 3, "nothing happens in the player meanwhile: only the clock tells it")
        model.close()
        K6.spin(1)
        let told = try px.reports("100000")
        let states = told.compactMap { $0.query["state"] }
        XCTAssertEqual(states.first, "playing")
        XCTAssertGreaterThanOrEqual(states.filter { $0 == "paused" }.count, 3, "once, and then by the clock: \(states)")
        XCTAssertEqual(states.last, "stopped")
        XCTAssertEqual(told.last?.query["continuing"], "0")
        XCTAssertNotNil(told.last?.query["duration"])
        XCTAssertNil(told.last?.query["offline"])
        XCTAssertEqual(Set(told.compactMap { $0.headers.first { $0.key.lowercased() == "x-plex-session-identifier" }?.value }).count, 1)
        let place = try XCTUnwrap(try px.item("100000")["viewOffset"] as? Int)
        XCTAssertTrue(place > 500 && place < 20_000, "\(place)")
    }

    func testAFilmSeenToItsEndIsMarkedOnlyWhenTheServerHasNotDoneIt() throws {
        px = try PXPlay()
        // 100000 is new to this person, 100003 was watched long ago.
        for number in ["100000", "100003"] {
            let model = px.play([number], from: .beginning)
            K6.spin(20) { !model.isPlaying && model.currentTime > 5 }
            K6.spin(1.5)
            model.close()
        }
        K6.spin(1)
        // (Neither has been counted: the stand-in leaves the place of both at their end. The film watched long ago would stay in Continue Watching.)
        XCTAssertEqual(try px.requests("/:/scrobble").map { $0.query["key"] }, ["100000", "100003"])
        XCTAssertEqual(try px.item("100000")["viewCount"] as? Int, 1)
        let started = try px.standIn.get("/hubs/continueWatching/items").items.compactMap { $0["ratingKey"] as? String }
        XCTAssertFalse(started.contains("100000") || started.contains("100003"), "\(started)")
    }

    func testAFilmTheServerHasCountedItselfIsNotMarkedOnceMore() throws {
        let server = PXCounting(), reporter = PlexReporter(client: server, outbox: PlexOutbox(folder: nil))
        reporter.note(.ended, item: PlexItemAddress(server: server.server, item: PlexItemID("100000")!, part: 0), at: 40, of: 40, when: Date())
        try PXPlay.finish { await reporter.sendWaiting() }
        XCTAssertEqual(server.asked, ["/:/timeline", "/library/metadata/100000"])
    }

    func testOneTitleInTroubleLetsTheOthersThroughAndIsTriedAgain() throws {
        for error in [PlexError.refused(code: 500, serverSays: nil), .starting(progress: nil), .notUnderstood(what: "the stub")] {
            let server = PXCounting(trouble: ("100001", error)), outbox = PlexOutbox(folder: nil), reporter = PlexReporter(client: server, outbox: outbox)
            func note(_ number: String, _ seconds: Double) {
                outbox.put(server: server.server.raw, item: number, session: "s" + number, state: "stopped", place: 20, length: 40, when: Date().addingTimeInterval(seconds), ended: true, continuing: false)
            }
            note("100001", -3600)
            note("100000", 0)
            try PXPlay.finish { await reporter.sendWaiting() }
            XCTAssertEqual(server.titles, ["100001", "100000"], "\(error)")
            XCTAssertEqual(outbox.all.map(\.item), ["100001"])
            let first = server.asked.count
            try PXPlay.finish { await reporter.sendWaiting() }
            XCTAssertEqual(Array(server.asked[first...]), ["/library/metadata/100001"], "it is tried again")
        }
    }

    func testAServerInTroubleIsNotAskedForEverythingThatWaits() throws {
        let server = PXCounting(trouble: (nil, .starting(progress: nil))), outbox = PlexOutbox(folder: nil), reporter = PlexReporter(client: server, outbox: outbox)
        for n in 0..<20 {
            outbox.put(server: server.server.raw, item: "\(100000 + n)", session: "s", state: "stopped", place: 20, length: 40, when: Date().addingTimeInterval(Double(n) - 3600), ended: false, continuing: false)
        }
        try PXPlay.finish { await reporter.sendWaiting() }
        XCTAssertEqual(server.titles, ["100000", "100001", "100002"])
        XCTAssertEqual(outbox.all.count, 20)
    }

    func testAServerThatIsNotReachedIsAskedOnce() throws {
        let server = PXCounting(trouble: ("100001", .unreachable(server: "Den"))), outbox = PlexOutbox(folder: nil), reporter = PlexReporter(client: server, outbox: outbox)
        for (number, seconds) in [("100001", -3600.0), ("100000", 0)] {
            outbox.put(server: server.server.raw, item: number, session: "s", state: "stopped", place: 20, length: 40, when: Date().addingTimeInterval(seconds), ended: false, continuing: false)
        }
        try PXPlay.finish { await reporter.sendWaiting() }
        XCTAssertEqual(server.titles, ["100001"])
        XCTAssertEqual(outbox.all.count, 2)
    }

    func testWhatCouldNotBeSentIsKeptAndSentLater() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("gone")
        px.reporter.note(.paused, item: address, at: 12, of: 40, when: Date())
        try send()
        XCTAssertEqual(px.outbox.all.map(\.state), ["paused"])
        XCTAssertEqual(try PXPlay.finish { [reporter = px.reporter] in await reporter.waiting() }, 1)
        // It is on disk too, with no token and no address in it.
        let file = px.folder.appendingPathComponent("unsent.json")
        let kept = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(kept.contains("STAND-IN-TOKEN") || kept.contains("127.0.0.1"), kept)
        XCTAssertEqual(PlexOutbox(folder: px.folder).all.map(\.place), [12], "a later run has it")
        try px.standIn.faultsOff()
        try send()
        let told = try px.reports("100000")
        XCTAssertEqual(told.last?.query["offline"], "1")
        XCTAssertEqual(told.last?.query["time"], "12000")
        XCTAssertEqual(px.outbox.all, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAServerThatIsInTroubleKeepsTheReportAndOneThatKnowsNothingOfTheFilmDoesNot() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("status", ["code": "503", "path": "/:/timeline"])
        px.reporter.note(.paused, item: address, at: 12, of: 40, when: Date())
        try send()
        XCTAssertEqual(px.outbox.all.count, 1)
        try px.standIn.faultsOff()
        let unknown = PlexItemAddress(server: px.server.id, item: PlexItemID("999999999")!, part: 0)
        px.reporter.note(.paused, item: unknown, at: 1, of: 40, when: Date())
        try send()
        XCTAssertEqual(px.outbox.all, [])
        XCTAssertEqual(try px.reports("100000").last?.query["time"], "12000")
    }

    func testWhatWaitsIsSentOldestFirst() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("gone")
        let second = PlexItemAddress(server: px.server.id, item: PlexItemID("100001")!, part: 0)
        px.reporter.note(.paused, item: second, at: 8, of: 40, when: Date().addingTimeInterval(-5))
        px.reporter.note(.paused, item: address, at: 12, of: 40, when: Date().addingTimeInterval(-60))
        try send()
        try px.standIn.faultsOff()
        try send()
        XCTAssertEqual(try px.reports().compactMap { $0.query["ratingKey"] }, ["100000", "100001"])
    }

    func testSomethingNewerOnTheServerIsNotOverwritten() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("gone")
        px.reporter.note(.paused, item: address, at: 12, of: 40, when: Date().addingTimeInterval(-100))
        try send()
        try px.standIn.faultsOff()
        try px.place("100000", 30)   // somebody went on elsewhere
        try send()
        XCTAssertEqual(try px.reports("100000").count, 0)
        XCTAssertEqual(try px.item("100000")["viewOffset"] as? Int, 30_000)
        XCTAssertEqual(px.outbox.all, [])
    }

    func testQuitHandsOverWithinASecondAndKeepsTheRest() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        try px.standIn.fault("slow", ["delay": "5000", "path": "/:/timeline"])
        model.pause()
        let begun = Date()
        SourceItems.flush(within: 1)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 1.7)
        let kept = PlexOutbox(folder: px.folder).all
        XCTAssertEqual(kept.map(\.state), ["stopped"])
        XCTAssertGreaterThan(kept.first?.place ?? 0, 0.5)
    }

    func testAQuitWithNothingUnsentDoesNotWait() throws {
        px = try PXPlay(long: true)
        let begun = Date()
        SourceItems.flush(within: 1)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 0.2)
    }

    func testMarksByHandAndTakingOutOfContinueWatching() throws {
        px = try PXPlay(long: true)
        let reporter = px.reporter, ids = [PlexItemID("100000")!, PlexItemID("100001")!]
        try PXPlay.finish { try await reporter.mark(ids, watched: true, when: Date()) }
        XCTAssertEqual(try px.item("100001")["viewCount"] as? Int, 1)
        try PXPlay.finish { try await reporter.mark([ids[1]], watched: false, when: Date()) }
        XCTAssertNil(try px.item("100001")["viewCount"])
        try PXPlay.finish { try await reporter.takeOutOfContinueWatching(ids[0]) }
        XCTAssertEqual(try px.requests("/actions/removeFromContinueWatching").map(\.method), ["PUT"])
        try px.standIn.fault("status", ["code": "422", "role": "server", "path": "/:/scrobble"])
        XCTAssertThrowsError(try PXPlay.finish { try await reporter.mark(ids, watched: true, when: Date()) }, "the page takes its mark back")
    }
}

/// A server that counts a film as watched as soon as it hears of its end. In memory.
private final class PXCounting: PlexServing, @unchecked Sendable {
    let server = PlexServerKey(raw: "00000000000000bb")!
    private let lock = NSLock()
    private var paths: [String] = []
    private var told: [String] = []
    var asked: [String] { lock.withLock { paths } }
    /// The titles it was told about, also those it had trouble with.
    var titles: [String] { lock.withLock { told } }
    /// (title nil: with all of them)
    let trouble: (title: String?, error: PlexError)?

    init(trouble: (title: String?, error: PlexError)? = nil) { self.trouble = trouble }

    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer {
        let title = request.path.hasPrefix("/library/") ? (request.path as NSString).lastPathComponent : request.query.first { $0.0 == "ratingKey" }?.1
        lock.withLock { paths.append(request.path); if request.path == "/:/timeline", let title { told.append(title) } }
        if let trouble, trouble.title == nil || trouble.title == title { throw trouble.error }
        let says = request.path.hasPrefix("/library/") ? #"{"MediaContainer":{"Metadata":[{"ratingKey":"100000","viewCount":1,"lastViewedAt":1}]}}"# : #"{"MediaContainer":{"size":0}}"#
        do { return try JSONDecoder().decode(Answer.self, from: Data(says.utf8)) } catch { throw .notUnderstood(what: "the stub") }
    }
    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data { throw .gone }
    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia { throw .gone }
    func connection() async -> PlexConnection? { nil }
}
