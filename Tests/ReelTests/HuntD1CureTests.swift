import CFFmpeg
import XCTest
@testable import Reel

/// Cures from the check of lane D1: what is stored for a disc hangs on its fingerprint, so nothing but another disc may change that;
/// the queue of a resumed disc; how far the second subtitle reader of a disc goes; converting after a scene was chosen.
@MainActor
final class HuntD1CureTests: XCTestCase {
    private var scratch: URL!
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-cure-d1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        DiscGuard.helperExecutable = nil
        DiscSelection.clearAll()
    }
    override func tearDownWithError() throws {
        SubtitlePreread.passEnded = nil
        try? FileManager.default.removeItem(at: scratch)
    }

    private func disc(_ name: String, make: String? = nil) throws -> URL {
        let url = Self.root.appendingPathComponent("Fixtures/disc/\(name)")
        if !FileManager.default.fileExists(atPath: url.path), let make, FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ffmpeg") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [Self.root.appendingPathComponent("tools/make-disc-fixtures.py").path, "--only", make]
            try p.run(); p.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "disc fixture \(name) is missing")
        return url
    }

    /// A copy of a disc fixture that was opened once and has a place and a track choice.
    private func watched(_ name: String) throws -> (place: URL, model: PlayerModel) {
        let place = scratch.appendingPathComponent("DISC", isDirectory: true)
        try FileManager.default.copyItem(at: try disc(name), to: place)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.noteDiscOpened(place)
        model.preferences.savePosition(40, for: place, duration: 100)
        model.preferences.updateRememberedTracks(for: place) { $0.subtitleDelay = 3 }
        return (place, model)
    }

    private func until(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    func testFilesThatFinderOrAMediaManagerAddsToADiscFolderChangeNothing() throws {
        let (place, model) = try watched("dvd-basic")
        let code = try XCTUnwrap(BookmarkStore.key(for: place))
        for name in [".DS_Store", "._VIDEO_TS.IFO", "poster.jpg"] {
            try Data(count: 6148).write(to: place.appendingPathComponent("VIDEO_TS/\(name)"))
        }
        XCTAssertEqual(BookmarkStore.key(for: place), code, "the bookmarks and generated subtitles are still found")
        model.noteDiscOpened(place)
        XCTAssertEqual(model.preferences.savedPosition(for: place), 40)
        XCTAssertNotNil(model.preferences.rememberedTracks(for: place))
    }

    func testAPartOfADiscThatCannotBeReadIsNotAnotherDisc() throws {
        let (place, model) = try watched("bluray-basic")
        let lists = place.appendingPathComponent("BDMV/PLAYLIST").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lists)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lists) }
        XCTAssertNil(DiscFingerprint.of(place))
        model.noteDiscOpened(place)
        XCTAssertEqual(model.preferences.savedPosition(for: place), 40)
    }

    func testAPlaceSavedBefore104IsKeptOnTheFirstOpenAndAnotherDiscIsSeenAfterIt() throws {
        let (place, model) = try watched("dvd-basic")
        model.preferences.setDiscFingerprint("f:1234", for: try XCTUnwrap(DiscDetector.detect(place)).identity)   // 1.0.3 counted a .DS_Store that is gone now
        model.noteDiscOpened(place)
        XCTAssertEqual(model.preferences.savedPosition(for: place), 40)
        try FileManager.default.removeItem(at: place)
        try FileManager.default.copyItem(at: try disc("dvd-menu", make: "menu"), to: place)
        model.noteDiscOpened(place)
        XCTAssertNil(model.preferences.savedPosition(for: place))
    }

    func testADiscThatWentOnAtItsLastTitleKeepsTheQueueWhenAnotherTitleIsChosen() throws {
        let first = try disc("dvd-menu", make: "menu")
        let items = [first] + ["bands-sdr.mp4", "bands-hlg.mp4"].map { Self.root.appendingPathComponent("Fixtures/\($0)") }
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.queueNextEpisodes = false
        let model = PlayerModel(preferences: preferences)
        defer { model.shutdown() }
        model.noteDiscOpened(DiscSelection.url(first, choosing: 2))
        preferences.savePosition(6, for: DiscSelection.url(first, choosing: 2), duration: 100)
        model.open(items[0], playlist: .explicit(items), autoplay: false)
        XCTAssertTrue(until(30) { model.status == .ready })
        XCTAssertEqual(model.url?.fragment, "title=2")
        model.playDiscTitle(1)
        XCTAssertEqual(model.playlist.count, 3)
        XCTAssertEqual(model.playlist.current, model.url)
        XCTAssertEqual(Array(model.playlist.items.dropFirst()), Array(items.dropFirst()))
    }

    func testTheSecondSubtitleReaderOfADiscStopsWhereItWasAskedTo() throws {
        let url = DiscSelection.url(try disc("dvd-late-sub", make: "latesub"), choosing: 1)
        let stream = try XCTUnwrap(MediaProbe.probe(url).subtitleStreams.first?.index)
        nonisolated(unsafe) var reached: Double?
        SubtitlePreread.passEnded = { reached = $0 }
        XCTAssertEqual(SubtitlePreread.cues(url: url, stream: stream, from: 0, to: 23, settle: 4).count, 1, "the line at 22 s is found")
        XCTAssertEqual(try XCTUnwrap(reached), 27, accuracy: 1)
        // No line follows: the end of the title is 40 s away from its start.
        _ = SubtitlePreread.cues(url: url, stream: stream, from: 26, to: 28, settle: 4)
        XCTAssertEqual(try XCTUnwrap(reached, "it read to the end of the disc"), 32, accuracy: 1)
    }

    func testBookmarksOfAnImageMoveWithoutPushingOutAnotherVideos() throws {
        let image = try disc("dvd-basic.iso")
        let preferences = Preferences(defaults: MemoryDefaults())
        for i in 1..<BookmarkStore.videoLimit { preferences.bookmarkStore.save([Bookmark(time: 5, name: "\(i)")], key: "k\(i)") }
        preferences.bookmarkStore.save([Bookmark(time: 5, name: "kept")], key: BookmarkStore.key(forFileCode: try XCTUnwrap(GeneratedSubtitleStore.contentKey(for: image))))
        let model = PlayerModel(preferences: preferences)
        defer { model.shutdown() }
        model.open(image, autoplay: false)
        XCTAssertTrue(until(30) { model.bookmarks.map(\.name) == ["kept"] })
        XCTAssertEqual(preferences.bookmarkStore.videoCount, BookmarkStore.videoLimit)
        XCTAssertEqual(preferences.bookmarkStore.load(key: "k1").count, 1)
    }

    func testAConversionAfterASceneWasChosenHoldsTheWholeTitle() throws {
        let url = DiscSelection.url(try disc("dvd-basic"), choosing: 1, part: 2)
        var request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("film.mkv"), preset: .keepQuality)
        request.container = .matroska
        let info = try MediaProbe.probe(url)
        let result = try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run()
        let copy = try Demuxer(url: result.url)
        let video = try XCTUnwrap(copy.info.primaryVideo?.index)
        var times: [Double] = []
        while case .packet(let packet) = copy.readPacket() {
            if packet.streamIndex == video, let t = FFmpeg.seconds(packet.pts, copy.timeBase(video)) { times.append(t) }
        }
        XCTAssertLessThan(try XCTUnwrap(times.min()), 0.5, "the part before the scene is missing")
        XCTAssertGreaterThan(times.count, 340)
    }

    func testAJumpBackAfterTheEndOfATitleWithoutAnEndCommandLandsWhereAsked() throws {
        let demuxer = try Demuxer(url: DiscSelection.url(try disc("dvd-late-sub", make: "latesub"), choosing: 1))
        let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        while case .packet = demuxer.readPacket() {}
        try demuxer.seek(to: 30)
        var first: Double?
        while first == nil, case .packet(let packet) = demuxer.readPacket() {
            if packet.streamIndex == video { first = FFmpeg.seconds(packet.pts, demuxer.timeBase(video)) }
        }
        XCTAssertEqual(try XCTUnwrap(first), 30, accuracy: 1.5, "the reading began at the start of the film")
    }

    /// The same place again after the title has ended again: the last scene (title 1), or a title of one scene from its beginning (title 2, as Loop does).
    func testTheSamePlaceCanBePlayedAgainEachTimeTheTitleHasEnded() throws {
        for (title, place) in [(1, 5.0), (2, 0.0)] {
            let demuxer = try Demuxer(url: DiscSelection.url(try disc("dvd-menu", make: "menu"), choosing: title))
            let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
            while case .packet = demuxer.readPacket() {}
            for round in 1...3 {
                try demuxer.seek(to: place)
                var times: [Double] = []
                while case .packet(let packet) = demuxer.readPacket() {
                    if packet.streamIndex == video, let t = FFmpeg.seconds(packet.pts, demuxer.timeBase(video)) { times.append(t) }
                }
                XCTAssertEqual(times.first ?? -1, place, accuracy: 0.5, "title \(title), time \(round): nothing plays")
                XCTAssertGreaterThan(times.count, 30, "title \(title), time \(round)")
            }
        }
    }

    func testTheSubtitleLookAheadOfADiscWaitsForTheClockWhenNoLineFollows() async throws {
        let url = DiscSelection.url(try disc("dvd-late-sub", make: "latesub"), choosing: 1)
        let stream = try XCTUnwrap(MediaProbe.probe(url).subtitleStreams.first?.index)
        let playhead = PlayheadBox(), track = SubtitleTrack()
        playhead.set(26)
        nonisolated(unsafe) var ended = false
        let reader = Task.detached { await SubtitleLookahead.run(url: url, stream: stream, from: 26, lead: 1, playhead: playhead, into: track); ended = true }
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(ended, "it read to the end of the disc, 14 s past the clock")
        reader.cancel()
        await reader.value
        XCTAssertTrue(ended)
    }
}
