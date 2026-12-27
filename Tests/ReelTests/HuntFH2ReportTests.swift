import XCTest
@testable import Reel

/// Lane FH2: a number from a server, or from the file of what is unsent, never ends Reel when a report is written.
@MainActor
final class HuntFH2ReportTests: XCTestCase {
    private func finish(_ reporter: PlexReporter) throws { try PXPlay.finish { await reporter.sendWaiting() } }

    /// A server that says a title was last seen at a time no clock has.
    func testATimeFromTheServerThatNoClockHasEndsNothing() throws {
        let server = FH2Server(seen: "1e300"), outbox = PlexOutbox(folder: nil), reporter = PlexReporter(client: server, outbox: outbox)
        let item = PlexItemAddress(server: server.server, item: PlexItemID("100000")!, part: 0)
        reporter.note(.paused, item: item, at: 20, of: 40, when: Date())
        try finish(reporter)
        // The same pause, closed: before it is told, the server is asked whether it has something newer.
        reporter.note(.closed(20), item: item, at: 20, of: 40, when: Date())
        try finish(reporter)
        XCTAssertEqual(server.states, ["paused", "stopped"])
        let updated = try XCTUnwrap(server.updated.last.flatMap { Double($0) })
        XCTAssertTrue(updated >= 0 && updated <= 4e12, "\(updated)")
        XCTAssertEqual(outbox.all.count, 0)
    }

    /// The file of what is unsent, damaged or written by something else: a time or a place far from any that Reel writes. Such an entry is told to nobody
    /// (it would go over what the server has), and the others are.
    func testAFileOfUnsentReportsWithAnAbsurdTimeEndsNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FH2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = FH2Server(seen: "1"), day = 86_400.0, now = Date().timeIntervalSinceReferenceDate
        func entry(_ number: Int, when: String, place: String = "20") -> String {
            #"{"server":"\#(server.server.raw)","item":"\#(number)","session":"s\#(number)","state":"playing","place":\#(place),"length":40,"when":\#(when),"ended":false,"continuing":false,"deferred":false,"repeated":false,"yields":false,"revision":1}"#
        }
        let text = "[" + [entry(100_000, when: "1e300"), entry(100_001, when: "1e18"), entry(100_002, when: "-1e300"), entry(100_003, when: "\(now - 60)", place: "1e300"),
                          entry(100_004, when: "\(now - 60)"), entry(100_005, when: "\(now + 20 * day)")].joined(separator: ",") + "]"
        try Data(text.utf8).write(to: folder.appendingPathComponent("unsent.json"))
        let outbox = PlexOutbox(folder: folder), reporter = PlexReporter(client: server, outbox: outbox)
        XCTAssertEqual(Set(outbox.all.map(\.item)), ["100004", "100005"])
        try finish(reporter)
        XCTAssertEqual(server.states, ["stopped", "stopped"])
        // (A clock that was wrong when it was written: what is still to come is told as now.)
        for updated in server.updated.compactMap({ Double($0) }) { XCTAssertTrue(updated > Date().timeIntervalSince1970 - 90 && updated <= Date().timeIntervalSince1970, "\(updated)") }
        XCTAssertEqual(outbox.all.count, 0)
    }
}

/// A server in memory; `seen`: its lastViewedAt for every title, as written in JSON.
private final class FH2Server: PlexServing, @unchecked Sendable {
    let server = PlexServerKey(raw: "00000000000000bc")!
    private let lock = NSLock()
    private let seen: String
    private var told: [(state: String, updated: String)] = []
    var states: [String] { lock.withLock { told.map(\.state) } }
    var updated: [String] { lock.withLock { told.map(\.updated) } }

    init(seen: String) { self.seen = seen }

    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer {
        if request.path == "/:/timeline" {
            let state = request.query.first { $0.0 == "state" }?.1 ?? "", updated = request.query.first { $0.0 == "updated" }?.1 ?? ""
            lock.withLock { told.append((state, updated)) }
        }
        let says = request.path.hasPrefix("/library/") ? #"{"MediaContainer":{"Metadata":[{"ratingKey":"100000","viewCount":1,"lastViewedAt":\#(seen),"viewOffset":1e300}]}}"# : #"{"MediaContainer":{"size":0}}"#
        do { return try JSONDecoder().decode(Answer.self, from: Data(says.utf8)) } catch { throw .notUnderstood(what: "the stub") }
    }
    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data { throw .gone }
    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia { throw .gone }
    func connection() async -> PlexConnection? { nil }
}
