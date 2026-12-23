import XCTest
@testable import Reel

/// The second subtitle track: where it is drawn (never over anything else), which tracks may be second, both engines' sources, delay, memory.
final class SecondSubtitleLayoutTests: XCTestCase {
    private let container = CGSize(width: 1280, height: 720)

    private func place(_ position: SecondSubtitleSettings.Position = .top, container: CGSize? = nil, trailing: CGFloat = 0, abovePanel: Bool = false,
                       statistics: CGRect? = nil, sleep: Bool = false, mainBottomPadding: CGFloat = 60) -> (SecondSubtitleLayout.Placement, mainTop: CGFloat, font: CGFloat) {
        let size = container ?? self.container
        let video = CGRect(origin: .zero, size: size)
        let mainFont = max(13, video.height * 0.045)
        let font = SecondSubtitleLayout.fontSize(videoHeight: video.height, scale: 0.85)
        let mainTop = BottomAnchoredLayout.top(viewHeight: size.height, bottomPadding: mainBottomPadding, height: SubtitleLayout.textBlockHeight(fontSize: mainFont, lines: 2))
        let p = SecondSubtitleLayout.placement(position: position, container: size, videoRect: video, secondFontSize: font, mainTop: mainTop, trailingInset: trailing,
                                               abovePanel: abovePanel, statistics: statistics, sleepOffer: sleep)
        return (p, mainTop, font)
    }

    func testDefaultIsTheTopOfThePicture() {
        let (p, _, _) = place()
        XCTAssertEqual(p.mode, .top)
        XCTAssertGreaterThanOrEqual(p.topPadding, SecondSubtitleLayout.topMinimum)
        XCTAssertEqual(p.leadingInset, 0)
    }

    func testAboveMainStacksInsteadOfGoingToTheTop() {
        let (p, _, font) = place(.aboveMain)
        XCTAssertEqual(p.mode, .aboveMain)
        XCTAssertEqual(p.extraHeight, SubtitleLayout.textBlockHeight(fontSize: font, lines: 2) + SecondSubtitleLayout.gap)
    }

    func testTheStatisticsPanelPushesTheTopTextToItsRight() {
        let stats = CGRect(x: 16, y: 40, width: 300, height: 380)
        let (p, _, _) = place(statistics: stats)
        XCTAssertEqual(p.mode, .top)
        XCTAssertGreaterThanOrEqual(p.leadingInset, stats.maxX + SecondSubtitleLayout.gap)
    }

    func testTheSleepOfferAndANarrowWindowMoveItAboveTheMainTrack() {
        XCTAssertEqual(place(sleep: true).0.mode, .aboveMain)
        XCTAssertEqual(place(abovePanel: true).0.mode, .aboveMain)
        // A statistics panel that leaves under 240 pt beside it.
        XCTAssertEqual(place(container: CGSize(width: 520, height: 720), statistics: CGRect(x: 16, y: 40, width: 300, height: 300)).0.mode, .aboveMain)
        // A playlist panel taking the right side of a narrow window.
        XCTAssertEqual(place(container: CGSize(width: 560, height: 720), trailing: 342).0.mode, .aboveMain)
    }

    func testAWindowTooSmallForItHidesInsteadOfOverlapping() {
        XCTAssertEqual(place(container: CGSize(width: 480, height: 150)).0.mode, .hidden)
    }

    /// Whatever the window, the panels and the main track: a top band never lands on any of them, and a stacked block always fits above the main block.
    func testNothingEverOverlapsAcrossWindowSizesAndStates() {
        var checked = 0
        for width in stride(from: CGFloat(320), through: 1920, by: 160) {
            for height in stride(from: CGFloat(180), through: 1080, by: 90) {
                for statsWide in [CGFloat(0), 280, 340] {
                    for trailing in [CGFloat(0), 342] {
                        for sleep in [false, true] {
                            let size = CGSize(width: width, height: height)
                            let stats = statsWide > 0 ? CGRect(x: 16, y: 40, width: statsWide, height: min(height * 0.8, 420)) : nil
                            let (p, mainTop, font) = place(container: size, trailing: trailing, statistics: stats, sleep: sleep)
                            checked += 1
                            switch p.mode {
                            case .top:
                                let band = SecondSubtitleLayout.topBand(p, container: size, videoWidth: width, fontSize: font)
                                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(band), "\(size): band \(band) leaves the window")
                                XCTAssertLessThan(band.maxY, mainTop, "\(size): the top text reaches the main subtitle")
                                if let stats { XCTAssertFalse(band.intersects(stats), "\(size): the top text is on the statistics panel") }
                                XCTAssertLessThanOrEqual(band.maxX, width - trailing + 0.5, "\(size): the top text is under the playlist panel")
                                XCTAssertFalse(sleep, "the sleep offer is at the top")
                            case .aboveMain:
                                XCTAssertGreaterThanOrEqual(mainTop - p.extraHeight, 4 - 0.5, "\(size): the stacked block does not fit above the main one")
                            case .hidden:
                                break
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(checked, 500)
    }
}

@MainActor
final class SecondSubtitleModelTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func srt(_ name: String, _ lines: [(Double, Double, String)]) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        let body = lines.enumerated().map { "\($0.offset + 1)\n\(SubtitleExport.srtTime($0.element.0)) --> \(SubtitleExport.srtTime($0.element.1))\n\($0.element.2)\n" }.joined(separator: "\n")
        try body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private let english: [(Double, Double, String)] = [(0.5, 2, "Hello there"), (3, 4, "Second English line")]
    private let german: [(Double, Double, String)] = [(0.5, 2, "Hallo zusammen"), (3, 4, "Zweite deutsche Zeile")]

    /// A film with two embedded text tracks (English, German), opened in a window with its own in-memory settings.
    private func film(_ name: String = "second-film.mkv", prefs: Preferences? = nil, autoload: Bool = false) async throws -> (PlayerModel, URL, Preferences) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let en = try srt("second-en.srt", english), de = try srt("second-de.srt", german)
        let url = try Fixtures.make(name, ["-i", en.path, "-i", de.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt",
                                          "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", "title=English", "-metadata:s:s:1", "language=deu", "-metadata:s:s:1", "title=Deutsch"], seconds: 6)
        let p = prefs ?? Preferences(defaults: MemoryDefaults())
        p.autoLoadSubtitles = autoload
        let m = PlayerModel(preferences: p)
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        return (m, url, p)
    }

    func testAnEmbeddedTrackBecomesTheSecondTrackBesideAnExternalMainOne() async throws {
        let (m, _, _) = try await film()
        defer { m.shutdown() }
        let file = try srt("second-main.srt", [(0.5, 2, "Main track line")])
        m.loadSubtitleFile(file)
        await waitUntil { m.activeExternalSubtitleID != nil }
        let german = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.title.contains("Deutsch") || $0.language == "de" })
        m.selectSecondSubtitleTrack(german.id)
        await waitUntil { m.second.track != nil }
        m.refreshCues(at: 1)
        XCTAssertEqual(m.activeCues.compactMap(\.text), ["Main track line"])
        XCTAssertEqual(m.secondCues.compactMap(\.text), ["Hallo zusammen"])
        m.refreshCues(at: 3.5)
        XCTAssertEqual(m.secondCues.compactMap(\.text), ["Zweite deutsche Zeile"])
        XCTAssertEqual(m.activeCues.count, 0)
        m.selectSecondSubtitleTrack(nil)
        XCTAssertTrue(m.secondCues.isEmpty)
        XCTAssertNil(m.second.menuID)
    }

    /// The native engine lists its tracks as "l<position>"; the second track reads the matching stream itself and draws it with Reel's own overlay.
    func testNativeEngineSecondTrackIsReadFromTheStream() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let en = try srt("second-en.srt", english), de = try srt("second-de.srt", german)
        let url = try Fixtures.make("second-native.mp4", ["-i", en.path, "-i", de.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "mov_text",
                                                         "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=deu"], seconds: 6)
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        try reelSkipUnless(m.engineKind == .native, "this build opened the file in the extended engine")
        // AVFoundation lists every text track twice: the track and a synthesized "Forced" variant of it.
        XCTAssertEqual(m.embeddedSubtitleTracks.count, 4, "\(m.embeddedSubtitleTracks.map(\.title))")
        // The stream behind the picked option is found (Translate and Sync Subtitles need it on this engine too).
        let german = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.language == "de" && !$0.isForced })
        m.selectSubtitleTrack(german.id)
        XCTAssertEqual(m.selectedEmbeddedSubtitleStream?.language, "deu", "the German option maps to no stream")
        XCTAssertNil(m.translationSourceResult.reason, "Translate Subtitles is off on the native engine for a plain text track")
        m.selectSubtitleTrack(nil)
        let second = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.language == "de" && !$0.isForced })
        XCTAssertNil(m.secondSubtitleUnavailableReason(for: second.id))
        m.selectSecondSubtitleTrack(second.id)
        await waitUntil { m.second.track != nil }
        m.refreshCues(at: 1)
        XCTAssertEqual(m.secondCues.compactMap(\.text), ["Hallo zusammen"])
        // The synthesized forced variant has no stream of its own: it is refused plainly, not read wrongly.
        let forced = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.isForced })
        XCTAssertNotNil(m.secondSubtitleUnavailableReason(for: forced.id))
    }

    func testTwoEmbeddedTracksAtOnce() async throws {
        let (m, _, _) = try await film()
        defer { m.shutdown() }
        let english = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.language == "en" || $0.title.contains("English") })
        let german = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.language == "de" || $0.title.contains("Deutsch") })
        m.selectSubtitleTrack(english.id)
        m.selectSecondSubtitleTrack(german.id)
        await waitUntil { m.second.track != nil }
        // The main track of the extended engine is fed by the engine as it plays; the second is complete from the start.
        m.refreshCues(at: 3.5)
        XCTAssertEqual(m.secondCues.compactMap(\.text), ["Zweite deutsche Zeile"])
        XCTAssertNotNil(m.second.track)
    }

    func testTheMainTrackCannotAlsoBeSecondAndPickingItClearsTheSecond() async throws {
        let (m, _, _) = try await film()
        defer { m.shutdown() }
        let english = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.language == "en" || $0.title.contains("English") })
        let german = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.language == "de" || $0.title.contains("Deutsch") })
        m.selectSubtitleTrack(english.id)
        XCTAssertEqual(m.secondSubtitleUnavailableReason(for: english.id), SecondSubtitleReason.isMain)
        m.selectSecondSubtitleTrack(english.id)
        XCTAssertNil(m.second.menuID, "the main track was taken as the second")
        m.selectSecondSubtitleTrack(german.id)
        await waitUntil { m.second.track != nil }
        m.selectSubtitleTrack(german.id)
        m.refreshCues(at: 1)
        XCTAssertNil(m.second.menuID, "a track picked as the main one is dropped as the second")
        XCTAssertTrue(m.secondCues.isEmpty)
    }

    func testPictureTracksAreRefusedWithAReason() async throws {
        let (m, _, _) = try await film()
        defer { m.shutdown() }
        let track = SubtitleTrack()
        var cue = SubtitleCue(start: 0, end: 5, text: nil)
        let image = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        cue.bitmaps = [SubtitleCue.Bitmap(image: image, rect: CGRect(x: 0, y: 0, width: 4, height: 4))]
        track.add([cue])
        m.externalSubtitles.append(PlayerModel.ExternalSubtitle(id: "file:///pictures.sup", url: URL(string: "file:///pictures.sup")!, track: track))
        XCTAssertEqual(m.secondSubtitleUnavailableReason(for: "ext:file:///pictures.sup"), SecondSubtitleReason.pictures)
        m.selectSecondSubtitleTrack("ext:file:///pictures.sup")
        XCTAssertNil(m.second.menuID)
    }

    func testTheViewersDelayMovesTheSecondTrackToo() async throws {
        let (m, _, _) = try await film()
        defer { m.shutdown() }
        let file = try srt("second-delay.srt", [(1, 2, "Second one")])
        m.loadSubtitleFile(file, activate: false)
        await waitUntil { m.externalSubtitles.contains { $0.url == file } }
        m.selectSecondSubtitleTrack("ext:" + file.absoluteString)
        m.refreshCues(at: 1.5)
        XCTAssertEqual(m.secondCues.compactMap(\.text), ["Second one"])
        m.setSubtitleDelay(2)
        m.refreshCues(at: 1.5)
        XCTAssertTrue(m.secondCues.isEmpty, "the cue should now show from 3 s")
        m.refreshCues(at: 3.5)
        XCTAssertEqual(m.secondCues.compactMap(\.text), ["Second one"])
    }

    func testTheChoiceIsRememberedForTheVideoAndComesBack() async throws {
        let (m, url, prefs) = try await film("second-memory.mkv")
        let german = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.language == "de" || $0.title.contains("Deutsch") })
        m.selectSecondSubtitleTrack(german.id)
        await waitUntil { m.second.track != nil }
        XCTAssertEqual(prefs.rememberedTracks(for: url)?.secondSubtitle?.kind, .track)
        m.shutdown()

        let (again, _, _) = try await film("second-memory.mkv", prefs: prefs)
        defer { again.shutdown() }
        await waitUntil { again.second.track != nil }
        XCTAssertNotNil(again.second.menuID, "the second track did not come back")
        XCTAssertEqual(again.second.title, german.title)
        // Off is a choice too.
        again.selectSecondSubtitleTrack(nil)
        XCTAssertEqual(prefs.rememberedTracks(for: url)?.secondSubtitle?.kind, .off)
    }

    func testAFileAsTheSecondTrackIsRememberedAndReloaded() async throws {
        let (m, url, prefs) = try await film("second-file-memory.mkv")
        let file = try srt("second-file.srt", [(0.5, 2, "From a file")])
        m.loadSubtitleFile(file, activate: false)
        await waitUntil { m.externalSubtitles.contains { $0.url == file } }
        m.selectSecondSubtitleTrack("ext:" + file.absoluteString)
        XCTAssertEqual(prefs.rememberedTracks(for: url)?.secondSubtitle?.kind, .external)
        m.shutdown()
        let (again, _, _) = try await film("second-file-memory.mkv", prefs: prefs)
        defer { again.shutdown() }
        await waitUntil { again.second.track != nil }
        again.refreshCues(at: 1)
        XCTAssertEqual(again.secondCues.compactMap(\.text), ["From a file"])
    }

    func testTheSeriesCarriesTheSecondTrackToTheNextEpisode() async throws {
        let (first, _, prefs) = try await film("Second Show S01E01.mkv")
        let german = try XCTUnwrap(first.embeddedSubtitleTracks.first { $0.language == "de" || $0.title.contains("Deutsch") })
        first.selectSecondSubtitleTrack(german.id)
        await waitUntil { first.second.track != nil }
        first.shutdown()
        let (next, _, _) = try await film("Second Show S01E02.mkv", prefs: prefs)
        defer { next.shutdown() }
        await waitUntil { next.second.track != nil }
        XCTAssertNotNil(next.second.menuID, "the next episode did not take the second track")
        XCTAssertEqual(next.second.title, german.title)
    }

    func testSettingsKeepTheirOwnValues() {
        let defaults = MemoryDefaults()
        let a = SecondSubtitleSettings(defaults: defaults)
        XCTAssertEqual(a.position, .top); XCTAssertEqual(a.textColor, .yellow); XCTAssertEqual(a.scale, SecondSubtitleSettings.defaultScale); XCTAssertTrue(a.isDefault)
        a.position = .aboveMain; a.scale = 1.2; a.textColor = .cyan
        let b = SecondSubtitleSettings(defaults: defaults)
        XCTAssertEqual(b.position, .aboveMain); XCTAssertEqual(b.scale, 1.2); XCTAssertEqual(b.textColor, .cyan); XCTAssertFalse(b.isDefault)
        b.reset()
        XCTAssertTrue(b.isDefault)
        defaults.set(99.0, forKey: "secondSubtitleScale")
        XCTAssertEqual(SecondSubtitleSettings(defaults: defaults).scale, SecondSubtitleSettings.scaleRange.upperBound)
    }
}
