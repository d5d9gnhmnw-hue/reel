import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane PX-WATCH: the Watch page and a show's page. The rules with invented answers; what a page does with a server, with the stand-in and the real types.
@MainActor
final class PlexWatchPagesTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    override func setUp() async throws {
        _ = NSApplication.shared
        PlexFeature.forced = true
        forgetVisit()
    }

    override func tearDown() async throws {
        forgetVisit()
        PlexFeature.forced = nil
    }

    private func forgetVisit() {
        for server in [PlexSample.server.id.raw] { Preferences.shared.defaults.removeObject(forKey: PlexWatchModel.visitKey + server) }
    }

    private func wait(_ done: () -> Bool, _ what: String, seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), "waited for \(what)", file: file, line: line)
    }

    // MARK: Invented answers

    private func episode(_ number: Int, season: Int, place: Float = 0, watched: PlexWatched = .no) -> PlexDetails {
        let title = PlexTitle(id: PlexItemID("\(season * 1_000 + number)")!, kind: .episode, title: "Part \(number)", sortTitle: "Part \(number)", duration: 3_000, place: place,
                              watched: place > 0 ? .partly(left: 0) : watched)
        return PlexDetails(title: title, episode: PlexEpisodePlace(show: PlexItemID("500")!, showTitle: "Northline", season: season, number: number))
    }

    private func film(_ number: Int, added: Int = 0, place: Float = 0) -> PlexDetails {
        let title = PlexTitle(id: PlexItemID("\(number)")!, title: "Film \(number)", sortTitle: "Film \(number)", addedAt: UInt32(added), duration: 6_000, place: place)
        return PlexDetails(title: title)
    }

    private final class Queries: PlexQuerying, @unchecked Sendable {
        private let lock = NSLock()
        var startedList: [PlexDetails] = []
        var newestList: [PlexTitle] = []
        var episodeList: [PlexDetails] = []
        var failure: PlexError?
        private(set) var asked = 0

        var timesAsked: Int { lock.withLock { asked } }
        private func check() throws(PlexError) { if let failure { throw failure } }
        func libraries() async throws(PlexError) -> [PlexLibrary] { try check(); return [PlexSample.films] }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { lock.withLock { asked += 1 }; try check(); return startedList }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { try check(); return newestList }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
            try check()
            return PlexDetails(title: PlexTitle(id: item, kind: .show, title: "Northline", sortTitle: "Northline", year: 2021), genres: ["Crime"])
        }
        func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { try check(); return episodeList }
        func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
    }

    private final class Reports: PlexReporting, @unchecked Sendable {
        private let lock = NSLock()
        var refuses: PlexError?
        private var kept: [String] = []
        var told: [String] { lock.withLock { kept } }
        func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
        func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {
            if let refuses { throw refuses }
            lock.withLock { kept += items.map { "\(watched ? "watched" : "unwatched") \($0.raw)" } }
        }
        func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {
            if let refuses { throw refuses }
            lock.withLock { kept.append("out \(item.raw)") }
        }
        func sendWaiting() async {}
        func waiting() async -> Int { 0 }
    }

    private func invented(_ queries: Queries, _ reports: Reports = Reports()) -> PlexDesk {
        PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: reports) { _ in PlexSampleStore([]) }
    }

    // MARK: Rules

    func testResumeMeansThePartlyWatchedElseTheFirstUnwatchedElseTheFirst() {
        let none = [episode(1, season: 1, watched: .yes), episode(2, season: 1), episode(3, season: 1)]
        XCTAssertEqual(PlexShowModel.next(of: none), 1)
        let partly = [episode(1, season: 1), episode(2, season: 1, place: 100), episode(3, season: 1)]
        XCTAssertEqual(PlexShowModel.next(of: partly), 1)
        let done = [episode(1, season: 1, watched: .yes), episode(2, season: 1, watched: .yes), episode(1, season: 0)]
        XCTAssertEqual(PlexShowModel.next(of: done), 2, "a special only when nothing else is left")
        let all = [episode(1, season: 1, watched: .yes), episode(2, season: 1, watched: .yes)]
        XCTAssertEqual(PlexShowModel.next(of: all), 0)
        let special = [episode(1, season: 1), episode(1, season: 0, place: 50)]
        XCTAssertEqual(PlexShowModel.next(of: special), 0, "a started special does not stand before the story")
        XCTAssertNil(PlexShowModel.next(of: []))
    }

    func testTheLineIsTheLastVisit() {
        let now = Date(timeIntervalSince1970: 1_772_625_600)   // Wednesday, March 4, 2026, 12:00 UTC
        func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
        XCTAssertEqual(PlexNewGroup.heading(line: nil, now: now, calendar: calendar), "This Week")
        XCTAssertEqual(PlexNewGroup.heading(line: ago(0.1), now: now, calendar: calendar), "New Since Earlier Today")
        XCTAssertEqual(PlexNewGroup.heading(line: ago(1), now: now, calendar: calendar), "New Since Yesterday")
        XCTAssertEqual(PlexNewGroup.heading(line: ago(2), now: now, calendar: calendar), "New Since Monday")
        XCTAssertEqual(PlexNewGroup.heading(line: ago(12), now: now, calendar: calendar), "New Since February 20")
        let titles = [1.0, 3, 20].map { film(Int($0), added: Int(ago($0).timeIntervalSince1970)).title }
        let groups = PlexNewGroup.make(titles, line: ago(2), now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.heading), ["New Since Monday", "Earlier This Month", "Earlier"])
        XCTAssertEqual(groups.map { $0.titles.count }, [1, 1, 1], "March 1 is this month, February 12 is earlier")
        XCTAssertEqual(PlexNewGroup.make(titles, line: now, now: now, calendar: calendar).map(\.heading), ["Earlier This Month", "Earlier"], "nothing new, no empty heading")
    }

    func testTheVisitMovesOnOnlyWhenTheWindowCloses() async {
        let queries = Queries()
        queries.newestList = [film(1, added: 1_000).title]
        var time = Date(timeIntervalSince1970: 2_000)
        let first = PlexWatchModel(desk: invented(queries))
        first.now = { time }
        first.appeared()
        await first.settle()
        XCTAssertNil(first.line)
        time = Date(timeIntervalSince1970: 3_000)
        first.ask()
        await first.settle()
        XCTAssertNil(PlexWatchModel(desk: invented(queries)).line, "not while one looks")
        first.windowClosed()
        XCTAssertEqual(PlexWatchModel(desk: invented(queries)).line, time)
        XCTAssertNil(first.line, "the line of the open window stays")
    }

    func testTheServerIsAskedAgainOnlyAfterAMinuteOrAfterPlayback() async {
        let queries = Queries()
        var time = Date(timeIntervalSince1970: 100)
        let model = PlexWatchModel(desk: invented(queries))
        model.now = { time }
        model.appeared()
        await model.settle()
        model.cameToTheFront()
        model.appeared()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, 1)
        time += 59
        model.cameToTheFront()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, 1)
        time += 2
        model.cameToTheFront()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, 2)
        NotificationCenter.default.post(name: .plexPlayed, object: nil)
        model.cameToTheFront()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, 3)
    }

    func testAnOlderAnswerDoesNotBringBackWhatWasTakenOut() async {
        let queries = Queries(), reports = Reports()
        queries.startedList = [film(1, place: 10), film(2, place: 10), film(3, place: 10)]
        let model = PlexWatchModel(desk: invented(queries, reports))
        model.appeared()
        await model.settle()
        model.ask()
        model.takeOut(PlexItemID("2")!)
        await model.settle()
        XCTAssertEqual(model.started.map(\.id.raw), ["1", "3"])
        await wait({ reports.told == ["out 2"] }, "the server is told")
    }

    func testWhatTheServerDoesNotTakeComesBackAndSaysSo() async {
        let queries = Queries(), reports = Reports()
        queries.startedList = [film(1, place: 10), film(2, place: 10)]
        let model = PlexWatchModel(desk: invented(queries, reports))
        model.appeared()
        await model.settle()
        reports.refuses = .refused(code: 403, serverSays: nil)
        model.takeOut(PlexItemID("2")!)
        XCTAssertEqual(model.started.map(\.id.raw), ["1"], "at once")
        await wait({ model.refusal != nil }, "the word")
        XCTAssertEqual(model.started.map(\.id.raw), ["1", "2"])
        XCTAssertEqual(model.refusal, "The server did not take it off the list.")
        model.mark(PlexItemID("1")!, kind: .movie, watched: true)
        XCTAssertEqual(model.started.map(\.id.raw), ["2"], "a watched one is no longer one to go on with")
        await wait({ model.started.count == 2 }, "back")
        XCTAssertEqual(model.refusal, "The server did not take the mark.")
        reports.refuses = nil
        model.tryAgain()
        await wait({ reports.told == ["watched 1"] }, "sent again")
        XCTAssertEqual(model.started.map(\.id.raw), ["2"])
    }

    func testAnEpisodeOfTheStageBringsItsShowAsOneEvening() async {
        let queries = Queries()
        queries.episodeList = [episode(1, season: 1, watched: .yes), episode(2, season: 1, place: 60), episode(1, season: 2)]
        queries.startedList = [queries.episodeList[1]]
        let model = PlexWatchModel(desk: invented(queries))
        var played: [(titles: [String], index: Int)] = []
        model.play = { titles, index, _, _ in played.append((titles.map(\.title), index)) }
        model.appeared()
        await model.settle()
        XCTAssertEqual(model.selection, .stage, "Resume has the focus")
        model.activate(model.selection) { _ in XCTFail("Return on the stage plays") }
        await model.settle()
        XCTAssertEqual(played.count, 1)
        XCTAssertEqual(played.first?.titles, ["Northline · S1 E1 · Part 1", "Northline · S1 E2 · Part 2", "Northline · S2 E1 · Part 1"])
        XCTAssertEqual(played.first?.index, 1)
    }

    func testTheShowHandsOverAllEpisodesFromTheChosenOne() async {
        let queries = Queries()
        queries.episodeList = [episode(1, season: 1, watched: .yes), episode(2, season: 1), episode(1, season: 0)]
        let model = PlexShowModel(desk: invented(queries), id: PlexItemID("500")!)
        var played: [(count: Int, index: Int)] = []
        model.play = { titles, index, _, _ in played.append((titles.count, index)) }
        model.appeared()
        await model.settle()
        XCTAssertEqual(model.selection, queries.episodeList[1].id, "opened at the next one")
        model.resume()
        model.playSelected()
        XCTAssertEqual(played.map(\.index), [1, 1])
        XCTAssertEqual(played.map(\.count), [3, 3])
        XCTAssertEqual(model.facts, "2021 · Crime · 3 episodes, 2 unwatched")
    }

    func testMoreThanTenMarksAskFirstAndAllBeforeLeavesTheRest() async {
        let queries = Queries(), reports = Reports()
        queries.episodeList = (1...30).map { episode($0, season: $0 <= 12 ? 1 : 2, watched: $0 <= 2 ? .yes : .no) }
        let model = PlexShowModel(desk: invented(queries, reports), id: PlexItemID("501")!)
        var asked: [String] = [], answer = false
        model.confirm = { words, _ in asked.append(words); return answer }
        model.appeared()
        await model.settle()
        model.markAllBefore(20)
        await wait({ asked.count == 1 }, "the question")
        XCTAssertEqual(asked, ["Mark 18 episodes as watched?"], "the two that are watched are not counted")
        XCTAssertEqual(model.unwatched, 28, "No: nothing happens")
        answer = true
        model.markAllBefore(20)
        let order = queries.episodeList.map { "watched \($0.id.raw)" }
        await wait({ reports.told.count == 18 }, "sent")
        XCTAssertEqual(reports.told, Array(order[2..<20]))
        XCTAssertEqual(model.unwatched, 10)
        model.markAllBefore(24)
        await wait({ reports.told.count == 22 }, "four more, without asking")
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(reports.told, Array(order[2..<24]))
        model.mark(season: model.layout.seasons[1], watched: false)
        await wait({ asked.count == 3 }, "a whole season asks")
        XCTAssertEqual(asked.last, "Mark 12 episodes as unwatched?")
    }

    func testARefusedMarkOfAnEpisodeGoesBack() async {
        let queries = Queries(), reports = Reports()
        queries.episodeList = [episode(1, season: 1, place: 40), episode(2, season: 1)]
        reports.refuses = .refused(code: 403, serverSays: nil)
        let model = PlexShowModel(desk: invented(queries, reports), id: PlexItemID("502")!)
        model.appeared()
        await model.settle()
        model.mark(model.episodes[0].id, watched: true)
        XCTAssertEqual(model.episodes[0].title.watched, .yes, "at once")
        await wait({ model.refusal != nil }, "the word")
        XCTAssertEqual(model.episodes[0].title.place, 40)
    }

    func testAWholeShowFromTheNewPostersAsksFirst() async {
        let queries = Queries(), reports = Reports()
        queries.newestList = [PlexTitle(id: PlexItemID("900")!, kind: .show, title: "Northline", sortTitle: "Northline", addedAt: 10)]
        let model = PlexWatchModel(desk: invented(queries, reports))
        var asked: [String] = [], answer = false
        model.confirm = { words, _ in asked.append(words); return answer }
        model.appeared()
        await model.settle()
        model.mark(PlexItemID("900")!, kind: .show, watched: true)
        await wait({ asked.count == 1 }, "the question")
        XCTAssertEqual(asked, ["Mark every episode of Northline as watched?"])
        answer = true
        model.mark(PlexItemID("900")!, kind: .show, watched: true)
        await wait({ reports.told == ["watched 900"] }, "sent once")
        XCTAssertEqual(model.newest.first?.watched, .yes)
    }

    // MARK: The list

    func testAThousandEpisodesAreOnlyTheRowsInView() {
        let seasons = (0..<1_000).map { $0 / 50 + 1 }
        let layout = PlexShowLayout(seasons: seasons)
        XCTAssertEqual(layout.seasons.count, 20)
        XCTAssertEqual(layout.height, 240 + 20 * 44 + 1_000 * 97)
        for offset in [CGFloat(0), 5_000, 48_000, layout.height - 800] {
            let rows = layout.visible(offset: offset, viewport: 800).reduce(0) { $0 + $1.rows.count }
            XCTAssertLessThan(rows, 16, "at \(offset)")
            XCTAssertGreaterThan(rows, 4, "at \(offset)")
        }
        XCTAssertEqual(layout.top(of: 0), 284)
        XCTAssertEqual(layout.top(of: 50), layout.seasons[1].top + 44)
        XCTAssertNil(layout.pinned(offset: 0))
        XCTAssertEqual(layout.pinned(offset: layout.seasons[1].top - 10)?.season, 0)
        XCTAssertEqual(layout.pinned(offset: layout.seasons[1].top - 10)?.push, -34, "the next heading pushes it up")
        XCTAssertEqual(layout.pinned(offset: layout.seasons[1].top + 10)?.season, 1)
        XCTAssertEqual(layout.offset(showing: 0, viewport: 800), 0, "near the head, the head stays")
        let far = layout.offset(showing: 500, viewport: 800)
        XCTAssertTrue(far < layout.top(of: 500)! - 44 && far + 800 > layout.top(of: 500)! + 97, "under its heading")
    }

    func testArrowsJumpSeasons() async {
        let queries = Queries()
        queries.episodeList = (1...9).map { episode($0, season: ($0 - 1) / 3 + 1) }
        let model = PlexShowModel(desk: invented(queries), id: PlexItemID("503")!)
        model.appeared()
        await model.settle()
        model.moveSeason(1)
        XCTAssertEqual(model.selected, 3)
        model.move(by: 1)
        model.moveSeason(-1)
        XCTAssertEqual(model.selected, 3, "to the start of the season first")
        model.moveSeason(-1)
        XCTAssertEqual(model.selected, 0)
        model.move(by: -5)
        XCTAssertEqual(model.selected, 0)
        model.move(by: 100)
        XCTAssertEqual(model.selected, 8)
    }

    func testNothingChangesItsSize() {
        func size(_ view: some View) -> CGSize { NSHostingView(rootView: view).fittingSize }
        XCTAssertEqual(size(PlexPlayButton(word: "Resume") {}), size(PlexPlayButton(word: "Play", isFocused: true) {}))
        let desk = invented(Queries())
        var long = episode(1, season: 1, place: 500)
        long.summary = String(repeating: "A long line about what happens. ", count: 40)
        long.title.title = String(repeating: "Very Long ", count: 30)
        for one in [episode(1, season: 1), long] {
            XCTAssertEqual(size(PlexEpisodeRow(desk: desk, one: one, isSelected: one.title.place > 0).frame(width: 700)).height, PlexShowLayout.row)
            XCTAssertEqual(size(PlexStartedCard(desk: desk, one: one, isSelected: true)), size(PlexStartedCard(desk: desk, one: episode(2, season: 1), isSelected: false)))
        }
        XCTAssertEqual(size(PlexSeasonHeading(name: "Specials", count: 1, unwatched: 0).frame(width: 600)).height, PlexShowLayout.heading)
        XCTAssertEqual(size(PlexNewPoster(desk: desk, title: film(1).title, isSelected: true)), size(PlexNewPoster(desk: desk, title: long.title, isSelected: false)))
    }

    func testEveryWordOfAStateIsOneSentenceOrTwo() {
        XCTAssertEqual(PlexWords.failed(.unreachable(server: "Den Server"), server: "Den Server"), "Den Server does not answer. It may be asleep.")
        XCTAssertEqual(PlexWords.failed(.starting(progress: nil), server: "Den Server"), "Den Server is starting up. Reel tries again by itself.")
        XCTAssertEqual(PlexWords.failed(.noNetwork, server: "x"), PlexError.noNetwork.sentence)
        XCTAssertEqual(PlexWords.time(75 * 60), "1 h 15 min")
        XCTAssertEqual(PlexWords.time(30), "under 1 min")
        XCTAssertEqual(PlexStartedCard.line(episode(5, season: 2)), "Next: S2 E5")
        XCTAssertEqual(PlexStartedCard.line(episode(5, season: 2, place: 2_520)), "S2 E5 · 8 min left")
        XCTAssertEqual(PlexStage.facts(film(1, place: 4_500)), "1 h 15 min watched · 25 min left")
    }

    func testTheMomentOfTheCardIsThePreviewAtThePlace() {
        var one = film(1, place: 90.5)
        XCTAssertNil(PlexStartedCard.moment(one, server: PlexSample.server.id), "a list that names no file")
        one.versions = [PlexVersion(id: 1, index: 0, parts: [.init(id: 77, key: "/library/parts/77/1/a.mkv", size: 1, duration: 6_000)])]
        XCTAssertEqual(PlexStartedCard.moment(one, server: PlexSample.server.id)?.path, "/library/parts/77/indexes/sd/90500")
        one.title.place = 0
        XCTAssertNil(PlexStartedCard.moment(one, server: PlexSample.server.id))
    }

    // MARK: With the stand-in and the real types

    private func real() throws -> (px: PXPlay, desk: PlexDesk, disk: PlexDisk, folder: URL) {
        let px = try PXPlay()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PXWatch-" + UUID().uuidString)
        let disk = PlexDisk(root: folder)
        Preferences.shared.defaults.removeObject(forKey: PlexWatchModel.visitKey + px.server.id.raw)
        return (px, PlexData.desk(server: px.server, client: px.client, reports: px.reporter, disk: disk), disk, folder)
    }

    private func end(_ px: PXPlay, _ folder: URL) {
        Preferences.shared.defaults.removeObject(forKey: PlexWatchModel.visitKey + px.server.id.raw)
        px.end()
        try? FileManager.default.removeItem(at: folder)
    }

    func testWatchShowsWhatWasSeenAtOnceAlsoWhenTheServerSleeps() async throws {
        let (px, desk, disk, folder) = try real()
        defer { end(px, folder) }
        let first = PlexWatchModel(desk: desk)
        first.report = { _, _ in }
        first.appeared()
        await first.settle()
        XCTAssertNil(first.failure)
        XCTAssertFalse(first.started.isEmpty)
        XCTAssertEqual(first.newest.count, 60)
        XCTAssertEqual(first.newest.map(\.addedAt), first.newest.map(\.addedAt).sorted(by: >))

        try px.standIn.fault("status", ["code": "503"])
        let later = PlexWatchModel(desk: PlexData.desk(server: px.server, client: px.client, reports: px.reporter, disk: disk))
        later.report = { _, _ in }
        later.appeared()
        await later.settle()
        XCTAssertNotNil(later.failure)
        XCTAssertTrue(later.isShown)
        XCTAssertEqual(later.started.map(\.id), first.started.map(\.id))
        XCTAssertEqual(later.newest.map(\.id), first.newest.map(\.id))
    }

    func testContinueWatchingAndAMarkReachTheServer() async throws {
        let (px, desk, _, folder) = try real()
        defer { end(px, folder) }
        let model = PlexWatchModel(desk: desk)
        model.appeared()
        await model.settle()
        let count = model.started.count
        XCTAssertGreaterThan(count, 3)
        let out = model.started[1].id
        model.takeOut(out)
        await wait({ (try? px.requests("/actions/removeFromContinueWatching").count) == 1 }, "told")
        XCTAssertNil(model.refusal)
        model.ask()
        await model.settle()
        XCTAssertFalse(model.started.contains { $0.id == out })
        let film = try XCTUnwrap(model.started.first { $0.episode == nil })
        model.mark(film.id, kind: .movie, watched: true)
        await wait({ (try? px.requests("/:/scrobble").count) == 1 }, "marked")
        model.ask()
        await model.settle()
        XCTAssertFalse(model.started.contains { $0.id == film.id })
    }

    func testAShowOfAThousandEpisodesOpensAtTheNextOne() async throws {
        let (px, desk, _, folder) = try real()
        defer { end(px, folder) }
        let model = PlexShowModel(desk: desk, id: PlexItemID("200000")!)
        model.appeared()
        await model.settle()
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.episodes.count, 1_000)
        XCTAssertGreaterThan(model.layout.seasons.count, 1)
        XCTAssertEqual(model.selection, model.next?.id)
        XCTAssertFalse(model.facts.isEmpty)
    }
}
