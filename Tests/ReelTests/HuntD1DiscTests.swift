import CFFmpeg
import XCTest
@testable import Reel

/// Lane D1: discs. Titles that end by calling their menu, converting titles of several clips, scenes, stored places of titles,
/// shifted disc subtitles. Every disc here is generated (tools/make-disc-fixtures.py); nothing ran against a real disc.
@MainActor
final class HuntD1DiscTests: XCTestCase {
    private var scratch: URL!
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-hunt-d1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        DiscGuard.helperExecutable = nil
        DiscSelection.clearAll()
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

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
    private func endDisc() throws -> URL { try disc("dvd-menu-end", make: "menuend") }

    @discardableResult
    private func until(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    private func player(_ given: Preferences? = nil) -> PlayerModel {
        let preferences = given ?? Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = true
        preferences.queueNextEpisodes = false
        preferences.autoAdvance = true
        return PlayerModel(preferences: preferences)
    }

    private func opened(_ url: URL, autoplay: Bool = false) throws -> PlayerModel {
        let model = player()
        model.open(url, autoplay: autoplay)
        let ready = until(30) { model.status == .ready }
        if !ready { model.shutdown() }
        try reelSkipUnless(ready, "the disc did not open")
        return model
    }

    // MARK: 1. Converting a title of several clips

    private func convert(_ url: URL, from: Double? = nil, to: Double? = nil) throws -> (ConvertResult, ConvertPlan, ConvertRequest, MediaInfo) {
        var request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(6)).mkv"), preset: .keepQuality)
        request.container = .matroska
        request.from = from; request.to = to
        let info = try MediaProbe.probe(url)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        return (try MediaConverter(request: request, info: info, plan: plan).run(), plan, request, info)
    }

    private func videoTimes(_ url: URL) throws -> [Double] {
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var times: [Double] = []
        while case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == video, let t = FFmpeg.seconds(packet.pts, demuxer.timeBase(video)) else { continue }
            times.append(t)
        }
        return times.sorted()
    }

    func testACopyOfATitleOfTwoClipsKeepsBothClipsAndAClipAcrossTheJoinIsWhole() throws {
        let url = try disc("bluray-basic")
        let (whole, _, _, _) = try convert(url)
        let times = try videoTimes(whole.url)
        XCTAssertGreaterThan((times.last ?? 0) - (times.first ?? 0), 11.5, "the second clip keeps its own times")
        XCTAssertGreaterThan(times.filter { $0 > 7 }.count, 90, "the pictures after the join are not squeezed into a moment")
        let (clip, _, _, _) = try convert(url, from: 7, to: 10)
        let cut = try videoTimes(clip.url)
        XCTAssertEqual((cut.last ?? 0) - (cut.first ?? 0), 3, accuracy: 1.2)
        XCTAssertGreaterThan(cut.count, 60)
    }

    func testTheSoundOfADiscTitleKeepsItsPlaceAtAClipJoin() throws {
        let demuxer = try Demuxer(url: try disc("bluray-basic"))
        var last: [Int: Double] = [:]
        var jumps: [String] = []
        while case .packet(let packet) = demuxer.readPacket() {
            let stream = packet.streamIndex
            guard demuxer.info.audioStreams.contains(where: { $0.index == stream }), let t = FFmpeg.seconds(packet.pts, demuxer.timeBase(stream)) else { continue }
            if let before = last[stream], abs(t - before) > 0.5 { jumps.append("\(before) -> \(t)") }
            last[stream] = t
        }
        XCTAssertEqual(jumps, [])
        XCTAssertEqual(last.count, 2)
    }

    func testTheCheckOfADiscCopyThatIsHalfAsLongAsTheTitleFails() throws {
        let url = try disc("bluray-basic")
        let (half, _, _, _) = try convert(url, from: 0, to: 6)
        var request = ConvertRequest(source: url, destination: half.url, preset: .keepQuality)
        request.container = .matroska
        let info = try MediaProbe.probe(url)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let written = try MediaProbe.probe(half.url).duration
        let length = ConvertVerify.verify(plan: plan, source: info, request: request, output: half.url, measuredSeconds: written).first { $0.name == "Length" }
        XCTAssertEqual(length?.passed, false, length?.detail ?? "no length check")
    }

    // MARK: 2. A title that ends by calling its menu

    /// Reads the title to its end on another thread, as a converter does; nil when it never ends.
    private func packetsToTheEnd(_ url: URL, again: Bool = false) -> [Int]? {
        final class Box: @unchecked Sendable { var counts: [Int] = [] }
        let box = Box(), token = IOInterruptToken(), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { done.signal() }
            guard let demuxer = try? Demuxer(url: url, interrupt: token) else { return }
            for pass in 0..<(again ? 2 : 1) {
                if pass == 1, (try? demuxer.seek(to: 2)) == nil { return }
                var count = 0
                while true {
                    let result = demuxer.readPacket()
                    if case .endOfStream = result { break }
                    guard case .packet = result else { return }
                    count += 1
                }
                box.counts.append(count)
            }
        }
        if done.wait(timeout: .now() + 20) == .timedOut { token.cancel(); _ = done.wait(timeout: .now() + 5); return nil }
        return box.counts
    }

    func testAReaderOfATitleThatCallsItsMenuReachesTheEnd() throws {
        let url = DiscSelection.url(try endDisc(), choosing: 1)
        let counts = try XCTUnwrap(packetsToTheEnd(url, again: true), "the reader never reached the end")
        XCTAssertEqual(counts.count, 2, "and after a jump back it reads and ends again (timeline previews)")
        XCTAssertGreaterThan(counts.first ?? 0, 100)
        XCTAssertGreaterThan(counts.last ?? 0, 50)
    }

    // MARK: 3. The window keeps its own stream

    func testATimelinePreviewDoesNotTakeOverTheWindowsDiscStream() throws {
        let model = try opened(try disc("dvd-basic"))
        defer { model.shutdown() }
        let playing = try XCTUnwrap(model.discStream)
        model.hoverTimeline(at: 6)
        XCTAssertTrue(until(20) { model.hoverThumbnail != nil }, "no preview")
        XCTAssertTrue(model.discStream === playing)
    }

    // MARK: 4. The end of a film keeps the queue

    private func queue() throws -> [URL] {
        let first = try endDisc()
        let others = ["bands-sdr.mp4", "bands-hlg.mp4"].map { Self.root.appendingPathComponent("Fixtures/\($0)") }
        try reelSkipUnless(others.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "video fixtures are missing")
        return [first] + others
    }

    private func openQueue(_ items: [URL]) throws -> PlayerModel {
        let model = player()
        model.open(items[0], playlist: .explicit(items), autoplay: false)
        let ready = until(30) { model.status == .ready }
        if !ready { model.shutdown() }
        try reelSkipUnless(ready, "the disc did not open")
        return model
    }

    func testAFilmThatCallsItsMenuAtTheEndGoesOnWithTheQueue() throws {
        let items = try queue()
        let model = try openQueue(items)
        defer { model.shutdown() }
        model.play()
        XCTAssertTrue(until(30) { model.url != items[0] }, "the title never ended: \(model.currentTime)")
        XCTAssertEqual(model.url, items[1])
        XCTAssertEqual(model.playlist.count, 3)
    }

    func testStopAfterCurrentHoldsAtTheEndOfSuchAFilm() throws {
        let items = try queue()
        let model = try openQueue(items)
        defer { model.shutdown() }
        model.toggleStopAfterCurrent()
        model.play()
        XCTAssertTrue(until(30) { model.reachedEnd || model.url != items[0] }, "no end: \(model.currentTime)")
        until(1.5) { model.url != items[0] }
        XCTAssertEqual(model.url, items[0])
        XCTAssertTrue(model.reachedEnd)
        XCTAssertEqual(model.playlist.count, 3)
        // Play again: the title starts over, and ends again.
        model.play()
        XCTAssertTrue(until(10) { model.isPlaying && model.currentTime < 3 })
        XCTAssertTrue(until(30) { model.url == items[1] }, "no second end: \(model.currentTime)")
    }

    func testAloneTheFilmGoesBackToItsMenuAndAnotherTitleKeepsTheQueue() throws {
        let alone = try opened(try endDisc(), autoplay: true)
        defer { alone.shutdown() }
        XCTAssertTrue(until(30) { alone.url?.fragment == "menu=title" }, "\(String(describing: alone.url)) \(alone.currentTime)")

        let items = try queue()
        let model = try openQueue(items)
        defer { model.shutdown() }
        model.playDiscTitle(2)
        XCTAssertTrue(until(30) { model.status == .ready && model.url?.fragment == "title=2" })
        XCTAssertEqual(model.playlist.count, 3)
        XCTAssertEqual(model.playlist.current, model.url)
        model.showDiscMenu(.title)
        XCTAssertTrue(until(30) { model.url?.fragment == "menu=title" })
        XCTAssertEqual(model.playlist.count, 3)
        XCTAssertEqual(Array(model.playlist.items.dropFirst()), Array(items.dropFirst()))
    }

    /// The viewer asks for a station or playlist; before it answers the film ends and the disc goes to its menu by itself. What was asked for still opens.
    func testTheDiscGoingToItsMenuDoesNotDropWhatTheViewerAskedFor() throws {
        let model = try opened(try endDisc(), autoplay: true)
        defer { model.shutdown() }
        let ticket = model.newOpenRequest()
        XCTAssertTrue(until(30) { model.url?.fragment == "menu=title" }, "\(String(describing: model.url)) \(model.currentTime)")
        XCTAssertTrue(model.claimOpenRequest(ticket))
    }

    // MARK: 6. A scene chosen on the disc

    func testAChapterNamedInTheAddressIsWherePlayingStarts() throws {
        let model = try opened(DiscSelection.url(try disc("dvd-basic"), choosing: 1, part: 2))
        defer { model.shutdown() }
        let marks = try XCTUnwrap(model.info?.chapters)
        XCTAssertEqual(marks.count, 3)
        XCTAssertEqual(model.currentTime, marks[1].start, accuracy: 0.5)
        model.play()
        until(1.5) { false }
        XCTAssertGreaterThan(model.currentTime, marks[1].start - 1)
        XCTAssertNil(player().discPartStart, "nothing open, nothing to start at")
    }

    // MARK: 9. Titles do not share what is stored

    func testEachTitleOfADiscHasItsOwnCodeAndADiscFolderHasOne() throws {
        let image = try disc("dvd-menu.iso", make: "menu")
        let one = try XCTUnwrap(BookmarkStore.key(for: DiscSelection.url(image, choosing: 1)))
        let two = try XCTUnwrap(BookmarkStore.key(for: DiscSelection.url(image, choosing: 2)))
        XCTAssertNotEqual(one, two)
        let folder = try disc("dvd-menu", make: "menu")
        XCTAssertNotNil(BookmarkStore.key(for: folder))
        XCTAssertNotNil(GeneratedSubtitleStore.key(for: DiscSelection.url(folder, choosing: 2)))
        // Once the disc was opened, its main title is one, however it is named.
        _ = try DiscRouter.openStream(for: folder, interrupt: IOInterruptToken())
        XCTAssertEqual(BookmarkStore.key(for: folder), BookmarkStore.key(for: DiscSelection.url(folder, choosing: 1)))
        XCTAssertEqual(BookmarkStore.key(for: folder), BookmarkStore.key(for: DiscSelection.url(folder, choosing: nil, explicitMain: true)))
    }

    func testWhatWasStoredForAnImageGoesToItsMainTitle() throws {
        let image = try disc("dvd-basic.iso")
        let preferences = Preferences(defaults: MemoryDefaults())
        let old = BookmarkStore.key(forFileCode: try XCTUnwrap(GeneratedSubtitleStore.contentKey(for: image)))
        preferences.bookmarkStore.save([Bookmark(time: 5, name: "kept")], key: old)
        let model = player(preferences)
        defer { model.shutdown() }
        model.open(image, autoplay: false)
        XCTAssertTrue(until(30) { model.bookmarks.map(\.name) == ["kept"] }, "\(model.bookmarks)")
        let store = GeneratedSubtitleStore(directory: scratch.appendingPathComponent("subs"))
        let oldCode = try XCTUnwrap(GeneratedSubtitleStore.contentKey(for: image))
        try store.save([GeneratedCue(start: 1, end: 2, text: "old")], language: "en", key: oldCode)
        DiscTitleKeys.moveOldSubtitles(of: image, in: store)
        let new = try XCTUnwrap(GeneratedSubtitleStore.key(for: image))
        XCTAssertEqual(store.load(key: new)?.cues.map(\.text), ["old"])
        XCTAssertNil(store.load(key: oldCode))
        let translation = TranslatedSubtitleKeys.key(fileKey: oldCode, sourceFingerprint: "abc", target: "de")
        try store.saveText("WEBVTT\n", key: translation)
        DiscTitleKeys.moveOldTranslations(of: image, in: store)
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: new)), [TranslatedSubtitleKeys.key(fileKey: new, sourceFingerprint: "abc", target: "de")])
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: oldCode)), [])
    }

    // MARK: 10. Shifted subtitles of a disc

    func testADiscsSubtitlesCanComeEarlierAndARunningOneIsThereAfterAJump() throws {
        let url = DiscSelection.url(try disc("dvd-late-sub", make: "latesub"), choosing: 1)
        let model = try opened(url)
        defer { model.shutdown() }
        let track = try XCTUnwrap(model.embeddedSubtitleTracks.first)
        model.setSubtitleTrack(track.id, announce: false)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        until(1.5) { false }
        model.setSubtitleDelay(-15)
        XCTAssertTrue(until(15) { !(engine.embeddedSubtitles?.cues(at: 23) ?? []).isEmpty }, "the line 15 s ahead was not read")
        model.setSubtitleDelay(0)
        model.seek(to: 30)
        XCTAssertTrue(until(15) { !(engine.embeddedSubtitles?.cues(at: 30) ?? []).isEmpty }, "the line that is running is missing")
    }

    func testOnlyADiscInADriveHasItsSubtitlesLimited() {
        XCTAssertTrue(DiscSource.isDrive(origin: .volume, fileSystem: "udf"))
        XCTAssertTrue(DiscSource.isDrive(origin: .volume, fileSystem: "cd9660"))
        XCTAssertFalse(DiscSource.isDrive(origin: .volume, fileSystem: "apfs"))
        XCTAssertFalse(DiscSource.isDrive(origin: .image, fileSystem: nil))
        XCTAssertFalse(DiscSource.isDrive(origin: .folder, fileSystem: nil))
    }

    // MARK: 11. Another disc under the same name

    func testAnotherDiscUnderTheSamePathDoesNotStartAtTheFirstOnesPlace() throws {
        let place = scratch.appendingPathComponent("DVD_VIDEO", isDirectory: true)
        try FileManager.default.copyItem(at: try disc("dvd-basic"), to: place)
        let model = player()
        model.noteDiscOpened(place)
        model.preferences.savePosition(40, for: place, duration: 100)
        model.preferences.savePosition(20, for: DiscSelection.url(place, choosing: 2), duration: 100)
        model.preferences.updateRememberedTracks(for: place) { $0.subtitleDelay = 3 }
        let elsewhere = scratch.appendingPathComponent("other.mp4")
        model.preferences.savePosition(30, for: elsewhere, duration: 100)
        model.noteDiscOpened(place)
        XCTAssertEqual(model.preferences.savedPosition(for: place), 40, "the same disc keeps its place")
        try FileManager.default.removeItem(at: place)
        try FileManager.default.copyItem(at: try disc("dvd-menu", make: "menu"), to: place)
        model.noteDiscOpened(place)
        XCTAssertNil(model.preferences.savedPosition(for: place))
        XCTAssertNil(model.preferences.savedPosition(for: DiscSelection.url(place, choosing: 2)))
        XCTAssertNil(model.preferences.rememberedTracks(for: place))
        XCTAssertEqual(model.preferences.savedPosition(for: elsewhere), 30)
    }
}
