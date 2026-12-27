import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane PX-WATCH, after its check (REVIEWS/PX-WATCH.md): one test for each cure, and for the rules that had none.
@MainActor
final class PlexWatchCureTests: XCTestCase {
    /// Answers that can be held back: a held one says what was so when it was asked for.
    final class Queries: PlexQuerying, PlexRemembering, @unchecked Sendable {
        private let lock = NSLock()
        var libs = [PlexSample.films, PlexSample.shows]
        var startedList: [PlexDetails] = [], episodeList: [PlexDetails] = [], news: [String: [PlexTitle]] = [:]
        var seen: [PlexDetails]?, seenNews: [PlexTitle]?
        var failure: PlexError?
        /// The library whose newest titles are answered with 500.
        var broken: String?
        var holds = false
        private var asked = 0, waiting: [CheckedContinuation<Void, Never>] = []
        var timesAsked: Int { lock.withLock { asked } }
        private var detailsFailed = 0
        /// With the questions about a show that failed.
        var timesTried: Int { lock.withLock { asked + detailsFailed } }
        var held: Int { lock.withLock { waiting.count } }
        /// Lets the oldest one go on.
        func release() { lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }?.resume() }

        private func answer<T: Sendable>(_ now: T) async throws(PlexError) -> T {
            lock.withLock { asked += 1 }
            if let failure { throw failure }
            if holds { await withCheckedContinuation { going in lock.withLock { waiting.append(going) } } }
            return now
        }
        func libraries() async throws(PlexError) -> [PlexLibrary] { if let failure { throw failure }; return libs }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { try await answer(startedList) }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] {
            if let failure { throw failure }
            if broken == library.id { throw .refused(code: 500, serverSays: nil) }
            return news[library.id] ?? []
        }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
            if let failure { lock.withLock { detailsFailed += 1 }; throw failure }
            return PlexDetails(title: PlexTitle(id: item, kind: .show, title: "Northline", sortTitle: "Northline"))
        }
        func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { try await answer(episodeList) }
        func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
        @concurrent func seenLibraries() async -> [PlexLibrary]? { seen == nil ? nil : libs }
        @concurrent func seenStarted() async -> [PlexDetails]? { seen }
        @concurrent func seenNewest(in library: PlexLibrary) async -> [PlexTitle]? { library.kind == .movie ? seenNews : nil }
    }

    /// Takes a number of marks, then fails; keeps the others waiting until they are let go.
    final class Reports: PlexReporting, @unchecked Sendable {
        private let lock = NSLock()
        var failure: PlexError?, takes = 0, holds = false
        private var kept: [PlexItemID] = [], waiting: [CheckedContinuation<Void, Never>] = []
        var told: [PlexItemID] { lock.withLock { kept } }
        var held: Int { lock.withLock { waiting.count } }
        func release() { lock.withLock { let all = waiting; waiting = []; holds = false; return all }.forEach { $0.resume() } }
        func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
        private func take(_ item: PlexItemID) async throws(PlexError) {
            if holds { await withCheckedContinuation { going in lock.withLock { waiting.append(going) } } }
            if let failure, lock.withLock({ kept.count >= takes }) { throw failure }
            lock.withLock { kept.append(item) }
        }
        func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) { for item in items { try await take(item) } }
        func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) { try await take(item) }
        func sendWaiting() async {}
        func waiting() async -> Int { 0 }
    }

    private let show = PlexItemID("500")!
    private let queries = Queries(), reports = Reports(), account = PlexFakeAccount()
    private var old: PlexHouseServices?
    private var house: PlexHouse { .shared }

    override func setUp() async throws {
        _ = NSApplication.shared
        PlexFeature.forced = true
        forget()
        old = house.services
    }

    override func tearDown() async throws {
        queries.holds = false
        while queries.held > 0 { queries.release() }
        reports.release()
        house.windows.forEach { $0.close() }
        house.forget()
        if let old { house.services = old }
        forget()
        PlexFeature.forced = nil
    }

    private func forget() {
        PlexWatchPages.forget(servers: [PlexSample.server.id])
        PlexShowPages.forget()
    }

    private func desk() -> PlexDesk { PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: reports) { _ in PlexSampleStore([]) } }

    private func episode(_ number: Int, _ season: Int = 1, place: Float = 0, watched: Bool = false) -> PlexDetails {
        let title = PlexTitle(id: PlexItemID("\(season * 1_000 + number)")!, kind: .episode, title: "Part \(number)", sortTitle: "", duration: 3_000, place: place,
                              watched: place > 0 ? .partly(left: 0) : watched ? .yes : .no)
        return PlexDetails(title: title, episode: PlexEpisodePlace(show: show, showTitle: "Northline", season: season, number: number))
    }

    private func film(_ number: Int, added: Double = 0, place: Float = 0) -> PlexDetails {
        PlexDetails(title: PlexTitle(id: PlexItemID("\(number)")!, title: "Film \(number)", sortTitle: "", addedAt: UInt32(added), duration: 6_000, place: place))
    }

    private func wait(_ what: String, seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), "waited for \(what)", file: file, line: line)
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func opened(_ model: PlexShowModel) async -> PlexShowModel { model.appeared(); await model.settle(); return model }
    private func opened(_ model: PlexWatchModel) async -> PlexWatchModel { model.appeared(); await model.settle(); return model }

    // MARK: After something was played

    func testAPageInFrontAsksWhenTheServerKnowsWhatWasPlayed() async {
        let watch = await opened(PlexWatchModel(desk: desk())), list = await opened(PlexShowModel(desk: desk(), id: show))
        XCTAssertEqual(queries.timesAsked, 2)
        NotificationCenter.default.post(name: .plexPlayed, object: nil)
        await watch.settle()
        await list.settle()
        XCTAssertEqual(queries.timesAsked, 4, "each of them, without the window doing anything")
        watch.isInFront = false
        list.isInFront = false
        NotificationCenter.default.post(name: .plexPlayed, object: nil)
        await watch.settle()
        await list.settle()
        XCTAssertEqual(queries.timesAsked, 4, "what lies beneath waits")
        watch.appeared()
        list.appeared()
        await watch.settle()
        await list.settle()
        XCTAssertEqual(queries.timesAsked, 6, "until somebody looks")
    }

    /// The window comes to the front before the server has the report: that question learns nothing, and must not be the last one.
    func testAfterAnEpisodeWasSeenToItsEndResumeNamesTheNextOne() async throws {
        let px = try PXPlay(), folder = FileManager.default.temporaryDirectory.appendingPathComponent("PXWatch-" + UUID().uuidString)
        defer { px.end(); try? FileManager.default.removeItem(at: folder) }
        let desk = PlexData.desk(server: px.server, client: px.client, reports: px.reporter, disk: PlexDisk(root: folder))
        let list = await opened(PlexShowModel(desk: desk, id: PlexItemID("200001")!)), seen = try XCTUnwrap(list.next)
        let place = try XCTUnwrap(list.episodes.firstIndex { $0.id == seen.id }), length = Double(seen.title.duration)
        let item = PlexItemAddress(server: px.server.id, item: seen.id, part: 0)
        px.reporter.note(.playing, item: item, at: length - 5, of: length, when: Date())
        await px.reporter.sendWaiting()
        list.cameToTheFront()
        px.reporter.note(.ended, item: item, at: length, of: length, when: Date())
        // What the player's provider and the house do: first the report, then the word to the pages.
        await px.reporter.sendWaiting()
        NotificationCenter.default.post(name: .plexPlayed, object: nil)
        await list.settle()
        XCTAssertEqual(list.next?.id, list.episodes[place + 1].id)
        XCTAssertEqual(list.selection, list.next?.id)
    }

    func testAFilmPlayedElsewhereDoesNotMoveTheListUnderThePerson() async {
        queries.episodeList = (1...9).map { episode($0) }
        let list = await opened(PlexShowModel(desk: desk(), id: show))
        list.select(queries.episodeList[6].id)
        NotificationCenter.default.post(name: .plexPlayed, object: nil)
        await list.settle()
        XCTAssertEqual(list.selected, 6)
        queries.episodeList[0] = episode(1, watched: true)
        NotificationCenter.default.post(name: .plexPlayed, object: nil)
        // (Another question overtakes it.)
        list.ask()
        await list.settle()
        XCTAssertEqual(list.selected, 1, "an episode of this show was seen: to the one after it")
    }

    // MARK: Changes by hand against answers

    func testAMarkOnItsWayHoldsAgainstAQuestionAskedAfterIt() async {
        queries.startedList = [film(1, place: 10), film(2, place: 10), film(3, place: 10)]
        let model = await opened(PlexWatchModel(desk: desk()))
        reports.holds = true
        model.mark(PlexItemID("1")!, kind: .movie, watched: true)
        model.takeOut(PlexItemID("2")!)
        await wait("both on their way") { reports.held == 2 }
        model.ask()
        await model.settle()
        XCTAssertEqual(model.started.map(\.id.raw), ["3"], "the server does not have them yet")
        reports.release()
        await wait("both taken") { reports.told.count == 2 }
        // Asked before it had them, answered after: still an old answer.
        model.ask()
        await model.settle()
        // From here on the server's word counts again: here it still lists all three.
        await wait("the server's word") { model.ask(); return model.started.count == 3 }
    }

    func testASeasonOnItsWayHoldsAgainstAnOlderAnswer() async {
        queries.episodeList = (1...8).map { episode($0) }
        let model = await opened(PlexShowModel(desk: desk(), id: show))
        queries.holds = true
        model.ask()
        await wait("asked before the mark") { queries.held == 1 }
        reports.holds = true
        model.mark(season: model.layout.seasons[0], watched: true)
        queries.release()
        await model.settle()
        XCTAssertEqual(model.unwatched, 0, "an answer from before the mark")
        queries.holds = false
        model.ask()
        await model.settle()
        XCTAssertEqual(model.unwatched, 0, "a question that was asked while the mark was on its way")
        // The last of the eight is taken while another question is under way: its answer knows seven of them.
        queries.holds = true
        model.ask()
        await wait("asked") { queries.held == 1 }
        reports.release()
        await wait("taken") { reports.told.count == 8 }
        await pause(0.05)
        queries.release()
        await model.settle()
        XCTAssertEqual(model.unwatched, 0, "asked before the server had them all")
    }

    func testAnOlderAnswerIsNotShown() async {
        queries.episodeList = [episode(1)]
        let model = await opened(PlexShowModel(desk: desk(), id: show))
        queries.holds = true
        model.ask()
        await wait("the first question") { queries.held == 1 }
        queries.episodeList = [episode(1), episode(2)]
        queries.holds = false
        model.ask()
        await model.settle()
        XCTAssertEqual(model.episodes.count, 2)
        queries.release()
        await pause(0.1)
        XCTAssertEqual(model.episodes.count, 2, "the first question's answer came last")
    }

    // MARK: Every page says the same

    func testAMarkIsSeenOnEveryPageOfTheServer() async {
        queries.episodeList = [episode(1), episode(2), episode(3)]
        queries.startedList = [queries.episodeList[0]]
        queries.news["2"] = [PlexTitle(id: show, kind: .show, title: "Northline", sortTitle: "", addedAt: 5)]
        let desk = desk(), watch = await opened(PlexWatchModel(desk: desk))
        let here = await opened(PlexShowModel(desk: desk, id: show)), there = await opened(PlexShowModel(desk: desk, id: show))
        let other = await opened(PlexShowModel(desk: self.desk(), id: show))
        watch.mark(queries.episodeList[0].id, kind: .episode, watched: true)
        XCTAssertEqual(here.episodes[0].title.watched, .yes)
        XCTAssertEqual(here.next?.id, queries.episodeList[1].id, "Resume names the next one")
        here.mark(queries.episodeList[1].id, watched: true)
        XCTAssertEqual(there.unwatched, 1)
        watch.confirm = { _, _ in true }
        watch.mark(show, kind: .show, watched: true)
        await wait("the whole show") { there.unwatched == 0 && here.unwatched == 0 }
        XCTAssertEqual(other.unwatched, 3, "another server's page hears nothing")
    }

    func testARefusedMarkGoesBackOnEveryPage() async {
        queries.episodeList = [episode(1, place: 100), episode(2)]
        queries.startedList = [film(7, place: 5), queries.episodeList[0]]
        let desk = desk(), watch = await opened(PlexWatchModel(desk: desk)), list = await opened(PlexShowModel(desk: desk, id: show))
        reports.failure = .refused(code: 403, serverSays: nil)
        list.mark(queries.episodeList[0].id, watched: true)
        XCTAssertEqual(watch.started.count, 1, "at once")
        await wait("the word") { list.refusal != nil }
        XCTAssertEqual(watch.started.map(\.id.raw), ["7", "1001"], "back where it was")
        XCTAssertEqual(list.episodes[0].title.place, 100)
    }

    func testAMarkInWatchIsOnTheWallToo() async throws {
        let px = try PXPlay(), folder = FileManager.default.temporaryDirectory.appendingPathComponent("PXWatch-" + UUID().uuidString)
        defer { px.end(); try? FileManager.default.removeItem(at: folder) }
        let desk = PlexData.desk(server: px.server, client: px.client, reports: px.reporter, disk: PlexDisk(root: folder)), wall = desk.catalog(PlexSample.films)
        let model = await opened(PlexWatchModel(desk: desk)), film = try XCTUnwrap(model.started.first { $0.episode == nil })
        wall.arrange(.title, show: .everything)
        func onWall() -> PlexTitle? { (0..<wall.count).lazy.compactMap { wall.title(at: $0) }.first { $0.id == film.id } }
        await wait("the wall", seconds: 20) { onWall()?.place == film.title.place }
        // Refused: as it was before, with its place.
        try px.standIn.fault("status", ["code": "429", "role": "server", "path": "/:/scrobble"])
        model.mark(film.id, kind: .movie, watched: true)
        await wait("the word", seconds: 15) { model.refusal != nil }
        await wait("the place on the wall") { onWall()?.place == film.title.place && onWall()?.watched == .partly(left: 0) }
        try px.standIn.faultsOff()
        model.tryAgain()
        await wait("on the wall") { onWall()?.watched == .yes }
        await wait("told") { (try? px.item(film.id.raw)["viewCount"] as? Int) ?? 0 > 0 }
        XCTAssertEqual(onWall()?.watched, .yes)
    }

    func testAServerThatGoesAwayInTheMiddleOfASeason() async {
        queries.episodeList = (1...8).map { episode($0) }
        let model = await opened(PlexShowModel(desk: desk(), id: show))
        var reported: [PlexError] = []
        model.report = { error, _ in reported.append(error) }
        (reports.failure, reports.takes) = (.unreachable(server: "Den Server"), 5)
        model.mark(season: model.layout.seasons[0], watched: true)
        XCTAssertEqual(model.unwatched, 0)
        await wait("the window's notice") { !reported.isEmpty }
        XCTAssertEqual(model.unwatched, 3, "five were taken")
        XCTAssertNil(model.refusal, "the window says it")
        // One of them was taken after all, its answer got lost.
        queries.episodeList = (1...8).map { episode($0, watched: $0 < 7) }
        let before = queries.timesAsked
        model.serverAnswered()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, before + 1, "asked again as soon as it is back")
        XCTAssertEqual(model.unwatched, 2)
        model.serverAnswered()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, before + 1, "once")
    }

    /// A server that answers everybody but the page: every answer to somebody else is told to the page, and it asks at most once a minute until it is answered itself.
    func testAPageThatGoesOnFailingAsksOnceAMinute() async {
        queries.episodeList = (1...3).map { episode($0) }
        let watch = PlexWatchModel(desk: desk()), page = await opened(PlexShowModel(desk: desk(), id: show))
        var time = Date()
        watch.now = { time }
        page.now = { time }
        watch.ask()
        await watch.settle()
        queries.failure = .unreachable(server: "Den Server")
        watch.ask()
        await watch.settle()
        page.ask()
        await page.settle()
        for (name, answered, settle) in [("Watch", watch.serverAnswered, watch.settle), ("the show", page.serverAnswered, page.settle)] as [(String, () -> Void, () async -> Void)] {
            func asks(_ times: Int) async -> Int {
                let before = queries.timesTried
                for _ in 0..<times { answered(); await settle() }
                return queries.timesTried - before
            }
            var asked = await asks(1)
            XCTAssertGreaterThan(asked, 0, "\(name): at once when the server is back")
            asked = await asks(5)
            XCTAssertEqual(asked, 0, "\(name): not again and again")
            time.addTimeInterval(PlexWatchModel.asksAgainAfter + 1)
            asked = await asks(1)
            XCTAssertGreaterThan(asked, 0, "\(name): once more after a minute")
        }
        // Answered at last: the next failure is asked for at once again.
        queries.failure = nil
        time.addTimeInterval(PlexWatchModel.asksAgainAfter + 1)
        watch.serverAnswered()
        await watch.settle()
        queries.failure = .unreachable(server: "Den Server")
        watch.ask()
        await watch.settle()
        let before = queries.timesTried
        watch.serverAnswered()
        await watch.settle()
        XCTAssertGreaterThan(queries.timesTried, before)
    }

    func testTryAgainSendsOnlyWhatWasNotTaken() async {
        queries.episodeList = (1...20).map { episode($0) }
        let model = await opened(PlexShowModel(desk: desk(), id: show))
        var questions = 0
        model.confirm = { _, _ in questions += 1; return true }
        (reports.failure, reports.takes) = (.refused(code: 403, serverSays: nil), 5)
        model.mark(season: model.layout.seasons[0], watched: true)
        await wait("the word") { model.refusal != nil }
        XCTAssertEqual(model.unwatched, 15)
        reports.failure = nil
        model.tryAgain()
        await wait("the rest") { reports.told.count == 20 }
        XCTAssertEqual(reports.told, queries.episodeList.map(\.id))
        XCTAssertEqual(questions, 1, "it was answered already")
    }

    // MARK: Menus and lists that change

    func testAMenuMeansTheEpisodeItWasOpenedOn() async {
        queries.episodeList = [episode(2), episode(3), episode(1, 2)]
        let model = await opened(PlexShowModel(desk: desk(), id: show))
        var played: [String] = []
        model.play = { titles, index, _, _ in played.append(titles[index].item.raw) }
        let chosen = model.parts(offset: 0, viewport: 2_000)
        let row = chosen[0].rows[1].one, season = chosen[1].season
        queries.episodeList = [episode(1), episode(2), episode(3), episode(4), episode(1, 2), episode(2, 2)]
        model.ask()
        await model.settle()
        model.mark(row.id, watched: true)
        XCTAssertEqual(model.episodes.filter { $0.title.watched == .yes }.map(\.id.raw), ["1003"])
        model.play(row.id, from: .beginning)
        model.play(season: season)
        XCTAssertEqual(played, ["1003", "2001"])
        model.mark(season: season, watched: true)
        XCTAssertEqual(model.episodes.filter { $0.title.watched == .yes }.map(\.id.raw), ["1003", "2001", "2002"])
        model.markAllBefore(row.id)
        XCTAssertEqual(model.episodes.filter { $0.title.watched == .yes }.map(\.id.raw), ["1001", "1002", "1003", "2001", "2002"])
        // Gone altogether.
        queries.episodeList = []
        model.ask()
        await model.settle()
        model.mark(row.id, watched: false)
        model.markAllBefore(row.id)
        model.markAllBefore(3)
        model.mark(season: season, watched: false)
        model.play(season: season)
        XCTAssertEqual(model.unwatched(in: season), 0)
        XCTAssertEqual(played.count, 2)
    }

    // MARK: The show's own rules

    func testTheShowIsAskedAgainOnlyAfterAMinute() async {
        var time = Date(timeIntervalSince1970: 100)
        let model = PlexShowModel(desk: desk(), id: show)
        model.now = { time }
        _ = await opened(model)
        model.cameToTheFront()
        model.appeared()
        time += 59
        model.cameToTheFront()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, 1)
        time += 2
        model.cameToTheFront()
        await model.settle()
        XCTAssertEqual(queries.timesAsked, 2)
    }

    func testAnAnswerDoesNotMoveTheRowAPersonHasChosen() async {
        queries.episodeList = (1...9).map { episode($0) }
        let model = await opened(PlexShowModel(desk: desk(), id: show))
        model.move(by: 5)
        let chosen = model.selection, reveals = model.reveals
        queries.episodeList = [episode(1, watched: true)] + (2...12).map { episode($0) }
        model.ask()
        await model.settle()
        XCTAssertEqual(model.selection, chosen)
        XCTAssertEqual(model.reveals, reveals)
    }

    func testAServerThatDoesNotAnswerIsTheWindowsNews() async {
        queries.failure = .unreachable(server: "Den Server")
        let list = PlexShowModel(desk: desk(), id: show), watch = PlexWatchModel(desk: desk())
        var told: [String] = []
        list.report = { error, _ in told.append("show \(error == .unreachable(server: "Den Server"))") }
        watch.report = { error, _ in told.append("watch \(error == .unreachable(server: "Den Server"))") }
        _ = await opened(list)
        _ = await opened(watch)
        XCTAssertEqual(told, ["show true", "watch true"])
        queries.failure = .gone
        list.ask()
        await list.settle()
        XCTAssertEqual(told.count, 2, "a show that is gone is the page's own")
    }

    // MARK: What is new

    func testTheVisitIsTheLastAnswerThatWasShown() async {
        let key = PlexWatchModel.visitKey + PlexSample.server.id.raw
        // Asleep: what was seen the last time is no look at what is new.
        Preferences.shared.defaults.set(1_000.0, forKey: key)
        queries.seen = [film(1, place: 10)]
        queries.seenNews = [film(2, added: 100).title]
        queries.failure = .unreachable(server: "Den Server")
        let asleep = PlexWatchModel(desk: desk())
        asleep.report = { _, _ in }
        asleep.now = { Date(timeIntervalSince1970: 3_000) }
        _ = await opened(asleep)
        XCTAssertTrue(asleep.isShown)
        asleep.windowClosed()
        XCTAssertEqual(Preferences.shared.defaults.double(forKey: key), 1_000)
        // Open for days: what came after the last answer was never shown.
        queries.failure = nil
        var time = Date(timeIntervalSince1970: 4_000)
        let open = PlexWatchModel(desk: desk())
        open.now = { time }
        _ = await opened(open)
        // One library does not answer: what is new in it is not known.
        queries.broken = "2"
        time = Date(timeIntervalSince1970: 5_000)
        open.ask()
        await open.settle()
        time = Date(timeIntervalSince1970: 500_000)
        open.windowClosed()
        XCTAssertEqual(Preferences.shared.defaults.double(forKey: key), 4_000)
        queries.broken = nil
        queries.news["1"] = [film(9, added: 300_000).title, film(2, added: 100).title]
        let next = PlexWatchModel(desk: desk())
        next.now = { Date(timeIntervalSince1970: 500_100) }
        _ = await opened(next)
        XCTAssertEqual(next.groups.first?.titles.map(\.title), ["Film 9"])
        XCTAssertTrue(next.groups.first?.heading.hasPrefix("New Since") ?? false)
    }

    func testALibraryThatFailsTakesNothingElseWithIt() async {
        queries.startedList = [film(1, place: 10)]
        queries.news = ["1": [film(2, added: 5).title], "2": [PlexTitle(id: show, kind: .show, title: "Northline", sortTitle: "", addedAt: 9)]]
        queries.broken = "2"
        let model = await opened(PlexWatchModel(desk: desk()))
        XCTAssertTrue(model.isShown)
        XCTAssertEqual(model.stage?.id.raw, "1")
        XCTAssertEqual(model.newest.map(\.id.raw), ["2"])
        queries.broken = nil
        model.serverAnswered()
        await model.settle()
        XCTAssertEqual(model.newest.map(\.id.raw), ["500", "2"])
        XCTAssertNil(model.failure)
        queries.broken = "2"
        model.ask()
        await model.settle()
        XCTAssertEqual(model.newest.map(\.id.raw), ["500", "2"], "it keeps what it had")
        // Nothing but the failure: that is no empty server.
        (queries.startedList, queries.news) = ([], [:])
        let bare = await opened(PlexWatchModel(desk: desk()))
        XCTAssertFalse(bare.isShown)
        XCTAssertNotNil(bare.failure)
    }

    // MARK: How it looks

    func testAColorThatIsNotKnownIsNotBlack() {
        XCTAssertEqual(PlexArt.ground(0), PlexArt.ground(nil))
        XCTAssertNotEqual(PlexArt.ground(0), PlexArt.color(0))
        XCTAssertEqual(PlexArt.ground(0x204060), PlexArt.color(0x204060))
    }

    // MARK: In the window

    private func open(_ place: PlexPlace) async -> PlexWindow {
        house.services = PlexHouseServices(account: account, client: { server, _ in PlexFakeClient(server: server.id) }, desk: { [queries, reports] server, _ in
            PlexDesk(server: server, queries: queries, pictures: PlexSamplePictures(), reports: reports) { _ in PlexSampleStore([]) }
        }, browse: { _ in }, retryWaits: [600])
        account.signInState = .signedIn
        house.show(place)
        await wait("the desk") { house.desk != nil }
        await pause(0.8)
        return house.windows[0]
    }

    private func list(_ window: PlexWindow) -> PlexShowModel { PlexShowPages.model(for: window.navigation, desk: house.desk!, id: show) }
    private func watch(_ window: PlexWindow) -> PlexWatchModel { PlexWatchPages.model(for: window.navigation, desk: house.desk!) }

    private func scroller(_ view: NSView?, tall: CGFloat) -> NSScrollView? {
        guard let view else { return nil }
        if let found = view as? NSScrollView, (found.documentView?.frame.height ?? 0) > tall { return found }
        return view.subviews.lazy.compactMap { self.scroller($0, tall: tall) }.first
    }

    private func press(_ code: UInt16, _ letter: String, _ window: NSWindow) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code) else { return }
        window.sendEvent(event)
    }

    /// Ended the app: the row in view was asked for once more, by its number in a list that was gone.
    func testAListThatGetsShorterWhileItsEndIsInView() async {
        queries.episodeList = (0..<300).map { episode($0 % 30 + 1, $0 / 30 + 1) }
        let window = await open(.show(show)), model = list(window)
        XCTAssertEqual(model.episodes.count, 300)
        for left in [290, 250, 100, 30, 3, 0] {
            model.move(by: 300)
            await pause(0.5)
            queries.episodeList = Array(queries.episodeList.prefix(left))
            model.ask()
            await model.settle()
            await pause(0.4)
            XCTAssertEqual(model.episodes.count, left)
        }
    }

    func testReturnWorksOnceTheServerIsBack() async {
        queries.episodeList = [episode(1), episode(2)]
        queries.startedList = [film(1, place: 10)]
        let window = await open(.library("2"))
        for place in [PlexPlace.watch, .show(show)] {
            queries.failure = .unreachable(server: "Den Server")
            window.navigation.go(to: place)
            await pause(0.6)
            var played = 0
            if place == .watch { watch(window).play = { _, _, _, _ in played += 1 } } else { list(window).play = { _, _, _, _ in played += 1 } }
            queries.failure = nil
            house.tryAgain()
            await wait("the page") { place == .watch ? watch(window).isShown : list(window).isShown }
            await pause(0.6)
            press(36, "\r", window)
            await pause(0.3)
            XCTAssertEqual(played, 1, "\(place)")
        }
    }

    func testAShowWhoseNextEpisodeIsInViewOpensAtItsHead() async {
        queries.episodeList = (1...12).map { episode($0, watched: $0 < 2) }
        let window = await open(.library("2"))
        window.setContentSize(PlexWindow.smallestSize)
        window.navigation.go(to: .show(show))
        await pause(1.2)
        let found = scroller(window.contentView, tall: 1_000)
        XCTAssertNotNil(found)
        XCTAssertEqual((found?.contentView.bounds.origin.y ?? -1) + (found?.contentInsets.top ?? 0), 0, accuracy: 0.5, "the second episode is in view without scrolling")
    }

    func testTheFirstLookHasItsFinalSize() async {
        queries.startedList = (1...4).map { film($0, place: 10) }
        queries.news["1"] = [film(9, added: Date().timeIntervalSince1970 - 3_600).title]
        queries.holds = true
        let window = await open(.watch), model = watch(window)
        XCTAssertFalse(model.isShown)
        let first = scroller(window.contentView, tall: 500)?.documentView?.frame.height
        XCTAssertNotNil(first)
        queries.holds = false
        queries.release()
        await wait("the answer") { model.isShown }
        await pause(0.5)
        XCTAssertEqual(scroller(window.contentView, tall: 500)?.documentView?.frame.height ?? 0, first ?? -1, accuracy: 1, "the answer pushes nothing away")
    }
}
