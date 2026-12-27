import XCTest
@testable import Reel

/// Answers a broken or unfriendly server might give: nothing leads elsewhere, nothing crashes, the rest is shown.
final class PlexHostileDataTests: XCTestCase {
    private func answer(_ items: [[String: Any]]) -> PXData {
        let server = PXData(), data = PXData.json(["Metadata": items])
        server.reply = { _ in data }
        return server
    }

    func testKeysThatLeadSomewhereElseAreLeftOutAndTheRestStays() async throws {
        let bad = ["../../../secret", "http://elsewhere.invalid/x", "1?X-Plex-Token=x", "1%00", "a/b", "1,2", "", ".", "1\n2", String(repeating: "9", count: 500)]
        let items = [PXData.item(1)] + bad.map { PXData.item(0, "bad", ["ratingKey": $0]) } + [PXData.item(2)]
        let queries = PlexQueries(client: answer(items), disk: PXData.disk(self))
        let found = try await queries.newest(in: PXData.library(), limit: 100)
        XCTAssertEqual(found.map(\.id.raw), ["1", "2"])
    }

    func testPathsOfAnotherHostAreNotTaken() async throws {
        let trap = "http://localhost:9/stand-in/trap"
        let item = PXData.item(1, "A", ["thumb": trap, "art": "//elsewhere.invalid/x", "Media": [["id": 1, "Part": [["id": 1, "key": trap], ["id": 2, "key": "/library/../x"]]]]])
        let details = try await PlexQueries(client: answer([item]), disk: PXData.disk(self)).details(PlexItemID("1")!)
        XCTAssertNil(details.title.picture)
        XCTAssertNil(details.wide)
        XCTAssertEqual(details.versions.first?.parts, [])
    }

    func testWordsAreCutAndMadePlain() async throws {
        let item = PXData.item(1, String(repeating: "Long ", count: 20_000), ["summary": String(repeating: "word ", count: 20_000)])
        let other = PXData.item(2, "Two\nlines\r\n\ttab \u{202E}right to left\u{7}")
        let queries = PlexQueries(client: answer([item, other]), disk: PXData.disk(self))
        let found = try await queries.newest(in: PXData.library(), limit: 10)
        XCTAssertEqual(found[0].title.count, 300)
        XCTAssertFalse(found[1].title.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x202E })
        let details = try await queries.details(PlexItemID("1")!)
        XCTAssertEqual(details.summary.count, 8_000)
    }

    func testNumbersThatNoFilmHasAreDroppedOrCut() async throws {
        let body = #"{"MediaContainer":{"Metadata":[{"ratingKey":"1","title":"A","year":-1e999,"duration":1e999,"viewOffset":9999999999999999999999999999999999999999,"addedAt":-1,"index":1e999}]}}"#
        let server = PXData()
        server.reply = { _ in Data(body.utf8) }
        let found = try? await PlexQueries(client: server, disk: PXData.disk(self)).newest(in: PXData.library(), limit: 10)
        // (A number the reader cannot take at all may cost the answer, never the program.)
        for title in found ?? [] {
            XCTAssertTrue(title.duration.isFinite && title.place.isFinite && title.duration <= 1e6 && title.place <= 1e6)
            XCTAssertTrue(title.year >= 0)
        }
    }

    func testAnswersThatAreTooDeepOrNotJSONEndInAnError() async {
        for body in ["{\"MediaContainer\":{\"Metadata\":[{\"Extra\":" + String(repeating: "[", count: 10_000) + String(repeating: "]", count: 10_000) + "}]}}",
                     "<html>", "{}", "{\"MediaContainer\":{\"Metadata\":5}}"] {
            let server = PXData()
            server.reply = { _ in Data(body.utf8) }
            let store = PlexTitleStore(library: PXData.library(), client: server, disk: PXData.disk(self))
            let found = await store.arranged(.title, show: .everything)
            XCTAssertEqual(found.titles.count, 0)
            let trouble = await store.trouble()
            XCTAssertNotNil(trouble)
        }
    }

    /// The stand-in's own hostile answers, through the real client.
    func testTheStandInsHostileAnswers() async throws {
        let standIn = try PlexStandIn()
        let transport = PlexURLTransport()
        defer { transport.close(); standIn.stop() }
        let (client, _, _) = try await PXNet.client(standIn, transport: transport)
        let queries = PlexQueries(client: client, disk: PXData.disk(self))
        let library = PlexLibrary(id: "1", title: "Films", kind: .movie, changedAt: 1)
        for kind in ["ids", "titles", "nesting", "key", "numbers", "redirect"] {
            try standIn.faultsOff()
            try standIn.reset()
            try standIn.fault("hostile", ["kind": kind])
            var found: [PlexTitle] = []
            do { found = try await queries.newest(in: library, limit: 30) } catch { XCTAssertTrue(["nesting", "redirect", "numbers"].contains(kind), "\(kind): \(error)") }
            if ["ids", "titles", "key"].contains(kind) { XCTAssertGreaterThan(found.count, 20, kind) }
            XCTAssertTrue(found.allSatisfy { PlexClean.id($0.id.raw) != nil && $0.title.count <= 300 && $0.picture?.hasPrefix("/") != false }, kind)
            XCTAssertEqual(try standIn.counts().trap, 0, kind)
        }
    }
}
