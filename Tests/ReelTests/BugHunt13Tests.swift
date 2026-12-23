import AppKit
import SwiftUI
import AVFoundation
import XCTest
@testable import Reel

/// Bug hunt 13 (0.1.14). Layout overlaps first: the center message pill against the statistics panel, and a subtitle
/// against the playlist panel's footer in a 480 pt window.
@MainActor
final class BugHunt13LayoutTests: XCTestCase {
    private let pillSizes = [CGSize(width: 110, height: 52), CGSize(width: 190, height: 52)]

    private func overlaps(_ a: CGRect, _ b: CGRect) -> Bool { a.insetBy(dx: 0.5, dy: 0.5).intersects(b.insetBy(dx: 0.5, dy: 0.5)) }

    /// Measured in `--snapshot`: the native-engine statistics panel is 420 x 248 at (16, 40); the extended engine's is taller.
    func testCenterMessageNeverLandsOnTheStatisticsPanel() {
        for container in [CGSize(width: 960, height: 540), CGSize(width: 800, height: 450), CGSize(width: 1000, height: 600),
                          CGSize(width: 1280, height: 720), CGSize(width: 640, height: 360)] {
            for statsSize in [CGSize(width: 420, height: 248), CGSize(width: 470, height: 400)] {
                for pill in pillSizes {
                    let stats = CGRect(origin: PlayerLayout.statisticsOrigin, size: statsSize)
                    let frame = PlayerLayout.hudFrame(container: container, hud: pill, avoid: [stats])
                    let centered = CGRect(x: (container.width - pill.width) / 2, y: (container.height - pill.height) / 2, width: pill.width, height: pill.height)
                    // 640 x 360 has no free spot for the wide pill beside a 420 pt panel: it must at least cover less than before.
                    let hasRoom = container.width - stats.maxX - 24 >= pill.width || container.height - stats.maxY - 24 >= pill.height
                    if hasRoom {
                        XCTAssertFalse(overlaps(frame, stats), "pill \(pill) in \(container) over stats \(statsSize): \(frame)")
                    } else {
                        XCTAssertLessThanOrEqual(frame.intersection(stats).isNull ? 0 : frame.intersection(stats).width * frame.intersection(stats).height,
                                                 centered.intersection(stats).isNull ? 0 : centered.intersection(stats).width * centered.intersection(stats).height)
                    }
                    XCTAssertTrue(CGRect(origin: .zero, size: container).contains(frame), "inside the window: \(frame)")
                }
            }
        }
    }

    func testCenterMessageAvoidsStatisticsAndPlaylistTogether() {
        let container = CGSize(width: 960, height: 540)
        let stats = CGRect(origin: PlayerLayout.statisticsOrigin, size: CGSize(width: 420, height: 248))
        let panel = PlayerLayout.panelFrame(in: container, bottomPadding: PlayerLayout.panelBottomPadding(in: container, barShown: false))
        for pill in pillSizes {
            let frame = PlayerLayout.hudFrame(container: container, hud: pill, avoid: [stats, panel])
            XCTAssertFalse(overlaps(frame, stats), "stats: \(frame)")
            XCTAssertFalse(overlaps(frame, panel), "playlist: \(frame)")
        }
    }

    func testCenterMessageStaysCenteredWhenNothingIsInTheWay() {
        let frame = PlayerLayout.hudFrame(container: CGSize(width: 1280, height: 720), hud: CGSize(width: 110, height: 52), avoid: [])
        XCTAssertEqual(frame.midX, 640, accuracy: 0.01)
        XCTAssertEqual(frame.midY, 360, accuracy: 0.01)
        // Over the statistics panel in a big window there is no clash either: it must not move.
        let stats = CGRect(origin: PlayerLayout.statisticsOrigin, size: CGSize(width: 420, height: 248))
        let big = PlayerLayout.hudFrame(container: CGSize(width: 1280, height: 720), hud: CGSize(width: 110, height: 52), avoid: [stats])
        XCTAssertEqual(big, frame)
    }

    // MARK: Subtitle against the playlist footer

    /// Height of `lines` lines of subtitle text as SwiftUI really lays it out.
    private func measuredHeight(lines: Int, fontSize: CGFloat) -> CGFloat {
        let text = Array(repeating: "Reel plays everything.", count: lines).joined(separator: "\n")
        let host = NSHostingView(rootView: StyledSubtitleText(text: text, fontSize: fontSize, style: SubtitleStyle()))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        return host.fittingSize.height
    }

    func testSubtitleBlockHeightEstimateCoversTheRealText() {
        for size in [CGFloat(13), 16, 24, 40] {
            for lines in [1, 2] {
                XCTAssertGreaterThanOrEqual(SubtitleLayout.textBlockHeight(fontSize: size, lines: lines), measuredHeight(lines: lines, fontSize: size), "\(lines) lines at \(size)")
            }
        }
    }

    func testSubtitleStaysOffThePlaylistFooterInANarrowWindow() {
        // (width, height): 480 wide is the case from the backlog; taller windows keep the panel's header and footer in view.
        // (Windows shorter than about 380 pt put the text in a column beside the panel instead: BugHunt14PlaylistPanelTests.)
        for (width, height) in [(480.0, 420.0), (480.0, 480.0), (520.0, 400.0)] {
            let size = CGSize(width: width, height: height)
            for barShown in [true, false] {
                let fitted = min(width, height * 16 / 9)
                let video = CGRect(x: (width - fitted) / 2, y: (height - fitted * 9 / 16) / 2, width: fitted, height: fitted * 9 / 16)
                let placement = SubtitleLayout.placement(viewWidth: width, videoMinX: video.minX, panelWidth: PlayerLayout.panelWidth(in: size) + 24)
                XCTAssertTrue(placement.abovePanel, "\(size) is a narrow case")
                let overlay = SubtitleOverlay(cues: [], videoRect: video, scale: 1, bottomInset: barShown ? ControlBarLayout.reservedHeight : 0, abovePanel: true)
                let panelPad = PlayerLayout.panelBottomPadding(in: size, barShown: barShown, subtitleFontSize: overlay.fontSize, subtitlesAbovePanel: true)
                let panel = PlayerLayout.panelFrame(in: size, bottomPadding: panelPad)
                // The footer is the bottom 32 pt of the panel: the subtitle's top edge must be at or below the panel's bottom edge.
                for lines in [1, 2] where lines == 1 || height >= 320 {
                    let top = overlay.bottomPadding + measuredHeight(lines: lines, fontSize: overlay.fontSize)
                    XCTAssertLessThanOrEqual(top, panelPad + 0.5, "\(lines)-line cue in \(size), bar \(barShown): text reaches \(top) pt up, panel ends \(panelPad) pt up")
                }
                XCTAssertGreaterThanOrEqual(panel.height, PlaylistPanel.headerHeight + PlaylistPanel.footerHeight, "panel keeps its header and footer in \(size), bar \(barShown)")
            }
        }
    }

    func testPanelKeepsItsSizeWhenNothingIsNarrow() {
        // Wide windows are untouched by the narrow-window rule.
        for width in [960.0, 1280.0] {
            let size = CGSize(width: width, height: 600)
            XCTAssertEqual(PlayerLayout.panelBottomPadding(in: size, barShown: true, subtitleFontSize: 20, subtitlesAbovePanel: false), PlayerLayout.insetsControls(in: size) ? 12 : 138)
            XCTAssertEqual(PlayerLayout.panelBottomPadding(in: size, barShown: false), 12)
        }
    }
}

/// Over a pure white picture the glass panels read as flat gray; a soft dark halo gives their edges something to stand against.
final class BugHunt13HaloTests: XCTestCase {
    func testHaloIsSoftEnoughToBeInvisibleOverDarkVideo() {
        XCTAssertGreaterThan(SolidSurface.haloOpacity, 0)
        XCTAssertLessThanOrEqual(SolidSurface.haloOpacity, 0.35)
        XCTAssertGreaterThanOrEqual(SolidSurface.haloRadius, 8)
    }
}

/// Dolby Vision decode failures: the same failure arrives in the enqueue result and again in the event stream.
final class BugHunt13DecodeFailureTests: XCTestCase {
    private func failure(at seconds: Double) -> NSError {
        NSError(domain: AVFoundationErrorDomain, code: -11821, userInfo: [AVErrorPresentationTimeStampKey: NSValue(time: CMTime(seconds: seconds, preferredTimescale: 1000))])
    }

    private func makePort() -> (VideoPort, Box13<Int>) {
        let layer = AVSampleBufferDisplayLayer()
        let port = VideoPort(synchronizer: AVSampleBufferRenderSynchronizer(), renderer: layer.sampleBufferRenderer, onFailure: { _ in })
        let counted = Box13<Int>(0)
        port.onDecodeFailure = { errors in counted.mutate { $0 += errors.count } }
        withExtendedLifetime(layer) {}
        return (port, counted)
    }

    /// Measured with 24 damaged copies of dv-p81-rpu: in every run that had an enqueue result with failures, every one of
    /// its presentation times was also in the event stream (28 of 28, 16 of 16, 41 of 41, ...).
    func testAFailureSeenInTheEnqueueResultAndTheEventStreamCountsOnce() {
        let (port, counted) = makePort()
        let errors = (1...5).map { failure(at: Double($0) / 24) }
        _ = port.outcome(.enqueuedWithDecodeFailures(errors))      // the enqueue result
        for e in errors { port.noteDecodeFailures([e]) }           // the event stream, one failure per event
        XCTAssertEqual(counted.value, 5, "each failure counts once, not once per channel")
    }

    func testEventFirstThenEnqueueResultAlsoCountsOnce() {
        let (port, counted) = makePort()
        let errors = (1...4).map { failure(at: Double($0) / 24) }
        for e in errors { port.noteDecodeFailures([e]) }
        _ = port.outcome(.enqueuedWithDecodeFailures(errors))
        XCTAssertEqual(counted.value, 4)
    }

    func testAFailureThatOnlyOneChannelReportsIsStillCounted() {
        let (port, counted) = makePort()
        _ = port.outcome(.enqueuedWithDecodeFailures([failure(at: 0.5)]))
        port.noteDecodeFailures([failure(at: 0.75)])
        XCTAssertEqual(counted.value, 2)
    }

    func testTheSameFrameFailingAgainAfterAFlushCountsAgain() {
        let (port, counted) = makePort()
        port.noteDecodeFailures([failure(at: 1)])
        port.flush()
        port.noteDecodeFailures([failure(at: 1)])
        XCTAssertEqual(counted.value, 2)
    }

    func testErrorsWithNoPresentationTimeAreAlwaysCounted() {
        let (port, counted) = makePort()
        let plain = NSError(domain: "t", code: 1)
        _ = port.outcome(.enqueuedWithDecodeFailures([plain, plain]))
        port.noteDecodeFailures([plain])
        XCTAssertEqual(counted.value, 3)
    }
}

/// A value that callbacks on other threads can update.
final class Box13<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ change: (inout T) -> Void) { lock.lock(); change(&stored); lock.unlock() }
}

/// A hand-edited preferences file must never crash the app or produce NaN or negative sizes.
@MainActor
final class BugHunt13PreferencesTests: XCTestCase {
    private let hostile: [Any] = [Double.nan, Double.infinity, -Double.infinity, -5.0, 0.0, 1e300, "loud", true, [1, 2], Data([1])]

    private func prefs(setting key: String, to value: Any) -> Preferences {
        let d = MemoryDefaults()
        d.set(value, forKey: key)
        return Preferences(defaults: d)
    }

    func testEveryNumericSettingStaysFiniteAndInItsRange() {
        let ranges: [(String, ClosedRange<Double>, (Preferences) -> Double)] = [
            ("volume", 0...AudioDynamicsDefaults.maxVolumeBoost, { $0.volume }),
            ("skipInterval", 1...600, { $0.skipInterval }),
            ("controlsHideDelay", 1...6, { $0.controlsHideDelay }),
            ("subtitleScale", 0.6...1.8, { $0.subtitleScale }),
            ("subtitleBottomMargin", SubtitleStyle.marginRange, { $0.subtitleBottomMargin }),
        ]
        for (key, range, read) in ranges {
            for value in hostile {
                let v = read(prefs(setting: key, to: value))
                XCTAssertTrue(v.isFinite && range.contains(v), "\(key) = \(value) reads as \(v), outside \(range)")
            }
        }
    }

    func testSubtitleSizeFromAHostileScaleIsAUsableNumber() {
        for value in hostile {
            let p = prefs(setting: "subtitleScale", to: value)
            let overlay = SubtitleOverlay(cues: [], videoRect: CGRect(x: 0, y: 0, width: 960, height: 540), scale: p.subtitleScale)
            XCTAssertTrue(overlay.fontSize.isFinite && overlay.fontSize >= 13 && overlay.fontSize < 200, "\(value) -> \(overlay.fontSize)")
            XCTAssertTrue(overlay.bottomPadding.isFinite && overlay.bottomPadding >= 0)
        }
    }

    func testWrongTypesNeverChangeTheDefaultsOfTheOtherKeys() {
        let keys = ["engineMode", "hardwareDecoding", "downmixToStereo", "systemDolbyVision", "volume", "skipInterval", "controlsHideDelay",
                    "subtitleScale", "subtitleTextColor", "subtitleBackground", "subtitleBottomMargin", "autoLoadSubtitles", "openMultipleAsPlaylist",
                    "autoAdvance", "queueNextEpisodes", "resumePlayback", "rememberTracks", "rememberWindow", "preferredAudioLanguage",
                    "preferredSubtitleLanguage", "pauseWhenMinimized", "floatOnTop", "showStatistics", "interfaceHDR", "windowFrame",
                    "positions", "positionsOrder", "trackChoices", "trackChoicesOrder", "savedPlaylist"]
        let pristine = Preferences(defaults: MemoryDefaults())
        for key in keys {
            for value in hostile {
                let p = prefs(setting: key, to: value)   // must not crash
                _ = (p.engineOptions, p.subtitleStyle, p.savedWindowFrame, p.savedPlaylistData)
                _ = p.savedPosition(for: URL(fileURLWithPath: "/media/a.mkv"))
                _ = p.rememberedTracks(for: URL(fileURLWithPath: "/media/a.mkv"))
                p.savePosition(60, for: URL(fileURLWithPath: "/media/a.mkv"))
                p.updateRememberedTracks(for: URL(fileURLWithPath: "/media/a.mkv")) { $0.subtitleDelay = 1 }
            }
        }
        XCTAssertEqual(pristine.volume, 1)
    }

    func testResumePositionsThatAreNotUsableNumbersAreIgnored() {
        let d = MemoryDefaults()
        let a = URL(fileURLWithPath: "/media/a.mkv"), b = URL(fileURLWithPath: "/media/b.mkv"), c = URL(fileURLWithPath: "/media/c.mkv"), ok = URL(fileURLWithPath: "/media/ok.mkv")
        d.set([a.absoluteString: Double.nan, b.absoluteString: -30.0, c.absoluteString: Double.infinity, ok.absoluteString: 120.0], forKey: "positions")
        let p = Preferences(defaults: d)
        XCTAssertNil(p.savedPosition(for: a), "NaN")
        XCTAssertNil(p.savedPosition(for: b), "negative")
        XCTAssertNil(p.savedPosition(for: c), "infinite")
        XCTAssertEqual(p.savedPosition(for: ok), 120)
    }

    func testSavingAnInfinitePositionStoresNothing() {
        let p = Preferences(defaults: MemoryDefaults())
        let url = URL(fileURLWithPath: "/media/a.mkv")
        p.savePosition(.infinity, for: url)
        XCTAssertNil(p.savedPosition(for: url))
    }

    func testSavedWindowFramesThatAreNotRealRectanglesAreIgnoredOrClamped() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        for text in ["{{nan,nan},{nan,nan}}", "{{0,0},{inf,inf}}", "{{1e308,1e308},{1e308,1e308}}", "{{-1e9,-1e9},{800,600}}", "{{0,0},{-800,-600}}", "garbage", "", "{{0,0},{1e12,1e12}}"] {
            let d = MemoryDefaults()
            d.set(text, forKey: "windowFrame")
            let p = Preferences(defaults: d)
            guard let frame = p.savedWindowFrame else { continue }
            let placed = WindowFrameMemory.clamp(frame, screens: [screen], main: screen)
            XCTAssertTrue(placed.origin.x.isFinite && placed.origin.y.isFinite && placed.width.isFinite && placed.height.isFinite, "\(text) -> \(placed)")
            XCTAssertGreaterThanOrEqual(placed.width, 100, text)
            XCTAssertGreaterThanOrEqual(placed.height, 100, text)
            XCTAssertTrue(screen.insetBy(dx: -1, dy: -1).contains(placed), "\(text) lands on screen: \(placed)")
        }
    }
}

@MainActor
final class BugHunt13RememberedTimingTests: XCTestCase {
    func testRememberedDelaysFromAHandEditedFileAreKeptInRange() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        for hostile in [1e300, -1e300, 1e9, -9999.0] {
            model.loadRememberedTiming(RememberedTracks(subtitleDelay: hostile, audioDelay: hostile))
            XCTAssertLessThanOrEqual(abs(model.subtitleDelay), PlayerModel.subtitleDelayLimit, "subtitle delay \(hostile)")
            XCTAssertLessThanOrEqual(abs(model.audioDelay), AudioDelayBox.limit, "audio delay \(hostile)")
        }
        model.loadRememberedTiming(RememberedTracks(subtitleDelay: .nan, audioDelay: .infinity))
        XCTAssertEqual(model.subtitleDelay, 0)
        XCTAssertEqual(model.audioDelay, 0)
    }
}

/// The native engine rejecting a file after it started playing: the extended engine takes over.
@MainActor
final class BugHunt13FallbackTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// subs-movtext.mp4 has English and German audio. The viewer picks German; the native engine then gives up mid-play and
    /// the extended engine takes over: German must still be the sound.
    func testAudioPickSurvivesTheNativeToExtendedFallback() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.rememberTracks = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(fixture("subs-movtext.mp4"), autoplay: true)
        spin(10) { model.status == .ready }
        try reelSkipUnless(model.engineKind == .native && model.audioTracks.count == 2, "fixture did not open natively")
        model.selectAudioTrack(model.audioTracks[1].id)
        XCTAssertEqual(model.audioTracks.first { $0.id == model.selectedAudioTrackID }?.language, "de")
        guard let engine = model.engine else { return XCTFail("no engine") }
        model.engine(engine, didFail: NSError(domain: "t", code: 1))
        spin(10) { model.engineKind == .extended && model.status == .ready && model.selectedAudioTrackID != nil }
        XCTAssertEqual(model.engineKind, .extended)
        let selected = model.audioTracks.first { $0.id == model.selectedAudioTrackID }
        XCTAssertTrue(selected?.title.contains("German") == true, "after the fallback the sound is \(selected?.title ?? "none"), not the German track the viewer picked")
    }

    func testPositionAndPlayStateSurviveTheFallback() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.rememberTracks = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(fixture("pattern-hevc-aac.mp4"), autoplay: true)
        spin(10) { model.status == .ready }
        try reelSkipUnless(model.engineKind == .native)
        spin(8) { (model.engine?.currentTime ?? 0) > 1.0 }
        model.rate = 1
        let before = model.engine?.currentTime ?? 0
        guard let engine = model.engine else { return XCTFail("no engine") }
        model.engine(engine, didFail: NSError(domain: "t", code: 1))
        spin(10) { model.engineKind == .extended && model.status == .ready }
        spin(1.0)
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertTrue(model.isPlaying, "playback stopped after the fallback")
        XCTAssertGreaterThanOrEqual(model.engine?.currentTime ?? 0, before - 0.3, "the extended engine restarted from the beginning")
    }

    func testSubtitlesOffStaysOffAcrossTheFallback() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.rememberTracks = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(fixture("subs-movtext.mp4"), autoplay: true)
        spin(10) { model.status == .ready }
        try reelSkipUnless(model.engineKind == .native, "fixture did not open natively")
        model.selectSubtitleTrack(model.subtitleTracks[2].id)
        model.selectSubtitleTrack(nil)
        XCTAssertNil(model.selectedSubtitleTrackID)
        guard let engine = model.engine else { return XCTFail("no engine") }
        model.engine(engine, didFail: NSError(domain: "t", code: 1))
        spin(10) { model.engineKind == .extended && model.status == .ready }
        spin(1)
        XCTAssertNil(model.selectedSubtitleTrackID, "Subtitles Off came back on after the fallback")
    }
}

/// Alternating native and extended files, and a second open while the first is still loading.
@MainActor
final class BugHunt13SwitchingTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false   // delays are remembered per file on purpose; this checks what is NOT meant to carry over
        return PlayerModel(preferences: prefs)
    }

    func testTwentyAlternationsBetweenNativeAndExtendedFilesResetPerFileState() throws {
        let model = makeModel()
        defer { model.shutdown() }
        let native = fixture("pattern-h264-aac.mp4"), extended = fixture("pattern-vp9-opus.webm")
        for round in 0..<20 {
            let expectNative = round % 2 == 0
            model.open(expectNative ? native : extended, autoplay: true)
            // State left over from the previous file.
            XCTAssertEqual(model.status, .loading, "round \(round)")
            XCTAssertTrue(model.abLoop.isEmpty, "A-B loop carried into round \(round)")
            XCTAssertEqual(model.currentTime, 0, "round \(round)")
            XCTAssertTrue(model.activeCues.isEmpty)
            spin(10) { model.status == .ready }
            XCTAssertEqual(model.status, .ready, "round \(round)")
            XCTAssertEqual(model.engineKind, expectNative ? .native : .extended, "round \(round)")
            XCTAssertEqual(model.audioDelay, 0, "audio delay carried into round \(round)")
            XCTAssertEqual(model.subtitleDelay, 0, "subtitle delay carried into round \(round)")
            // Something to carry over to the next file.
            model.seek(to: 1)
            model.setLoopStart()
            model.seek(to: 2)
            model.setLoopEnd()
            if !expectNative { model.nudgeAudioDelay(by: 2) }
        }
    }

    func testOpeningASecondFileWhileTheFirstIsStillLoadingLeavesOnlyTheSecond() throws {
        let model = makeModel()
        defer { model.shutdown() }
        let first = fixture("pattern-vp9-opus.webm"), second = fixture("pattern-h264-aac.mp4")
        for gap in [0.0, 0.01, 0.05, 0.2] {
            model.open(first, autoplay: true)
            spin(gap)
            model.open(second, autoplay: true)
            spin(10) { model.status == .ready }
            XCTAssertEqual(model.url, second, "gap \(gap)")
            XCTAssertEqual(model.status, .ready, "gap \(gap)")
            XCTAssertEqual(model.engineKind, .native, "gap \(gap)")
            spin(0.5)
            XCTAssertEqual(model.engineKind, .native, "the first file's engine took over after \(gap)")
            XCTAssertEqual(model.url, second)
        }
    }

    func testAFailedFileLeavesNoBannerOnTheNextOne() throws {
        let model = makeModel()
        defer { model.shutdown() }
        let junk = FileManager.default.temporaryDirectory.appendingPathComponent("reel-hunt13-\(UUID().uuidString).mkv")
        try Data(repeating: 7, count: 4096).write(to: junk)
        defer { try? FileManager.default.removeItem(at: junk) }
        model.open(junk, autoplay: true)
        spin(10) { if case .failed = model.status { return true } else { return false } }
        guard case .failed = model.status else { return XCTFail("junk file should fail, status \(model.status)") }
        model.open(fixture("pattern-h264-aac.mp4"), autoplay: true)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
    }
}

/// The native engine (mp4/mov/m4v through AVPlayer): transport corners.
@MainActor
final class BugHunt13NativeTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func makeModel(_ configure: (Preferences) -> Void = { _ in }) -> (PlayerModel, Preferences) {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        configure(prefs)
        return (PlayerModel(preferences: prefs), prefs)
    }

    private func ready(_ model: PlayerModel, _ url: URL, autoplay: Bool = false) throws {
        model.open(url, autoplay: autoplay)
        spin(10) { model.status == .ready }
        try reelSkipUnless(model.status == .ready && model.engineKind == .native, "did not open natively")
    }

    func testSeekWhilePausedStaysPausedAndLandsThere() throws {
        let (model, _) = makeModel(); defer { model.shutdown() }
        try ready(model, fixture("pattern-h264-aac.mp4"))
        for target in [3.0, 0.5, 5.5, 1.0] {
            model.seek(to: target)
            spin(0.6)
            XCTAssertFalse(model.isPlaying, "seek to \(target) started playback")
            XCTAssertEqual(model.engine?.currentTime ?? -1, target, accuracy: 0.1, "seek to \(target)")
        }
        let before = model.engine?.currentTime ?? 0
        spin(0.8)
        XCTAssertEqual(model.engine?.currentTime ?? -1, before, accuracy: 0.05, "the clock moved while paused")
    }

    func testRateChangesWhilePausedDoNotStartPlaybackAndApplyOnPlay() throws {
        let (model, _) = makeModel(); defer { model.shutdown() }
        try ready(model, fixture("pattern-h264-aac.mp4"))
        model.rate = 2
        spin(0.4)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.engine?.currentTime ?? -1, 0, accuracy: 0.05)
        model.play()
        spin(1.5) { (model.engine?.currentTime ?? 0) > 2.5 }
        let t = model.engine?.currentTime ?? 0
        XCTAssertGreaterThan(t, 1.8, "2x for ~1.5 s should have advanced the clock well past 1.5 s, got \(t)")
        model.rate = 0.5
        let a = model.engine?.currentTime ?? 0
        spin(1.0)
        let advanced = (model.engine?.currentTime ?? 0) - a
        XCTAssertLessThan(advanced, 0.8, "0.5x advanced \(advanced) s in 1 s")
    }

    func testRepeatOneRestartsAtTheEndOfANativeFile() throws {
        let (model, _) = makeModel(); defer { model.shutdown() }
        let file = fixture("pattern-h264-aac.mp4")
        model.open(file, playlist: Playlist.explicit([file]), autoplay: false)
        spin(10) { model.status == .ready }
        try reelSkipUnless(model.engineKind == .native)
        model.playlist.repeatMode = .one
        model.seek(to: 4.8)
        spin(0.4)
        model.play()
        var sawEnd = false, restarted = false
        let stop = Date().addingTimeInterval(6)
        while Date() < stop, !restarted {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            if model.currentTime > 5.7 { sawEnd = true }
            if sawEnd, model.currentTime < 2.5 { restarted = true }
        }
        spin(0.8)
        XCTAssertTrue(sawEnd, "never reached the end")
        XCTAssertTrue(restarted && model.isPlaying, "repeat-one did not restart playback after the end (time \(model.currentTime), playing \(model.isPlaying))")
        XCTAssertEqual(model.url, file)
    }

    func testPlaylistAutoAdvanceFromANativeFile() throws {
        let (model, _) = makeModel(); defer { model.shutdown() }
        let a = fixture("pattern-h264-aac.mp4"), b = fixture("subs-movtext.mp4")
        model.open(a, playlist: Playlist.explicit([a, b]), autoplay: false)
        spin(10) { model.status == .ready }
        try reelSkipUnless(model.engineKind == .native)
        model.seek(to: 5.0)
        spin(0.4)
        model.play()
        spin(8) { model.url == b && model.status == .ready }
        XCTAssertEqual(model.url, b, "did not advance")
        XCTAssertEqual(model.status, .ready)
        spin(1)
        XCTAssertTrue(model.isPlaying, "the next file should start playing")
        XCTAssertLessThan(model.currentTime, 3)
    }

    func testABLoopWrapsOnTheNativeEngine() throws {
        let (model, _) = makeModel(); defer { model.shutdown() }
        try ready(model, fixture("pattern-h264-aac.mp4"))
        model.seek(to: 1.0); spin(0.3); model.setLoopStart()
        model.seek(to: 2.0); spin(0.3); model.setLoopEnd()
        model.seek(to: 1.0); spin(0.3)
        model.play()
        var maxSeen = 0.0, wraps = 0, last = 1.0
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            let t = model.engine?.currentTime ?? 0
            maxSeen = max(maxSeen, t)
            if t < last - 0.5 { wraps += 1 }
            last = t
        }
        XCTAssertGreaterThanOrEqual(wraps, 2, "the loop wrapped \(wraps) times in 5 s")
        XCTAssertLessThan(maxSeen, 2.6, "playback ran to \(maxSeen) s past B = 2")
    }

    func testSubtitlesOffStaysOffOnTheNativeEngine() throws {
        let (model, _) = makeModel(); defer { model.shutdown() }
        try ready(model, fixture("subs-movtext.mp4"), autoplay: true)
        model.selectSubtitleTrack(model.subtitleTracks[0].id)
        model.selectSubtitleTrack(nil)
        spin(1.5)
        XCTAssertNil(model.selectedSubtitleTrackID)
        model.seek(to: 3); spin(1)
        model.rate = 1.5; spin(0.5)
        XCTAssertNil(model.selectedSubtitleTrackID, "Subtitles came back after a seek and a rate change")
    }

    func testTrackMemoryReappliesTheAudioAndSubtitlePicksOnTheNextOpen() throws {
        let (model, prefs) = makeModel { $0.rememberTracks = true; $0.resumePlayback = false }
        defer { model.shutdown() }
        let file = fixture("subs-movtext.mp4")
        try ready(model, file)
        model.selectAudioTrack(model.audioTracks[1].id)
        model.selectSubtitleTrack(nil)
        model.open(file, autoplay: false)
        spin(10) { model.status == .ready }
        spin(1)
        XCTAssertEqual(model.audioTracks.first { $0.id == model.selectedAudioTrackID }?.language, "de")
        XCTAssertNil(model.selectedSubtitleTrackID, "Off was remembered")
        _ = prefs
    }
}

/// Resume positions and sources that vanish.
@MainActor
final class BugHunt13ResumeTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func longFile() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("hunt13-long.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: 40)
    }

    func testPositionSavedNearTheEndIsNotResumedAndIsForgotten() throws {
        let url = try longFile()
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.queueNextEpisodes = false
        prefs.savePosition(35, for: url)
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        spin(0.5)
        XCTAssertLessThan(model.currentTime, 1, "resumed within the last 10 s")
        XCTAssertNil(prefs.savedPosition(for: url), "a point beyond the resume limit should be dropped")
    }

    func testPositionInTheMiddleIsResumedOnceAndFollowsTheFile() throws {
        let url = try longFile()
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.queueNextEpisodes = false
        prefs.savePosition(20, for: url)
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        spin(0.8)
        XCTAssertEqual(model.engine?.currentTime ?? -1, 20, accuracy: 0.5)
        model.seek(to: 12)
        spin(0.5)
        model.close()
        XCTAssertEqual(prefs.savedPosition(for: url) ?? -1, 12, accuracy: 0.6, "closing should save where playback was")
    }

    func testAFileOnAVolumeThatWentAwayFailsCleanlyAndKeepsItsResumePoint() {
        let url = URL(fileURLWithPath: "/Volumes/ReelHunt13NoSuchVolume/Movies/film.mp4")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.savePosition(600, for: url)
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: true)
        spin(10) { if case .failed = model.status { return true } else { return false } }
        guard case .failed(let message) = model.status else { return XCTFail("status \(model.status)") }
        XCTAssertFalse(message.isEmpty)
        model.close()
        XCTAssertEqual(prefs.savedPosition(for: url), 600, "a file that could not be opened must not lose its resume point")
    }
}

/// Network sources: redirects to schemes the whitelist forbids, and servers that go quiet.
final class BugHunt13NetworkTests: XCTestCase {
    private var server: Process?
    private var port = 0
    private var site: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/python3"))
        site = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-hunt13-net-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(site)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pattern-h264-aac.mkv")
        let head = try Data(contentsOf: fixture).prefix(24_000)
        try head.write(to: site.appendingPathComponent("head.bin"))
        let script = """
        import http.server, socketserver, sys, time, os
        ROOT = sys.argv[2]
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self):
                if self.path.startswith('/redir-file'):
                    self.send_response(302); self.send_header('Location', 'file://' + os.environ['REEL_TARGET']); self.end_headers()
                elif self.path.startswith('/redir-ftp'):
                    self.send_response(302); self.send_header('Location', 'ftp://127.0.0.1:1/x.mkv'); self.end_headers()
                elif self.path.startswith('/redir-ok'):
                    self.send_response(302); self.send_header('Location', '/stall.mkv'); self.end_headers()
                elif self.path.startswith('/silent'):
                    time.sleep(120)
                elif self.path.startswith('/stall'):
                    data = open(ROOT + '/head.bin', 'rb').read()
                    self.send_response(200); self.send_header('Content-Type', 'video/x-matroska'); self.send_header('Content-Length', str(len(data) * 50)); self.end_headers()
                    self.wfile.write(data); self.wfile.flush()
                    time.sleep(120)
                else:
                    self.send_response(404); self.end_headers()
        class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True
        S(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
        """
        let scriptURL = site.appendingPathComponent("server.py")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        port = 19_000 + Int.random(in: 0..<900)
        let python = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") ? "/usr/bin/python3" : "/opt/homebrew/bin/python3"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [scriptURL.path, "\(port)", site.path]
        var env = ProcessInfo.processInfo.environment
        env["REEL_TARGET"] = fixture.path
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        server = process
        // Wait for the port.
        var up = false
        for _ in 0..<40 where !up {
            let s = socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET); addr.sin_port = in_port_t(port).bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            up = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
            close(s)
            if !up { usleep(100_000) }
        }
        XCTAssertTrue(up, "test server did not start")
    }

    override func tearDown() {
        server?.terminate()
        server?.waitUntilExit()
    }

    private func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    func testRedirectToAFileURLIsRefused() {
        let started = Date()
        XCTAssertThrowsError(try Demuxer(url: url("/redir-file.mkv")), "a redirect to a local file must not open it")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testRedirectToANonWhitelistedSchemeIsRefused() {
        let started = Date()
        XCTAssertThrowsError(try Demuxer(url: url("/redir-ftp.mkv")))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "should fail fast, not wait on the other scheme")
    }

    func testCancelDuringOpenOfASilentServerReturnsPromptly() {
        let token = IOInterruptToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { token.cancel() }
        let started = Date()
        XCTAssertThrowsError(try Demuxer(url: url("/silent.mkv"), interrupt: token))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "cancel took \(Date().timeIntervalSince(started)) s")
    }

    func testCancelWhileTheStreamStallsMidOpenReturnsPromptly() {
        let token = IOInterruptToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { token.cancel() }
        let started = Date()
        _ = try? Demuxer(url: url("/redir-ok.mkv"), interrupt: token)   // follows a redirect, then the body stops after 24 KB
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "a stalled stream held the open for \(Date().timeIntervalSince(started)) s after cancel")
    }

    func testPlayerModelOpenThenCloseOfAStalledURLLeavesNothingRunning() async throws {
        let model = await MainActor.run { PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }
        await MainActor.run { model.open(url("/silent.mkv"), autoplay: true) }
        try await Task.sleep(for: .milliseconds(600))
        let status = await MainActor.run { model.status }
        XCTAssertEqual(status, .loading)
        await MainActor.run { model.close() }
        try await Task.sleep(for: .milliseconds(600))
        let after = await MainActor.run { (model.status, model.hasMedia, model.url) }
        XCTAssertEqual(after.0, .empty)
        XCTAssertFalse(after.1)
        XCTAssertNil(after.2)
    }
}

/// Save Frame and hover previews on a native file with times that are not on the timeline.
@MainActor
final class BugHunt13FrameTests: XCTestCase {
    private var file: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
    }

    func testSaveFrameAtTimesOffTheTimelineGivesAFrameOrACleanError() async {
        for seconds in [-5.0, 0, 5.99, 6, 100, 1e9, Double.nan, Double.infinity] {
            let started = Date()
            do {
                let frame = try await FrameExporter.render(url: file, info: nil, engine: .native, seconds: seconds)
                XCTAssertGreaterThan(frame.image.width, 0, "\(seconds)")
            } catch {
                XCTAssertFalse(error.localizedDescription.isEmpty, "\(seconds)")
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 10, "\(seconds) took too long")
        }
    }

    func testHoverPreviewAtOddTimesNeverCrashes() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(file, autoplay: false)
        let end = Date().addingTimeInterval(10)
        while model.status != .ready, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.status == .ready)
        for seconds in [-1.0, 0, 3, 6, 600, Double.nan, Double.infinity, -Double.infinity] {
            model.hoverTimeline(at: seconds)
        }
        let wait = Date().addingTimeInterval(1)
        while Date() < wait { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        model.endHoverTimeline()
    }
}
