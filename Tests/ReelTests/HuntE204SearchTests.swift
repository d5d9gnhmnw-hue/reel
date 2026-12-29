import AppKit
import XCTest
@testable import Reel

/// Lane E204, point 3: an episode that waits for its show's name does not open over something asked for meanwhile.
@MainActor
final class HuntE204SearchTests: PlexHouseCase {
    private final class Queries: PlexQuerying, @unchecked Sendable {
        let answers = PlexSampleQueries(films: 3)
        nonisolated(unsafe) var takes = 1.0
        func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
            try? await Task.sleep(for: .seconds(takes))
            var one = PlexDetails(title: HuntE204SearchTests.episode)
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
    private func playEpisode() { PlexFind.play(.title(Self.episode), from: .resume, desk: desk) }
    private func other() {
        PlexPlayer.play([PlexPlayable(item: PlexSample.id(1), title: "A Film", duration: 100)], from: .resume, server: PlexSample.server.id)
    }

    func testAFilmStartedMeanwhileWins() async {
        playEpisode()
        await pause(0.3)
        other()   // as from the wall or a page
        await pause(1.6)
        XCTAssertNil(shown, "the episode opened over the film")
    }

    func testAFileOpenedMeanwhileWins() async throws {
        let file = try PXSeam.fixture("chapters-titled.mkv")
        playEpisode()
        await pause(0.3)
        WindowManager.shared.open([file])
        await pause(1.6)
        XCTAssertNil(shown, "the episode opened over the file")
    }

    func testPressedAgainAfterAnotherFilmTheEpisodeOpens() async {
        playEpisode()
        await pause(0.3)
        other()
        await pause(0.2)
        playEpisode()
        await wait({ shown != nil }, "the episode", seconds: 4)
    }

    func testNothingElseAskedForItOpens() async {
        playEpisode()
        await wait({ shown != nil }, "the episode", seconds: 4)
    }
}
