import XCTest
@testable import Reel

/// Lane PX-PLAY: from a title to a playing film, against the stand-in server.
@MainActor
final class PlexPlayTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    func testTheFilesOfTheServerGoTheWayTheyGoFromDisk() throws {
        px = try PXPlay()
        // 100000 MKV, 100001 MP4, 100002 HDR10 in MKV, 100004 Dolby Vision.
        for (number, file) in [("100000", "pattern-h264-aac.mkv"), ("100001", "pattern-h264-aac.mp4"), ("100002", "hdr10-pq.mkv"), ("100004", "dv-p81-rpu.mkv")] {
            let disk = px.player()
            disk.open(try PXSeam.fixture(file))
            K6.spin(20) { disk.status == .ready }
            let model = px.play([number], from: .beginning)
            XCTAssertNil(PXSeam.failure(model), file)
            XCTAssertEqual(model.engineKind, disk.engineKind, file)
            XCTAssertEqual(model.info?.primaryVideo?.codecName, disk.info?.primaryVideo?.codecName, file)
            disk.close()
            model.close()
        }
        XCTAssertEqual(try px.standIn.counts().conversions, 0)
    }

    func testTheServerIsAskedBeforeTheFileAndTheTitleIsNeverANumber() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], title: "The Harbor")
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        XCTAssertEqual(model.title, "The Harbor")
        let seen = try px.standIn.requests(last: 500)
        let decision = try XCTUnwrap(seen.firstIndex { $0.path == "/video/:/transcode/universal/decision" })
        let file = try XCTUnwrap(seen.firstIndex { $0.path.hasPrefix("/library/parts/") })
        XCTAssertLessThan(decision, file)
        XCTAssertEqual(seen[decision].query["directPlay"], "1")
        XCTAssertEqual(seen[decision].query["hasMDE"], "1")
        XCTAssertEqual(seen[decision].query["mediaIndex"], "0")
        XCTAssertEqual(seen[decision].query["partIndex"], "0")
        XCTAssertEqual(seen[decision].query["location"], "lan")
        XCTAssertEqual(seen[decision].query["directStream"], "0")
        let rows = model.sourceRows.map { "\($0.0): \($0.1)" }
        XCTAssertEqual(rows.first, "Xelp: Original file · not converted")
        XCTAssertTrue(rows.last?.hasPrefix("Reached: At home · not encrypted · needs ") == true, "\(rows)")
    }

    func testItGoesOnAtTheServersPlaceOfAMomentAgoAndBeginsAtTheBeginningWhenAsked() throws {
        px = try PXPlay(long: true)
        try px.place("100000", 22)
        var model = px.play(["100000"])
        XCTAssertTrue(model.currentTime >= 22 && model.currentTime < 30, "\(model.currentTime) \(model.status)")
        model.close()
        try px.place("100000", 9)
        model = px.play(["100000"])
        XCTAssertTrue(model.currentTime >= 9 && model.currentTime < 18, "\(model.currentTime)")
        model.close()
        try px.place("100000", 22)
        model = px.play(["100000"], from: .beginning)
        XCTAssertTrue(model.currentTime < 8, "\(model.currentTime)")
    }

    func testAnEveningOfEpisodes() throws {
        px = try PXPlay()
        let model = px.player()
        PlexPlayer.play([PlexPlayable(item: PlexItemID("4000000")!, title: "Northline · S1 E1 · One", duration: 6), PlexPlayable(item: PlexItemID("4000001")!, title: "Northline · S1 E2 · Two", duration: 6)],
                        from: .beginning, server: px.server.id, in: model)
        K6.spin(30) { model.url == px.url("4000001") && model.isPlaying && model.currentTime > 0.3 }
        XCTAssertEqual(model.url, px.url("4000001"), "\(model.status)")
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.title, "Northline · S1 E2 · Two")
        K6.spin(1)
        XCTAssertEqual(try px.requests("/video/:/transcode/universal/decision").count, 2)
        let stopped = try px.reports("4000000").filter { $0.query["state"] == "stopped" }
        XCTAssertEqual(stopped.first?.query["continuing"], "1")
        // One session for each, and the first one is closed.
        let sessions = Set(try px.reports().compactMap { $0.query["ratingKey"].map { [$0] } }.flatMap { $0 })
        XCTAssertEqual(sessions, ["4000000", "4000001"])
        XCTAssertEqual(try px.standIn.counts().openSessions.count, 1)
    }

    func testTheShowIsTheSameForItsEpisodesAndTheSelectionOfTheServerIsRead() throws {
        px = try PXPlay()
        let one = PlexProvider.seriesKey(server: px.server.id, title: "Northline · S1 E1 · One")
        XCTAssertNotNil(one)
        XCTAssertEqual(one, PlexProvider.seriesKey(server: px.server.id, title: "Northline · S3 E12"))
        XCTAssertNotEqual(one, PlexProvider.seriesKey(server: px.server.id, title: "Southline · S1 E1 · One"))
        XCTAssertNil(PlexProvider.seriesKey(server: px.server.id, title: "The Harbor"))
        let model = px.play(["100009"])
        let tracks = try XCTUnwrap(px.provider.serverTracks(px.url("100009")), "\(model.status)")
        XCTAssertEqual(tracks.subtitleLanguage, "deu")
        XCTAssertEqual(tracks.audioLanguage, "eng")
        XCTAssertFalse(tracks.subtitlesOff)
    }

    func testALanguageChosenInOneEpisodeHoldsInAnother() throws {
        px = try PXPlay()
        // 4000005 and 4000013 have two sounds; both belong to the first show.
        let model = px.play(["4000005"], from: .beginning, title: "Northline · S1 E6 · Six")
        K6.spin(10) { model.audioTracks.count == 2 && model.selectedAudioTrackID != nil }
        XCTAssertEqual(model.audioTracks.count, 2, "\(model.status)")
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.first?.id)
        let second = try XCTUnwrap(model.audioTracks.last)
        model.selectAudioTrack(second.id)
        model.close()
        px.play(["4000013"], from: .beginning, title: "Northline · S2 E4 · Fourteen", in: model)
        K6.spin(10) { model.selectedAudioTrackID == model.audioTracks.last?.id && model.audioTracks.count == 2 }
        XCTAssertEqual(model.url, px.url("4000013"))
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.last?.id, "\(model.audioTracks.map(\.title))")
    }

    func testThePictureWhileItOpensIsTheFilmsWideOne() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"])
        K6.spin(5) { model.sourceCurtain != nil }
        XCTAssertNotNil(model.sourceCurtain)
        XCTAssertNotNil(try PXPlay.finish { [provider = px.provider, url = px.url("100000")] in await provider.artwork(url) })
    }

    func testTheSubtitleBesideTheFilmIsBroughtAndShownWhenTheServerHasItSelected() throws {
        px = try PXPlay()
        let model = px.play(["100009"])
        K6.spin(10) { model.activeExternalSubtitleID != nil }
        XCTAssertEqual(model.externalSubtitles.count, 1, "\(model.status)")
        XCTAssertNotNil(model.activeExternalSubtitleID)
        XCTAssertEqual(try px.requests("/library/streams/1000090090.srt").count, 1)
        let file = try XCTUnwrap(model.externalSubtitles.first?.url)
        model.close()
        K6.spin(0.5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the scratch file stays")
    }

    func testARefusalIsSaidInTheServersWordsAndNothingIsOpened() throws {
        px = try PXPlay()
        try px.standIn.fault("decision", ["code": "3000"])
        let model = px.play(["100000"])
        XCTAssertEqual(PXSeam.failure(model), "Stand-in: this file cannot be played directly")
        XCTAssertTrue(try px.standIn.requests(last: 500).allSatisfy { !$0.path.hasPrefix("/library/parts/") })
        model.close()
        try px.standIn.faultsOff()
        try px.standIn.fault("decision", ["code": "convert"])
        let other = px.play(["100000"])
        XCTAssertNotNil(PXSeam.failure(other))
        XCTAssertEqual(try px.standIn.counts().conversions, 0)
    }

    func testAFilmInTwoFilesGoesOnInTheSecondOne() throws {
        px = try PXPlay(long: true)
        let invented = (try px.item("100050")["duration"] as! Double) / 1000
        try px.place("100050", invented / 2 + 15)
        let model = px.player()
        PlexPlayer.play([PlexPlayable(item: PlexItemID("100050")!, title: "Two Reels", duration: invented)], from: .resume, server: px.server.id, in: model)
        K6.spin(30) { model.url == px.url("100050", part: 1) && model.isPlaying && model.currentTime > 15.2 }
        XCTAssertEqual(model.url, px.url("100050", part: 1), "\(model.status)")
        XCTAssertEqual(model.playlist.items.count, 2)
        XCTAssertGreaterThan(model.currentTime, 15)
        XCTAssertEqual(model.title, "Two Reels")
        // The first file was only passed: the server's place was not overwritten with nothing.
        K6.spin(1.5)
        let places = try px.reports("100050").compactMap { $0.query["time"].flatMap(Double.init) }
        XCTAssertTrue(places.allSatisfy { $0 > (invented / 2) * 1000 }, "\(places)")
    }

    func testTheBenchMeasuresPlayToTheFirstFrameAndCountsNoConversion() throws {
        px = try PXPlay()
        let server = px.standIn.server
        let results = try PXPlay.finish(60) { await PlexBench.measurePlay(server) }
        let first = try XCTUnwrap(results["A5"])
        XCTAssertLessThan(first.value, 5_000)
        XCTAssertEqual(results["F1"]?.value, 0)
    }

    func testTheServersMarkersAreChaptersOfTheFilm() throws {
        px = try PXPlay()
        let marked = try XCTUnwrap((4000000..<4000030).map(String.init).first { try px.standIn.get("/library/metadata/\($0)?includeMarkers=1").items.first?["Marker"] != nil })
        let model = px.play([marked], from: .beginning)
        // The stand-in's episodes are far longer than its files: asked with the server's length, as for a file that long.
        let length = (try px.item(marked)["duration"] as! Double) / 1000
        let chapters = px.provider.chapters(px.url(marked), fromFile: [], duration: length)
        XCTAssertTrue(chapters.contains { $0.title == "Intro" || $0.title == "Credits" }, "\(marked) \(model.status) \(chapters)")
    }

    func testTheReportPlaysOneInventedFilmAndPrintsTheRows() throws {
        px = try PXPlay()
        let server = px.standIn.server
        let made = try PXPlay.finish(45) { await PlexReport.run(server) }
        XCTAssertTrue(made.played, "\(made.lines)")
        XCTAssertTrue(made.lines.contains("Xelp: Original file · not converted"), "\(made.lines)")
        XCTAssertTrue(made.lines.contains { $0.hasPrefix("Decoder: ") }, "\(made.lines)")
        XCTAssertFalse(made.lines.joined().contains("STAND-IN-TOKEN"))
    }
}
