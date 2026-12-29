import XCTest
@testable import Reel

/// Lane PX-PLAY: whole stories. Playing again, a pause that lasts, a short break, another device, a title in trouble: what the server has in the end, and where the film goes on.
@MainActor
final class PlexGoesOnTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    private func playable(_ number: String, _ title: String? = nil, parts: Int = 1, duration: Double = 40) -> PlexPlayable {
        PlexPlayable(item: PlexItemID(number)!, title: title ?? "Film \(number)", duration: duration, parts: parts)
    }
    private func address(_ number: String) -> PlexItemAddress { PlexItemAddress(server: px.server.id, item: PlexItemID(number)!, part: 0) }
    private func stops(_ number: String) throws -> [PlexStandIn.Seen] { try px.reports(number).filter { $0.query["state"] == "stopped" } }
    private func length(_ seen: PlexStandIn.Seen) -> Double { seen.query["duration"].flatMap(Double.init) ?? 0 }
    private func session(_ seen: PlexStandIn.Seen) -> String { seen.headers.first { $0.key.lowercased() == "x-plex-session-identifier" }?.value ?? "-" }
    private func place(_ number: String) throws -> Double { ((try px.item(number)["viewOffset"] as? NSNumber)?.doubleValue ?? 0) / 1000 }
    private func isStarted(_ number: String) throws -> Bool { try px.standIn.get("/hubs/continueWatching/items").items.contains { $0["ratingKey"] as? String == number } }
    private func networkChanged() throws { let provider = px.provider; try PXPlay.finish { await provider.networkChanged() } }
    private func closed(_ model: PlayerModel) { model.close(); K6.spin(3) { (try? px.standIn.counts().openSessions.isEmpty) == true } }

    // MARK: Play, while it plays

    func testPlayedAgainInTheSameWindowTheFirstTimeIsToldWhole() throws {
        px = try PXPlay(long: true, clock: 10)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(2)
        px.play(["100000"], from: .beginning, in: model)
        K6.spin(1)
        let told = try stops("100000")
        XCTAssertEqual(told.count, 1)
        XCTAssertTrue(told.allSatisfy { length($0) > 0 && $0.query["time"] != "0" }, "\(told.map(\.query))")
    }

    func testAListThatHoldsTheEpisodeThatPlaysTellsItWhole() throws {
        px = try PXPlay(long: true, clock: 10)
        let model = px.player(), list = (0..<4).map { playable("400000\($0)", "Northline · S1 E\($0 + 1)") }
        PlexPlayer.play(list, from: .beginning, server: px.server.id, in: model)
        K6.spin(15) { model.isPlaying && model.currentTime > 1 }
        PlexPlayer.play(Array(list.reversed()), from: .beginning, server: px.server.id, in: model)
        K6.spin(15) { model.url == px.url("4000003") && model.isPlaying }
        K6.spin(1)
        let told = try stops("4000000")
        XCTAssertEqual(told.count, 1)
        XCTAssertTrue(told.allSatisfy { length($0) > 0 }, "\(told.map(\.query))")
    }

    /// Stopped in the second half: Resume from the page, twice.
    private func playSecondHalf(clock: Double = 0.5) throws -> (model: PlayerModel, whole: Double) {
        px = try PXPlay(long: true, clock: clock)
        let whole = (try px.item("100050")["duration"] as! Double) / 1000
        try px.place("100050", whole / 2 + 15)
        let model = px.player()
        PlexPlayer.play([playable("100050", "Two Reels", parts: 2, duration: whole)], from: .resume, server: px.server.id, in: model)
        K6.spin(30) { model.url == px.url("100050", part: 1) && model.isPlaying && model.currentTime > 16 }
        XCTAssertEqual(model.url, px.url("100050", part: 1))
        return (model, whole)
    }

    func testAFilmInTwoFilesPlayedAgainGoesOnInItsSecondOne() throws {
        let (model, whole) = try playSecondHalf(clock: 10)
        PlexPlayer.play([playable("100050", "Two Reels", parts: 2, duration: whole)], from: .resume, server: px.server.id, in: model)
        K6.spin(15) { model.url == px.url("100050", part: 1) && model.isPlaying && model.currentTime > 15 }
        XCTAssertEqual(model.url, px.url("100050", part: 1))
        XCTAssertGreaterThan(model.currentTime, 14)
        closed(model)
        XCTAssertGreaterThan(try place("100050"), whole / 2 + 14)
    }

    func testAFilmInTwoFilesPausedWhileItOpensStandsInItsSecondOne() throws {
        px = try PXPlay(long: true)
        let whole = (try px.item("100050")["duration"] as! Double) / 1000
        try px.place("100050", whole / 2 + 15)
        let model = px.player()
        PlexPlayer.play([playable("100050", "Two Reels", parts: 2, duration: whole)], from: .resume, server: px.server.id, in: model)
        model.pause()
        K6.spin(20) { model.url == px.url("100050", part: 1) && model.status == .ready }
        K6.spin(1)
        XCTAssertEqual(model.url, px.url("100050", part: 1))
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.currentTime, 15, accuracy: 1)
        closed(model)
        XCTAssertEqual(try place("100050"), whole / 2 + 15, accuracy: 1, "the first file has said nothing")
    }

    func testPreviousLeadsToTheFirstFileOfAFilmInTwoAndStaysThere() throws {
        let (model, whole) = try playSecondHalf()
        model.openPrevious()
        K6.spin(8) { model.url == px.url("100050", part: 0) && model.isPlaying && model.currentTime > 2 }
        XCTAssertEqual(model.url, px.url("100050", part: 0))
        XCTAssertGreaterThan(model.currentTime, 1)
        closed(model)
        XCTAssertLessThan(try place("100050"), whole / 2)
    }

    func testAPreparationThatWasGivenUpTakesNothingFromTheFilmThatPlays() throws {
        px = try PXPlay(long: true)
        let model = px.player(), url = px.url("100000")
        try px.standIn.fault("slow", ["delay": "3000", "path": "/library/metadata/100000", "next": "1"])
        PlexPlayer.play([playable("100000")], from: .resume, server: px.server.id, in: model)
        K6.spin(0.5)
        px.play(["100000"], from: .beginning, in: model)
        K6.spin(4)
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        XCTAssertNotNil(px.provider.openable(url), "it plays, and nothing is known of its address any more")
        XCTAssertNil(px.provider.entry(url)?.error)
    }

    // MARK: Paused, and another network

    func testAPausedFilmIsStillToldAndClosedAfterAnotherNetwork() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        try networkChanged()
        K6.spin(10) { model.status == .ready }
        XCTAssertFalse(model.isPlaying)
        let before = try px.reports("100000").count
        K6.spin(3)
        XCTAssertGreaterThan(try px.reports("100000").count - before, 2, "it says nothing any more")
        model.seek(to: 30)
        K6.spin(1)
        closed(model)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
        XCTAssertEqual(try px.standIn.counts().sessions, 1)
        XCTAssertEqual(try place("100000"), 30, accuracy: 0.6)
    }

    func testAFilmClosedWhileItIsOpenedAnewIsClosedOnTheServerToo() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 20)
        K6.spin(1)
        try px.standIn.fault("slow", ["delay": "1500", "path": "/library/metadata/100000"])
        try networkChanged()
        XCTAssertNotEqual(model.status, .ready)
        closed(model)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
        XCTAssertGreaterThan(try place("100000"), 19)
    }

    func testAFilmPausedWhileItOpensIsToldOnceItIsMoved() throws {
        px = try PXPlay(long: true)
        let model = px.player()
        PlexPlayer.play([playable("100000")], from: .beginning, server: px.server.id, in: model)
        model.pause()
        K6.spin(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        model.seek(to: 30)
        K6.spin(2)
        closed(model)
        XCTAssertEqual(try place("100000"), 30, accuracy: 0.6)
        XCTAssertEqual(try px.reports("100000").filter { $0.query["state"] == "playing" }.count, 0)
    }

    /// The Wi-Fi is away for three seconds, as macOS tells it: once when it goes, once when it is back.
    func testANetworkThatIsAwayForAMomentEndsNoFilm() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(3)
        let stood = model.currentTime
        try px.standIn.fault("gone")
        try networkChanged()
        K6.spin(3)
        XCTAssertNil(PXSeam.failure(model))
        try px.standIn.faultsOff()
        try networkChanged()
        K6.spin(20) { model.isPlaying && model.currentTime > stood + 0.5 }
        XCTAssertTrue(model.isPlaying && model.currentTime > stood, "\(model.status) \(model.currentTime) from \(stood)")
        XCTAssertLessThan(model.currentTime, stood + 6)
        XCTAssertEqual(try px.standIn.counts().sessions, 1)
    }

    // MARK: Resume, before the server knows

    func testResumeKnowsThePlaceTheServerCouldNotBeTold() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        try px.standIn.fault("status", ["code": "503", "path": "/:/timeline"])
        model.seek(to: 25)
        K6.spin(2)
        model.close()
        K6.spin(1)
        try px.standIn.faultsOff()
        XCTAssertLessThan(try place("100000"), 10)
        px.play(["100000"], in: model)
        XCTAssertGreaterThan(model.currentTime, 24)
    }

    func testResumeRightAfterClosingIsWhereItWasClosedWhenTheServerIsSlow() throws {
        px = try PXPlay(long: true, clock: 10)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(7)
        let stood = model.currentTime
        XCTAssertGreaterThan(stood, 5)
        try px.standIn.fault("slow", ["delay": "400", "path": "/:/timeline"])
        model.close()
        px.play(["100000"], in: model)
        XCTAssertGreaterThan(model.currentTime, stood - 1)
    }

    func testResumeIsTheServersPlaceWhenSomebodyWentOnElsewhereSince() throws {
        px = try PXPlay(long: true)
        px.outbox.put(server: px.server.id.raw, item: "100000", session: "earlier", state: "stopped", place: 12, length: 40, when: Date().addingTimeInterval(-100), ended: false, continuing: false)
        px.outbox.failed(try XCTUnwrap(px.outbox.next(server: px.server.id.raw)))
        try px.place("100000", 30)
        XCTAssertGreaterThan(px.play(["100000"]).currentTime, 29)
    }

    // MARK: A paused film, and something newer

    func testAPausedFilmLeavesThePlaceOfAnotherDeviceAlone() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        model.pause()
        K6.spin(2.5)   // (the server's times are whole seconds)
        try px.place("100000", 30)
        K6.spin(2)
        XCTAssertEqual(try place("100000"), 30, "the clock of the paused film takes it back")
        closed(model)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
        XCTAssertEqual(try place("100000"), 30, "closing takes it back")
    }

    func testAMarkSetWhileItStandsPausedStays() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        let reporter = px.reporter, item = PlexItemID("100000")!
        XCTAssertTrue(try isStarted("100000"))
        try PXPlay.finish { try await reporter.mark([item], watched: true, when: Date()) }
        K6.spin(1.5)
        XCTAssertEqual(try place("100000"), 0)
        XCTAssertFalse(try isStarted("100000"))
        try PXPlay.finish { try await reporter.mark([item], watched: false, when: Date()) }
        K6.spin(1.5)
        XCTAssertNil(try px.item("100000")["viewCount"])
        XCTAssertFalse(try isStarted("100000"))
        // It goes on: from now on it counts again.
        let before = try px.reports("100000").count
        model.play()
        K6.spin(2)
        XCTAssertGreaterThan(try px.reports("100000").count, before)
        XCTAssertTrue(try isStarted("100000"))
        closed(model)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    func testAMarkSetWhileItStandsPausedStaysWhenItIsClosed() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        let reporter = px.reporter
        try PXPlay.finish { try await reporter.mark([PlexItemID("100000")!], watched: true, when: Date()) }
        closed(model)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
        XCTAssertEqual(try px.item("100000")["viewCount"] as? Int, 1)
        XCTAssertFalse(try isStarted("100000"))
    }

    /// A report that is on its way when the mark is set reached the server after it, and the film was back in Continue Watching (once in ten full runs, Dec 28 2026).
    func testAReportOnItsWayDoesNotUndoAMark() throws {
        for watched in [true, false] {
            px = try PXPlay(long: true)
            let model = px.play(["100000"], from: .beginning)
            K6.spin(1)
            try px.standIn.fault("slow", ["delay": "700", "path": "/:/timeline"])
            let before = try px.reports("100000").count
            model.pause()
            K6.spin(5) { (try? px.reports("100000").count) ?? 0 > before }
            let reporter = px.reporter
            try PXPlay.finish { try await reporter.mark([PlexItemID("100000")!], watched: watched, when: Date()) }
            K6.spin(1.5)
            XCTAssertFalse(try isStarted("100000"), "watched \(watched)")
            XCTAssertEqual(try px.item("100000")["viewCount"] as? Int, watched ? 1 : nil)
            try px.standIn.faultsOff()
            closed(model)
            XCTAssertFalse(try isStarted("100000"), "after closing, watched \(watched)")
            px.end()
        }
    }

    // MARK: The next episode

    func testFourEpisodesAskOnceWhoIsThere() throws {
        px = try PXPlay(clock: 10)
        let model = px.player()
        PlexPlayer.play((0..<4).map { playable("400000\($0)", "Northline · S1 E\($0 + 1)", duration: 6) }, from: .beginning, server: px.server.id, in: model)
        K6.spin(60) { model.url == px.url("4000003") && model.isPlaying && model.currentTime > 0.5 }
        XCTAssertEqual(model.url, px.url("4000003"))
        XCTAssertLessThanOrEqual(try px.standIn.counts().kinds["identity"] ?? 0, 2)
        XCTAssertEqual(try px.standIn.counts().openSessions.count, 1)
    }

    func testAnotherServerThatIsSlowDoesNotOpenTheNextEpisodeTwice() throws {
        px = try PXPlay(long: true)
        let client = px.client
        px.provider.connect(PlexLink(server: PlexServerKey(raw: "00000000000000aa")!, client: Task { client as any PlexServing }, queries: px.queries, pictures: PlexSamplePictures(), reports: PXSlowReports()))
        let model = px.player()
        PlexPlayer.play([playable("4000040"), playable("4000041")], from: .beginning, server: px.server.id, in: model)
        K6.spin(15) { model.isPlaying && model.currentTime > 1 }
        K6.spin(4)
        let first = try px.standIn.counts().kinds["decision"] ?? 0
        // The network changes, the other server takes its time, and the next episode begins meanwhile.
        let provider = px.provider
        Task { await provider.networkChanged() }
        model.openNext()
        K6.spin(15) { model.url == px.url("4000041") && model.isPlaying && model.currentTime > 1 }
        var broken = 0
        K6.spin(5) { if model.status != .ready { broken += 1 }; return false }
        XCTAssertEqual(broken, 0)
        XCTAssertLessThanOrEqual((try px.standIn.counts().kinds["decision"] ?? 0) - first, 1)
    }

    func testNothingIsSaidToFollowWhenTheListStopsHere() throws {
        px = try PXPlay()
        let model = px.player()
        model.preferences.autoAdvance = false
        PlexPlayer.play([playable("4000000", "Northline · S1 E1", duration: 6), playable("4000001", "Northline · S1 E2", duration: 6)], from: .beginning, server: px.server.id, in: model)
        K6.spin(20) { model.reachedEnd }
        K6.spin(1.5)
        XCTAssertEqual(try stops("4000000").last?.query["continuing"], "0")
    }

    // MARK: The subtitle beside the film

    func testASubtitleBesideTheFilmChosenByHandComesBackAndHoldsInTheNextEpisode() throws {
        px = try PXPlay()
        let model = px.play(["4000009"], from: .beginning, title: "Northline · S1 E10 · Ten")
        K6.spin(10) { !model.externalSubtitles.isEmpty }
        let track = try XCTUnwrap(model.externalSubtitles.first)
        model.selectSubtitleTrack(nil)
        model.selectSubtitleTrack("ext:" + track.id)
        XCTAssertNotNil(model.activeExternalSubtitleID)
        model.close()
        K6.spin(0.5)
        px.play(["4000009"], from: .beginning, title: "Northline · S1 E10 · Ten", in: model)
        K6.spin(5) { model.activeExternalSubtitleID != nil }
        XCTAssertEqual(model.externalSubtitles.count, 1)
        XCTAssertNotNil(model.activeExternalSubtitleID, "gone the next time")
        model.close()
        px.play(["4000021"], from: .beginning, title: "Northline · S1 E22 · Twenty-Two", in: model)
        K6.spin(5) { model.activeExternalSubtitleID != nil }
        XCTAssertNotNil(model.activeExternalSubtitleID, "gone in the next episode")
        // And one that was switched off stays off.
        model.selectSubtitleTrack(nil)
        model.close()
        px.play(["4000009"], from: .beginning, title: "Northline · S1 E10 · Ten", in: model)
        K6.spin(5) { !model.externalSubtitles.isEmpty }
        K6.spin(1)
        model.selectSubtitleTrack(nil)
        model.close()
        px.play(["4000009"], from: .beginning, title: "Northline · S1 E10 · Ten", in: model)
        K6.spin(5) { !model.externalSubtitles.isEmpty }
        K6.spin(1)
        XCTAssertNil(model.activeExternalSubtitleID)
    }

    func testNoScratchFileIsLeftAtQuit() throws {
        px = try PXPlay()
        let model = px.play(["100009"])
        K6.spin(10) { !model.externalSubtitles.isEmpty }
        let file = try XCTUnwrap(model.externalSubtitles.first?.url)
        SourceItems.flush(within: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: What could not be told

    func testATitleTheServerHasTroubleWithHoldsUpNoOther() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("gone")
        let reporter = px.reporter
        reporter.note(.ended, item: address("100001"), at: 40, of: 40, when: Date().addingTimeInterval(-3600))
        try PXPlay.finish { await reporter.sendWaiting() }
        try px.standIn.faultsOff()
        try px.standIn.fault("status", ["code": "503", "path": "/library/metadata/100001"])
        let model = px.play(["100000"], from: .beginning)
        K6.spin(2)
        XCTAssertGreaterThan(try px.reports("100000").count, 0, "the film that plays is never told")
        closed(model)
        XCTAssertEqual(try stops("100000").count, 1)
        XCTAssertEqual(px.outbox.all.map(\.item), ["100001"], "the other one is kept")
        try px.standIn.faultsOff()
        try PXPlay.finish { await reporter.sendWaiting() }
        XCTAssertEqual(px.outbox.all, [])
        XCTAssertEqual(try px.item("100001")["viewCount"] as? Int, 1)
    }

    func testWhatACrashLeavesIsClosedAndNotSaidToPlay() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("gone")
        let reporter = px.reporter
        reporter.note(.playing, item: address("100000"), at: 20, of: 40, when: Date())
        try PXPlay.finish { await reporter.sendWaiting() }
        try px.standIn.faultsOff()
        let next = PlexReporter(client: px.client, outbox: PlexOutbox(folder: px.folder))
        try PXPlay.finish { await next.sendWaiting() }
        XCTAssertEqual(try px.reports("100000").map { $0.query["state"] }, ["stopped"])
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
        XCTAssertEqual(try place("100000"), 20)
    }

    /// One is made when Reel starts, the pages have another.
    func testTwoReportersOverOneOutboxTellEverythingOnce() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("gone")
        let first = px.reporter, second = PlexReporter(client: px.client, outbox: px.outbox)
        for n in 0..<3 { first.note(.paused, item: address("\(100000 + n)"), at: 12, of: 40, when: Date()) }
        try PXPlay.finish { await first.sendWaiting() }
        try px.standIn.faultsOff()
        try px.standIn.fault("slow", ["delay": "150"])
        try PXPlay.finish { async let a: Void = first.sendWaiting(); async let b: Void = second.sendWaiting(); _ = await (a, b) }
        XCTAssertEqual(try px.reports().compactMap { $0.query["ratingKey"] }.sorted(), ["100000", "100001", "100002"])
    }

    func testAFilmSeenOnceMoreLeavesContinueWatching() throws {
        px = try PXPlay(realDurations: true)
        XCTAssertEqual(try px.item("100003")["viewCount"] as? Int, 1, "the stand-in's film that was watched long ago")
        let model = px.play(["100003"], from: .beginning)
        K6.spin(20) { model.reachedEnd }
        K6.spin(1.5)
        XCTAssertFalse(try isStarted("100003"))
    }

    // MARK: The card

    func testAfterReelHasGivenUpOnAServerThatStartsTheCardAsksThePersonToTryAgain() throws {
        px = try PXPlay(long: true)
        let model = px.player(), url = px.url("100000")
        _ = px.provider.offer([playable("100000", "The Harbor")], server: px.server.id, start: .resume)
        XCTAssertEqual("\(px.provider.answer(to: PlexError.starting(progress: nil), of: url, in: model))", "tryAgain")
        let card = try XCTUnwrap(px.provider.card(url), "Reel's own card shows the error's words, which say that Reel goes on trying")
        XCTAssertFalse(card.text.contains("by itself"), card.text)
        XCTAssertEqual(card.heading, "“The Harbor” cannot be played right now")
        XCTAssertEqual(card.button, "Try Again")
    }
}

/// A server that answers in its own time.
private actor PXSlowReports: PlexReporting {
    nonisolated func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
    func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {}
    func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
    func sendWaiting() async { try? await Task.sleep(for: .seconds(3)) }
    func waiting() async -> Int { 0 }
}
