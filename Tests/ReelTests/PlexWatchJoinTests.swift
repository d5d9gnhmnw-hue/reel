import XCTest
@testable import Reel

/// For the join of PX-WATCH: what needs files of other lanes. With the stand-in and the real types.
@MainActor
final class PlexWatchJoinTests: XCTestCase {
    private func wait(_ what: String, seconds: Double = 10, line: UInt = #line, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), "waited for \(what)", line: line)
    }

    private func real() throws -> (px: PXPlay, desk: PlexDesk, folder: URL) {
        let px = try PXPlay(), folder = FileManager.default.temporaryDirectory.appendingPathComponent("PXWatch-" + UUID().uuidString)
        return (px, PlexData.desk(server: px.server, client: px.client, reports: px.reporter, disk: PlexDisk(root: folder)), folder)
    }

    private func end(_ px: PXPlay, _ folder: URL) {
        Preferences.shared.defaults.removeObject(forKey: PlexWatchModel.visitKey + px.server.id.raw)
        px.end()
        try? FileManager.default.removeItem(at: folder)
    }

    func testANewEpisodeMakesItsShowNew() async throws {
        let (px, desk, folder) = try real()
        defer { end(px, folder) }
        Preferences.shared.defaults.set(Date().timeIntervalSince1970 - 86_400, forKey: PlexWatchModel.visitKey + px.server.id.raw)
        let model = PlexWatchModel(desk: desk)
        model.appeared()
        await model.settle()
        XCTAssertFalse(model.groups.first?.heading.hasPrefix("New Since") ?? false, "nothing is new yet")
        _ = try px.standIn.get("/stand-in/add?kind=episode&count=3", tv: true)
        model.ask()
        await model.settle()
        let first = try XCTUnwrap(model.groups.first)
        XCTAssertEqual(first.heading, "New Since Yesterday")
        XCTAssertEqual(first.titles.map(\.kind), [.show], "three episodes, one poster")
        XCTAssertEqual(Set(model.newest.map(\.id)).count, model.newest.count)
        XCTAssertNotNil(first.titles.first?.picture)
    }

    func testAMarkFromAFilmsPageOrAWallReachesWatch() async throws {
        let (px, desk, folder) = try real()
        defer { end(px, folder) }
        let model = PlexWatchModel(desk: desk), house = PlexHouse()
        model.appeared()
        await model.settle()
        let film = try XCTUnwrap(model.started.first { $0.episode == nil }), count = model.started.count
        try px.standIn.fault("status", ["code": "429", "role": "server", "path": "/:/scrobble"])
        PlexCommands.send([film.id], watched: true, to: desk, nil, house)
        XCTAssertEqual(model.started.count, count - 1, "at once")
        await wait("back, the server refused it") { model.started.count == count }
        try px.standIn.faultsOff()
        PlexCommands.send([film.id], watched: true, to: desk, nil, house)
        await wait("told") { (try? px.item(film.id.raw)["viewCount"] as? Int) ?? 0 > 0 }
        XCTAssertEqual(model.started.count, count - 1)
    }
}
