import MediaPlayer
import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Bug hunt 18 (0.1.22). The statistics panel against the subtitle.
@MainActor
final class BugHunt18StatisticsLayoutTests: XCTestCase {
    /// The statistics panel as SwiftUI really lays it out with every row filled in (extended engine, HDR, 5.1).
    private func fullPanelSize() -> CGSize {
        let model = HDRWholeInterface.sampleModel()
        let host = NSHostingView(rootView: StatisticsOverlay(model: model).padding(10))
        host.frame = CGRect(x: 0, y: 0, width: 800, height: 900)
        return CGSize(width: host.fittingSize.width - 20, height: host.fittingSize.height - 20)
    }

    /// Where the two-line subtitle block lands, built from the same pieces the player window uses.
    private func subtitleBlock(in size: CGSize, barShown: Bool, playlist: Bool, avoidance: (CGSize, CGFloat, CGFloat, CGFloat) -> PlayerLayout.StatisticsAvoidance) -> (rect: CGRect, avoidance: PlayerLayout.StatisticsAvoidance) {
        let scale = min(size.width / 1920, size.height / 1080)
        let picture = CGSize(width: 1920 * scale, height: 1080 * scale)
        let videoRect = CGRect(x: (size.width - picture.width) / 2, y: (size.height - picture.height) / 2, width: picture.width, height: picture.height)
        let fontSize = SubtitleOverlay(cues: [], videoRect: videoRect, scale: 1).fontSize
        let placement = playlist ? PlayerLayout.subtitlePlacement(in: size, videoMinX: videoRect.minX, barShown: barShown, subtitleFontSize: fontSize)
                                 : SubtitleLayout.Placement(trailingInset: 0, abovePanel: false)
        let inset = barShown ? ControlBarLayout.reservedHeight : 0
        let bottomPadding = SubtitleOverlay(cues: [], videoRect: videoRect, scale: 1, bottomInset: inset, abovePanel: placement.abovePanel).bottomPadding
        let a = avoidance(size, bottomPadding, fontSize, placement.trailingInset)
        let width = max(120, (videoRect.width - placement.trailingInset - a.subtitleLeadingInset) * 0.85)
        let height = SubtitleLayout.textBlockHeight(fontSize: fontSize, lines: 2)
        let midX = a.subtitleLeadingInset + (size.width - placement.trailingInset - a.subtitleLeadingInset) / 2
        let top = BottomAnchoredLayout.top(viewHeight: size.height, bottomPadding: bottomPadding, height: height)
        return (CGRect(x: midX - width / 2, y: top, width: width, height: height), a)
    }

    /// The panel with every audio row filled in at its longest, the two Night Mode / Dialogue Boost rows (0.1.24) among them.
    private func allAudioRowsPanelSize(airPlay: Bool = false, damaged: Bool = false, captions: Bool = false) -> CGSize {
        let model = HDRWholeInterface.sampleModel()
        var stats = PlaybackStatistics(engine: .extended)
        stats.videoCodec = "HEVC (Main 10) · 3840×2160 · 23.98 fps"
        stats.decoder = "VideoToolbox (hardware)"
        stats.hardwareDecoding = true
        stats.pixelFormat = "x420"
        stats.framesDelivered = 1234
        stats.deliveryRate = 23.98
        stats.droppedFrames = 0
        stats.audioCodec = "E-AC-3 · 5.1(side)"
        stats.audioPath = "Dolby Digital Plus 5.1 · decoded to PCM (Night Mode or Dialogue Boost is on)"
        stats.audioOutput = "5.1(side) → PCM float 6 ch · MPEG 5.1 A"
        stats.audioDevice = "MacBook Pro Speakers · built-in · 2 ch · 48 kHz"
        stats.audioSpatial = "Spatial Audio allowed for multichannel"
        stats.audioNightMode = "On · gain −12.4 dB now"
        stats.audioDialogueBoost = "On · center +5 dB, raised before the stereo downmix"
        if airPlay { stats.airPlay = "Sound on Kitchen (AirPlay 2) · picture on this Mac, the file needs converting to be sent" }
        if damaged { stats.damageSkipped = "The AVI index is damaged; playing without it (seeking is approximate) · 12,000 damaged pictures, 3 damaged sound packets skipped" }
        if captions { stats.captions = "CC1 · read from the stream, not decoded · 614 of 614 pictures · 4.7 µs each" }
        model.showSampleReadouts(statistics: stats, system: SystemMonitor.Sample(processCPU: 42, systemCPU: 11, gpuUtilization: 23, memoryFootprint: 600_000_000), time: 213, duration: 600)
        let host = NSHostingView(rootView: StatisticsOverlay(model: model).padding(10))
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 900)
        return CGSize(width: host.fittingSize.width - 20, height: host.fittingSize.height - 20)
    }

    func testSubtitleNeverSitsUnderTheStatisticsPanelAtAnyWindowSize() {
        // The sample model's panel, the native engine's (420×352 measured in --snapshot at 0.1.19) and the tallest one:
        // extended engine, HDR with Dolby Vision rows, all four audio rows and the machine group.
        let sample = fullPanelSize()
        XCTAssertGreaterThan(sample.height, 200, "measured \(sample)")
        var checked = 0
        let allRows = allAudioRowsPanelSize()
        XCTAssertGreaterThan(allRows.height, sample.height, "the audio rows make the panel taller: measured \(allRows) against \(sample)")
        for full in [sample, allRows, CGSize(width: 420, height: 352), CGSize(width: 470, height: 480)] {
        for size in [CGSize(width: 320, height: 200), CGSize(width: 480, height: 270), CGSize(width: 640, height: 360), CGSize(width: 800, height: 450),
                     CGSize(width: 960, height: 540), CGSize(width: 960, height: 600), CGSize(width: 1280, height: 720), CGSize(width: 1920, height: 1080)] {
            for barShown in [true, false] {
                for playlist in [false, true] {
                    let (block, avoidance) = subtitleBlock(in: size, barShown: barShown, playlist: playlist) { size, pad, font, trailing in
                        PlayerLayout.statisticsAvoidance(in: size, panel: full, subtitleBottomPadding: pad, subtitleFontSize: font, trailingInset: trailing)
                    }
                    let drawnHeight = min(full.height, avoidance.maxPanelHeight ?? .infinity)
                    let panel = CGRect(origin: PlayerLayout.statisticsOrigin, size: CGSize(width: full.width, height: drawnHeight))
                    // A panel wider than the window (320 pt) is clipped by it; what is drawn is what sits inside.
                    let visible = panel.intersection(CGRect(origin: .zero, size: size))
                    XCTAssertTrue(visible.isNull || visible.isEmpty || !visible.insetBy(dx: 0.5, dy: 0.5).intersects(block.insetBy(dx: 0.5, dy: 0.5)),
                                  "\(size) bar \(barShown) playlist \(playlist): subtitle \(block) under panel \(visible) (\(avoidance))")
                    checked += 1
                }
            }
        }
        }
        XCTAssertEqual(checked, 128)
    }

    /// Lane N's AirPlay row and lane G's Damaged Data row: both show in the full panel, each makes it taller, and with both the subtitle still
    /// never sits under the panel at any window size.
    func testTheAirPlayAndDamagedDataRowsShowAndTheSubtitleStillAvoidsThePanel() {
        let plain = allAudioRowsPanelSize()
        let withAirPlay = allAudioRowsPanelSize(airPlay: true)
        let withDamage = allAudioRowsPanelSize(damaged: true)
        let both = allAudioRowsPanelSize(airPlay: true, damaged: true)
        XCTAssertGreaterThan(withAirPlay.height, plain.height, "the AirPlay row is not drawn")
        XCTAssertGreaterThan(withDamage.height, plain.height, "the Damaged Data row is not drawn")
        XCTAssertGreaterThan(both.height, max(withAirPlay.height, withDamage.height), "both rows together")
        for size in [CGSize(width: 320, height: 200), CGSize(width: 480, height: 270), CGSize(width: 640, height: 360), CGSize(width: 800, height: 450),
                     CGSize(width: 960, height: 540), CGSize(width: 960, height: 600), CGSize(width: 1280, height: 720), CGSize(width: 1920, height: 1080)] {
            for barShown in [true, false] {
                for playlist in [false, true] {
                    let (block, avoidance) = subtitleBlock(in: size, barShown: barShown, playlist: playlist) { size, pad, font, trailing in
                        PlayerLayout.statisticsAvoidance(in: size, panel: both, subtitleBottomPadding: pad, subtitleFontSize: font, trailingInset: trailing)
                    }
                    let drawnHeight = min(both.height, avoidance.maxPanelHeight ?? .infinity)
                    let panel = CGRect(origin: PlayerLayout.statisticsOrigin, size: CGSize(width: both.width, height: drawnHeight))
                    let visible = panel.intersection(CGRect(origin: .zero, size: size))
                    XCTAssertTrue(visible.isNull || visible.isEmpty || !visible.insetBy(dx: 0.5, dy: 0.5).intersects(block.insetBy(dx: 0.5, dy: 0.5)),
                                  "\(size) bar \(barShown) playlist \(playlist): subtitle \(block) under panel \(visible) (\(avoidance))")
                }
            }
        }
    }

    /// Lane P's Captions row joins the AirPlay and Damaged Data rows: all three show, each adds height, and the subtitle still avoids the panel.
    func testTheCaptionsRowShowsWithTheAirPlayAndDamagedDataRowsAndTheSubtitleStillAvoidsThePanel() {
        let plain = allAudioRowsPanelSize()
        let withCaptions = allAudioRowsPanelSize(captions: true)
        let two = allAudioRowsPanelSize(airPlay: true, damaged: true)
        let all = allAudioRowsPanelSize(airPlay: true, damaged: true, captions: true)
        XCTAssertGreaterThan(withCaptions.height, plain.height, "the Captions row is not drawn")
        XCTAssertGreaterThan(all.height, two.height, "the Captions row adds to the other two")
        for size in [CGSize(width: 320, height: 200), CGSize(width: 480, height: 270), CGSize(width: 640, height: 360), CGSize(width: 800, height: 450),
                     CGSize(width: 960, height: 540), CGSize(width: 960, height: 600), CGSize(width: 1280, height: 720), CGSize(width: 1920, height: 1080)] {
            for barShown in [true, false] {
                for playlist in [false, true] {
                    let (block, avoidance) = subtitleBlock(in: size, barShown: barShown, playlist: playlist) { size, pad, font, trailing in
                        PlayerLayout.statisticsAvoidance(in: size, panel: all, subtitleBottomPadding: pad, subtitleFontSize: font, trailingInset: trailing)
                    }
                    let drawnHeight = min(all.height, avoidance.maxPanelHeight ?? .infinity)
                    let visible = CGRect(origin: PlayerLayout.statisticsOrigin, size: CGSize(width: all.width, height: drawnHeight)).intersection(CGRect(origin: .zero, size: size))
                    XCTAssertTrue(visible.isNull || visible.isEmpty || !visible.insetBy(dx: 0.5, dy: 0.5).intersects(block.insetBy(dx: 0.5, dy: 0.5)),
                                  "\(size) bar \(barShown) playlist \(playlist): subtitle \(block) under panel \(visible) (\(avoidance))")
                }
            }
        }
    }

    func testSubtitleStaysPutWhenThePanelIsClearOfIt() {
        // A tall window leaves the whole bottom free: no shift, no squeeze.
        let a = PlayerLayout.statisticsAvoidance(in: CGSize(width: 1920, height: 1080), panel: CGSize(width: 470, height: 480), subtitleBottomPadding: 190, subtitleFontSize: 40, trailingInset: 0)
        XCTAssertEqual(a, PlayerLayout.StatisticsAvoidance(subtitleLeadingInset: 0, maxPanelHeight: nil))
    }

    func testTheDecisionDoesNotDependOnWhatThePanelDrawsNow() {
        // The shift is decided from the panel's full size; a compact panel being drawn must not flip it back (that flickers).
        let full = CGSize(width: 470, height: 480)
        let first = PlayerLayout.statisticsAvoidance(in: CGSize(width: 960, height: 600), panel: full, subtitleBottomPadding: 140, subtitleFontSize: 27, trailingInset: 0)
        let again = PlayerLayout.statisticsAvoidance(in: CGSize(width: 960, height: 600), panel: full, subtitleBottomPadding: 140, subtitleFontSize: 27, trailingInset: 0)
        XCTAssertEqual(first, again)
        XCTAssertGreaterThan(first.subtitleLeadingInset, 0, "960×600 has room beside the panel: the text moves right of it")
    }
}

@MainActor
final class BugHunt18StatisticsPanelFitTests: XCTestCase {
    private final class Box { var size = CGSize.zero }

    /// The panel's drawn height when the window proposes 900 pt (as the real window does) and caps it at `maxHeight`.
    private func drawnHeight(maxHeight: CGFloat?) -> CGFloat {
        let model = HDRWholeInterface.sampleModel()
        let box = Box()
        let view = VStack {
            HStack {
                StatisticsOverlay(model: model, maxHeight: maxHeight).onGeometryChange(for: CGSize.self) { $0.size } action: { box.size = $0 }
                Spacer()
            }
            Spacer()
        }
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 700, height: 900)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        return box.size.height
    }

    func testThePanelDropsRowsToFitAndHidesWhenNothingFits() {
        for cap in [400, 300, 250, 200, 120, 60, 20] as [CGFloat] { XCTAssertLessThanOrEqual(drawnHeight(maxHeight: cap), cap, "cap \(cap)") }
        let full = drawnHeight(maxHeight: nil)
        let noMachine = drawnHeight(maxHeight: full - 1)
        let essentials = drawnHeight(maxHeight: noMachine - 1)
        let minimal = drawnHeight(maxHeight: essentials - 1)
        let none = drawnHeight(maxHeight: minimal - 1)
        XCTAssertGreaterThan(minimal, 0, "engine, video and decoder stay when only they fit")
        XCTAssertLessThan(minimal, essentials)
        XCTAssertLessThan(noMachine, full, "the machine group goes first")
        XCTAssertLessThan(essentials, noMachine, "then everything but the essential rows")
        XCTAssertEqual(none, 0, accuracy: 0.5, "and when not even those fit the panel hides instead of reaching onto the text")
        XCTAssertEqual(drawnHeight(maxHeight: 10_000), full, accuracy: 0.5, "a roomy cap changes nothing")
    }
}

/// Skips must be visible in a parallel run (tools/ship.sh prints them), so they all go through SkipLog.swift.
final class SkipHelperTests: XCTestCase {
    func testNoTestFileCallsTheXCTestSkipFunctionsDirectly() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" && $0.lastPathComponent != "SkipLog.swift" && $0.lastPathComponent != "BugHunt18Tests.swift" }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("XCTSkip"), "\(file.lastPathComponent) must use reelSkip / reelSkipIf / reelSkipUnless so a skip shows up in the ship report")
        }
    }

    func testASkipIsWrittenToTheLogWhenOneIsNamed() throws {
        let path = NSTemporaryDirectory() + "reel-skiplog-test-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: path) }
        SkipLog.record(file: #fileID, function: #function, reason: "because of a reason\nover two lines", to: path)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(text, "BugHunt18Tests.swift\ttestASkipIsWrittenToTheLogWhenOneIsNamed()\tbecause of a reason over two lines\n")
    }
}

/// Whole-library fixtures need ffmpeg-made files in Fixtures/ (run tools/make-chapter-fixtures.sh).
@MainActor
final class BugHunt18NowPlayingTests: XCTestCase {
    private final class Fake: NowPlayingPublishing, RemoteCommandSurface {
        var titles: [String] = []
        var clears = 0
        func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) { titles.append(info[MPMediaItemPropertyTitle] as? String ?? "") }
        func clear() { clears += 1 }
        func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) {}
        func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) {}
    }

    private func playing(_ name: String) throws -> PlayerModel {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run tools/make-chapter-fixtures.sh")
        let p = Preferences(defaults: MemoryDefaults()); p.queueNextEpisodes = false; p.autoAdvance = false
        let model = PlayerModel(preferences: p)
        model.open(url, autoplay: true)
        let end = Date().addingTimeInterval(10)
        while !(model.status == .ready && model.isPlaying), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.isPlaying, "fixture did not play")
        return model
    }

    /// Two windows playing at once: each one's once-a-second refresh used to take the card from the other, so the title
    /// (and where the media keys go) flipped every second.
    func testTwoPlayingWindowsDoNotTakeNowPlayingFromEachOther() throws {
        let fake = Fake()
        let controller = NowPlayingController(center: fake, commands: fake)
        let a = try playing("chapters-titled.mkv"), b = try playing("chapters-single.mkv")
        defer { a.shutdown(); b.shutdown() }
        controller.attach(a)
        controller.update(for: b)
        let first = controller.owner
        XCTAssertNotNil(first)
        let settled = fake.titles.count
        for _ in 0..<6 {
            controller.update(for: a)
            controller.update(for: b)
        }
        XCTAssertTrue(controller.owner === first, "the owner stays the window that started playing most recently")
        XCTAssertEqual(Set(fake.titles.dropFirst(settled)).count, 1, "the card shows one title, not both in turn: \(Set(fake.titles))")
    }
}

@MainActor
final class BugHunt18HDRWatcherTests: XCTestCase {
    private func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Every player window runs a watcher that polls the display once a second; closing the window must end it.
    func testClosingAPlayerWindowEndsItsDisplayWatcher() {
        let baseline = HDRDisplayWatcher.liveCount
        for _ in 0..<3 {
            autoreleasepool {
                let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
                let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: PlayerRootView(model: model))
                window.orderFront(nil)
                spin(0.3)
                XCTAssertGreaterThan(HDRDisplayWatcher.liveCount, baseline, "the open window has a watcher")
                window.close()
                window.contentView = nil
            }
            spin(0.3)
            XCTAssertEqual(HDRDisplayWatcher.liveCount, baseline, "a closed window's watcher is gone")
        }
    }

    /// The one-second poll's cost per tick, measured: it must stay far below a thousandth of a core.
    func testOneRefreshCostsMicroseconds() {
        let watcher = HDRDisplayWatcher()
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<2000 { watcher.refresh() }
        let each = (CFAbsoluteTimeGetCurrent() - start) / 2000
        print("HDR watcher refresh: \(String(format: "%.1f", each * 1e6)) microseconds each")
        XCTAssertLessThan(each, 0.001, "a refresh is under a millisecond (once a second = under 0.1 % of a core)")
    }
}
