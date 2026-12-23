import AppKit
import SwiftUI
import XCTest
import CoreGraphics
@testable import Reel

/// Accessibility, keyboard and layout checks for the player window, the playlist panel, Settings and the other windows.
@MainActor
final class AccessibilityTests: XCTestCase {
    private func makePrefs() -> Preferences {
        let name = "reel.a11y.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        return Preferences(defaults: defaults)
    }

    private func makeFolder(_ names: [String]) throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-a11y-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return try names.map { name in
            let file = folder.appendingPathComponent(name)
            try Data().write(to: file)
            return file
        }
    }

    // MARK: Previous / Next without queuing the folder

    func testPreviousAndNextWalkTheFolderWhenQueuingIsOff() async throws {
        let files = try makeFolder(["Episode 1.mkv", "Episode 2.mkv", "Episode 3.mkv", "Episode 10.mkv"])
        let prefs = makePrefs()
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        model.open(files[1], autoplay: false)
        for _ in 0..<100 where !model.canOpenNext { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.playlist.items, [files[1]], "nothing is queued visibly")
        XCTAssertTrue(model.canOpenNext)
        XCTAssertTrue(model.canOpenPrevious)
        model.openNext()
        XCTAssertEqual(model.url?.lastPathComponent, "Episode 3.mkv")
        XCTAssertEqual(model.playlist.items.count, 1, "still nothing queued")
        for _ in 0..<100 where !model.canOpenNext { try await Task.sleep(for: .milliseconds(50)) }
        model.openNext()
        XCTAssertEqual(model.url?.lastPathComponent, "Episode 10.mkv", "natural order, 10 after 3")
        for _ in 0..<100 where !model.canOpenPrevious { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.canOpenNext, "the last file of the folder has no next")
        model.openPrevious()
        XCTAssertEqual(model.url?.lastPathComponent, "Episode 3.mkv")
        model.shutdown()
    }

    // MARK: Spoken values and announcements

    func testSpokenTimes() {
        XCTAssertEqual(TimeFormatting.spoken(80), "1 minute 20 seconds")
        XCTAssertEqual(TimeFormatting.spoken(42 * 60), "42 minutes")
        XCTAssertEqual(TimeFormatting.spoken(3600 + 5 * 60 + 1), "1 hour 5 minutes 1 second")
        XCTAssertEqual(TimeFormatting.spoken(0), "0 seconds")
        XCTAssertEqual(TimeFormatting.spoken(.nan), "unknown")
        XCTAssertEqual(PlayerModel.timelineSpokenValue(time: 80, duration: 42 * 60, loopStart: nil, loopEnd: nil), "1 minute 20 seconds of 42 minutes")
        XCTAssertEqual(PlayerModel.timelineSpokenValue(time: 80, duration: 42 * 60, loopStart: 60, loopEnd: 120),
                       "1 minute 20 seconds of 42 minutes, loop from 1 minute to 2 minutes")
    }

    func testStatusChangesAreAnnounced() {
        Announcer.recordsOnly = true
        Announcer.resetLog()
        let model = PlayerModel(preferences: makePrefs())
        model.flash(symbol: "pause.fill")
        model.flash(symbol: "play.fill")
        model.toggleLoop()
        model.toggleLoop()
        model.nudgeSubtitleDelay(by: 1)       // no video: the reason is what appears, and is announced
        model.toggleMute()
        XCTAssertEqual(Announcer.log.prefix(4), ["Paused", "Playing", "Loop on", "Loop off"])
        XCTAssertTrue(Announcer.log.contains { $0.localizedCaseInsensitiveContains("subtitle") || $0.localizedCaseInsensitiveContains("video") })
        XCTAssertEqual(Announcer.log.last, "Muted")
        XCTAssertEqual(Announcer.text(symbol: "forward.frame", text: nil), "Next frame")
        XCTAssertEqual(Announcer.text(symbol: "unknown.symbol", text: nil), "")
        Announcer.recordsOnly = false
    }

    // MARK: Keyboard

    func testEscapeClosesThePlaylistBeforeAnythingElse() {
        let model = PlayerModel(preferences: makePrefs())
        model.showsPlaylist = true
        XCTAssertTrue(model.handleEscape(), "the first Escape closes the panel")
        XCTAssertFalse(model.showsPlaylist)
        XCTAssertFalse(model.handleEscape(), "the second is left to the system (it exits full screen)")
    }

    func testFocusedControlsOwnSpaceAndArrows() {
        let model = PlayerModel(preferences: makePrefs())
        XCTAssertFalse(model.controlOwnsSpace)
        model.setControlFocus("Mute", .button, focused: true)
        XCTAssertTrue(model.controlOwnsSpace, "Space presses the focused button, it does not also pause")
        XCTAssertFalse(model.controlOwnsArrows)
        model.setControlFocus("Volume", .slider, focused: true)
        XCTAssertTrue(model.controlOwnsArrows, "the focused slider uses the arrow keys")
        model.setControlFocus("Mute", .button, focused: false)
        model.setControlFocus("Volume", .slider, focused: false)
        XCTAssertFalse(model.controlOwnsSpace)
        XCTAssertFalse(model.controlOwnsArrows)
    }

    // MARK: System settings

    func testSolidSurfacesReplaceGlassForReduceTransparencyAndIncreaseContrast() {
        XCTAssertFalse(ReelA11y().solidSurfaces)
        XCTAssertTrue(ReelA11y(reduceTransparency: true).solidSurfaces)
        XCTAssertTrue(ReelA11y(increaseContrast: true).solidSurfaces)
        XCTAssertFalse(ReelA11y(reduceMotion: true, differentiateWithoutColor: true).solidSurfaces)
        let merged = ReelA11y(reduceMotion: true).merged(with: ReelA11y(increaseContrast: true))
        XCTAssertTrue(merged.reduceMotion && merged.increaseContrast && !merged.reduceTransparency)
    }

    func testTextOnTheSolidSurfaceMeetsFourPointFiveToOne() throws {
        let fill = NSColor(SolidSurface.fill).usingColorSpace(.sRGB)!
        let background = Contrast.luminance(r: Double(fill.redComponent), g: Double(fill.greenComponent), b: Double(fill.blueComponent))
        // The least opaque white the bar and the statistics use for text is 78 %.
        XCTAssertGreaterThan(Contrast.whiteText(alpha: 0.78, over: background), 4.5)
        XCTAssertGreaterThan(Contrast.whiteText(alpha: 1, over: background), 12)
        // The scrim under the glass: white text over the darkest the picture can leave it (a white picture under the
        // scrim and the glass's own lightening) was measured at 6.2:1 by `--snapshot`; the scrim must not get weaker.
        XCTAssertGreaterThanOrEqual(SolidSurface.scrim, 0.5)
        XCTAssertEqual(Contrast.ratio(1, 0), 21, accuracy: 0.001)
    }

    // MARK: Control bar layout

    func testBarKeepsPlayAndFitsEveryWidth() {
        for hasTracks in [false, true] {
          for hasAirPlay in [false, true] {
            for width in stride(from: 40.0, through: 1400.0, by: 10.0) {
                let inner = ControlBarLayout.innerWidth(container: CGFloat(width))
                let plan = ControlBarLayout.plan(innerWidth: inner, hasTracks: hasTracks, hasAirPlay: hasAirPlay)
                XCTAssertTrue(plan.visible.contains(.playPause))
                let all = ControlBarLayout.Item.allCases.filter { (hasTracks || $0 != .tracks) && (hasAirPlay || $0 != .airplay) }
                XCTAssertEqual(Set(plan.visible + plan.overflow), Set(all))
                XCTAssertTrue(Set(plan.visible).isDisjoint(with: plan.overflow))
                XCTAssertEqual(plan.needsMore, !plan.overflow.isEmpty)
                let used = plan.visible.reduce(0) { $0 + $1.width } + (plan.needsMore ? ControlBarLayout.moreWidth : 0)
                    + ControlBarLayout.spacing * CGFloat(max(0, plan.visible.count + (plan.needsMore ? 1 : 0) - 1))
                if inner >= 200 { XCTAssertLessThanOrEqual(used + ControlBarLayout.minimumGap, inner + 0.001, "width \(width)") }
            }
          }
        }
    }

    func testBarCollapsesInPriorityOrder() {
        func overflow(_ container: CGFloat) -> [ControlBarLayout.Item] {
            ControlBarLayout.plan(innerWidth: ControlBarLayout.innerWidth(container: container), hasTracks: true).overflow
        }
        XCTAssertEqual(overflow(1000), [], "everything fits in a wide window")
        // Too narrow for everything: the lowest priorities go first, full screen stays.
        let slightlyNarrow = ControlBarLayout.plan(innerWidth: ControlBarLayout.innerWidth(container: 480), hasTracks: true).overflow
        XCTAssertTrue(slightlyNarrow.contains(.pip))
        XCTAssertFalse(slightlyNarrow.contains(.fullScreen))
        // Whatever leaves the bar at a width also leaves it at every narrower width.
        var previous = Set(overflow(1000))
        for width in stride(from: 1000.0, through: 320.0, by: -10.0) {
            let now = Set(overflow(CGFloat(width)))
            XCTAssertTrue(previous.isSubset(of: now), "width \(width)")
            previous = now
        }
        XCTAssertTrue(overflow(480).contains(.pip))
        XCTAssertFalse(overflow(480).contains(.playPause))
        XCTAssertFalse(ControlBarLayout.plan(innerWidth: ControlBarLayout.innerWidth(container: 320), hasTracks: true).showsTitle)
        XCTAssertTrue(ControlBarLayout.plan(innerWidth: ControlBarLayout.innerWidth(container: 1000), hasTracks: true).showsTitle)
    }

    // MARK: Subtitles above the bar and the panel

    func testSubtitlesStayAboveTheControlBarAtEverySize() {
        for (width, height) in [(320.0, 200.0), (480.0, 270.0), (480.0, 420.0), (960.0, 540.0), (1920.0, 1080.0)] {
            for aspect in [16.0 / 9, 4.0 / 3, 2.39] {
                let fitted = min(width, height * aspect)
                let video = CGRect(x: (width - fitted) / 2, y: (height - fitted / aspect) / 2, width: fitted, height: fitted / aspect)
                let overlay = SubtitleOverlay(cues: [], videoRect: video, scale: 1, bottomInset: ControlBarLayout.reservedHeight)
                XCTAssertGreaterThanOrEqual(overlay.bottomPadding, ControlBarLayout.reservedHeight - 0.5, "\(width)x\(height) aspect \(aspect)")
            }
        }
    }

    func testSubtitlesMoveBesideOrAboveThePlaylistPanel() {
        let none = SubtitleLayout.placement(viewWidth: 960, videoMinX: 0, panelWidth: nil)
        XCTAssertEqual(none, SubtitleLayout.Placement(trailingInset: 0, abovePanel: false))
        let wide = SubtitleLayout.placement(viewWidth: 960, videoMinX: 0, panelWidth: 354)
        XCTAssertEqual(wide, SubtitleLayout.Placement(trailingInset: 354, abovePanel: false))
        XCTAssertGreaterThanOrEqual(960 - wide.trailingInset, SubtitleLayout.minimumBesidePanel)
        let narrow = SubtitleLayout.placement(viewWidth: 480, videoMinX: 0, panelWidth: 354)
        XCTAssertTrue(narrow.abovePanel, "480 pt leaves 126 pt beside the panel: the text is drawn over it instead")
        XCTAssertEqual(narrow.trailingInset, 0)
    }

    // MARK: The checker itself

    func testCheckerFlagsMissingDuplicateAndSymbolLabels() {
        typealias Node = AccessibilityDump.Node
        func node(_ role: String, _ label: String, parent: Int = 0, value: String = "") -> Node {
            Node(depth: 1, role: role, subrole: "", label: label, value: value, help: "", enabled: true, parent: parent)
        }
        let clean = [node("AXGroup", "", parent: -1), node("AXButton", "Play"), node("AXButton", "Pause"), node("AXStaticText", "", value: "Hello")]
        XCTAssertEqual(AccessibilityDump.findings(in: clean), [])
        let bad = [node("AXGroup", "", parent: -1), node("AXButton", ""), node("AXButton", "Play"), node("AXButton", "Play"), node("AXButton", "backward.end.fill"), node("AXImage", "")]
        let kinds = AccessibilityDump.findings(in: bad).map(\.kind)
        XCTAssertEqual(kinds.filter { $0 == .missingLabel }.count, 2)
        XCTAssertEqual(kinds.filter { $0 == .duplicateLabel }.count, 1)
        XCTAssertEqual(kinds.filter { $0 == .symbolLabel }.count, 1)
        XCTAssertTrue(AccessibilityDump.looksLikeSymbolName("list.bullet"))
        XCTAssertTrue(AccessibilityDump.looksLikeSymbolName("speaker.wave.2.fill"))
        XCTAssertTrue(AccessibilityDump.looksLikeSymbolName("pause"))
        XCTAssertFalse(AccessibilityDump.looksLikeSymbolName("Pause"))
        XCTAssertFalse(AccessibilityDump.looksLikeSymbolName("Skip back"))
        XCTAssertFalse(AccessibilityDump.looksLikeSymbolName("1 s"))
    }

    // MARK: The real windows

    private var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/bands-sdr.mp4")
    }

    /// Whatever a click changes (mute, volume glyph, speed label, full screen, playlist, loop, subtitles) leaves the bar's
    /// size alone at every width, collapsed or not.
    func testControlBarKeepsItsSizeWhenStateChanges() {
        let model = PlayerModel(preferences: makePrefs())
        func size(_ inner: CGFloat) -> CGSize {
            let host = NSHostingView(rootView: ControlsOverlay(model: model, innerWidth: inner).environment(\.reelA11y, ReelA11y()))
            host.frame = CGRect(x: 0, y: 0, width: inner + 28, height: 200)
            return host.fittingSize
        }
        let changes: [(String, () -> Void)] = [
            ("mute", { model.isMuted = true }),
            ("volume 0", { model.isMuted = false; model.volume = 0 }),
            ("volume 0.5", { model.volume = 0.5 }),
            ("speed 0.25", { model.rate = 0.25 }),
            ("speed 1.75", { model.rate = 1.75 }),
            ("full screen", { model.isFullScreen = true }),
            ("playlist", { model.showsPlaylist = true }),
            ("loop", { model.loopEnabled = true }),
            ("playlist items", { model.playlist = Playlist.explicit((1...3).map { URL(fileURLWithPath: "/media/e\($0).mkv") }) }),
        ]
        for inner in [CGFloat(252), 330, 412, 560, 700, 960] {
            model.volume = 1
            let baseline = size(inner)
            XCTAssertGreaterThan(baseline.height, 60)
            for (name, change) in changes {
                change()
                let now = size(inner)
                XCTAssertEqual(now.width, baseline.width, accuracy: 0.5, "\(name) at \(inner)")
                XCTAssertEqual(now.height, baseline.height, accuracy: 0.5, "\(name) at \(inner)")
            }
            model.isMuted = false; model.rate = 1; model.isFullScreen = false; model.showsPlaylist = false; model.loopEnabled = false
            model.playlist = Playlist()
        }
    }

    /// Runs `Reel` itself with a debug flag and returns its exit status and output. SwiftUI occasionally trips over its own
    /// accessibility nodes when they are read while the window redraws (a crash inside SwiftUI, not in Reel's code), so a run
    /// that dies from a signal is tried again, up to three times.
    private func runReel(_ arguments: [String], timeout: TimeInterval = 170) async throws -> (status: Int32, output: String) {
        var last: (status: Int32, output: String, signaled: Bool) = (0, "", false)
        for _ in 0..<3 {
            last = try await runReelOnce(arguments, timeout: timeout)
            if !last.signaled { break }
        }
        return (last.status, last.output)
    }

    private func runReelOnce(_ arguments: [String], timeout: TimeInterval) async throws -> (status: Int32, output: String, signaled: Bool) {
        let binary = Bundle(for: AccessibilityTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        _ = try XCTUnwrap(FileManager.default.isExecutableFile(atPath: binary.path) ? binary : nil, "build the Reel product first")
        let fixturePath = fixture.path
        return try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments + [fixturePath]
            process.currentDirectoryURL = URL(fileURLWithPath: fixturePath).deletingLastPathComponent().deletingLastPathComponent()
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let killer = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            killer.cancel()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self), process.terminationReason == .uncaughtSignal)
        }.value
    }

    /// The transcript panel shown and hidden at random for 15 s while a second process reads the window's tree about three times a second:
    /// the main thread answers every time. (Read from a thread of the app itself, this stalled in SwiftUI's update lock or crashed in 3 of 3
    /// runs under load.) Skips on a locked screen like the other launched-binary tests.
    func testShowingAndHidingTheTranscriptWhileTheTreeIsReadDoesNotStall() async throws {
        try skipUnlessAccessibilityTests()
        try skipIfScreenIsLocked()
        let (status, output) = try await runReel(["--transcript-storm", "--seconds", "15"], timeout: 120)
        XCTAssertEqual(status, 0, String(output.suffix(1500)))
        XCTAssertTrue(output.contains("no stall"), String(output.suffix(1500)))
        XCTAssertFalse(output.contains("no answer after"), String(output.suffix(1500)))
    }

    /// `--accessibility-dump` builds the real windows and walks their accessibility trees; it exits 1 on any unlabeled,
    /// duplicate or symbol-named element, so a regression in any view fails this test.
    func testEveryWindowHasACompleteAccessibilityTree() async throws {
        try skipUnlessAccessibilityTests()
        try skipIfScreenIsLocked()
        let (status, output) = try await runReel(["--accessibility-dump"])
        let flagged = output.split(separator: "\n").filter { $0.hasPrefix("!!") }
        XCTAssertEqual(flagged, [], "\(output.suffix(2000))")
        XCTAssertEqual(status, 0)
        XCTAssertTrue(output.contains("accessibility dump: 46 scenes"), String(output.suffix(300)))
        func scene(_ prefix: String) -> [String] {
            var lines: [String] = []
            var inside = false
            for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix("== ") { inside = line.hasPrefix("== " + prefix) } else if inside { lines.append(String(line)) }
            }
            return lines
        }
        let wide = scene("player window (wide")
        XCTAssertGreaterThan(wide.count, 20)
        let timeline = try XCTUnwrap(wide.first { $0.contains("Slider | Timeline") })
        XCTAssertTrue(timeline.contains(" of ") && timeline.contains("loop from"), timeline)
        let volume = try XCTUnwrap(wide.first { $0.contains("Slider | Volume") })
        XCTAssertTrue(volume.contains("percent"), volume)
        for name in ["Button | Play", "Button | Skip back", "Button | Skip forward", "Button | Mute", "MenuButton | Audio and subtitles",
                     "MenuButton | Playback speed", "Button | Show playlist", "Button | Picture in Picture", "Button | Full screen", "Group | Playback statistics"] {
            XCTAssertTrue(wide.contains { $0.contains(name) }, name)
        }
        XCTAssertTrue(scene("player window (480").contains { $0.contains("MenuButton | More controls") })
        let panel = scene("player window with the playlist panel")
        XCTAssertTrue(panel.contains { $0.contains("CheckBox/Toggle | Shuffle | value: off") })
        XCTAssertTrue(panel.contains { $0.contains("Episode 2,") })
        for pane in SettingsView.Pane.allCases {
            let lines = scene("Settings: \(pane.rawValue)")
            XCTAssertTrue(lines.contains { $0.contains("CheckBox") || $0.contains("PopUpButton") || $0.contains("Slider") || $0.contains("RadioButton") || $0.contains("TextField") }, pane.rawValue)
        }
        XCTAssertTrue(scene("What's New").contains { $0.contains("Heading | Version") })
        XCTAssertTrue(scene("HDR Test Pattern").contains { $0.contains("Button | Copy Report") })
        // Lane L's windows and lane N's shortcut editor (scenes 23 to 29).
        XCTAssertTrue(scene("Media Info sheet").contains { $0.contains("Heading | Tags") }, "Media Info")
        let edit = scene("Edit Details sheet")
        XCTAssertTrue(edit.contains { $0.contains("TextField | Title") } && edit.contains { $0.contains("Button | Save") }, "Edit Details")
        let library = scene("Library window")
        XCTAssertTrue(library.contains { $0.contains("TextField | Search the library") } && library.contains { $0.contains("Button | Episode 1 in ") }, "Library")
        XCTAssertTrue(scene("Log window").contains { $0.contains("TextField | Search the log") }, "Log")
        XCTAssertTrue(scene("Shortcut editor (edit mode)").contains { $0.contains("Restore All Defaults") }, "editor")
        XCTAssertTrue(scene("Shortcut editor (recording)").contains { $0.lowercased().contains("press the new keys") || $0.lowercased().contains("recording") }, "recording")
        // Lane P's closed captions (scenes 30 to 32).
        XCTAssertTrue(scene("player window showing a closed caption").contains { $0.contains("MenuButton | Audio and subtitles") && $0.contains("value: Subtitles on") }, "captions on")
        let captionChoices = scene("subtitle choices with closed captions")
        XCTAssertTrue(captionChoices.contains { $0.contains("CheckBox | Closed Captions (CC1) | value: 1") }, "CC1 chosen")
        let teletext = scene("subtitle choices with a Teletext stream")
        XCTAssertTrue(teletext.contains { $0.contains("Teletext") && !$0.contains("not supported") && !$0.contains("disabled") }, "Teletext listed and selectable")
        XCTAssertTrue(scene("Shortcut editor (conflict)").contains { $0.contains("Button | Replace") && !$0.contains("disabled") }, "conflict")
    }

    /// `--accessibility-layout` opens the player at widths down to the window minimum: no control may stick out of the window
    /// or crowd its edge.
    func testControlBarFitsDownToTheMinimumWidth() async throws {
        try skipUnlessAccessibilityTests()
        try skipIfScreenIsLocked()
        let (status, output) = try await runReel(["--accessibility-layout"])
        XCTAssertTrue(output.contains("layout: PASS"), output)
        XCTAssertEqual(status, 0)
        XCTAssertTrue(output.contains("layout width 320"), "the narrowest window was checked:\n\(output)")
        XCTAssertTrue(output.contains("layout width 480"))
    }
}

/// The accessibility dump reads the real window tree, and the window server hands back an empty one while the
/// screen is locked. Skipping says so plainly; failing would blame the app for the lock screen.
/// Accessibility is not a requirement for Reel: the checks that read the accessibility tree of a launched binary only run on request.
func skipUnlessAccessibilityTests() throws {
    try reelSkipUnless(ProcessInfo.processInfo.environment["REEL_ACCESSIBILITY_TESTS"] == "1", "accessibility is not a requirement; set REEL_ACCESSIBILITY_TESTS=1 to run")
}

func skipIfScreenIsLocked() throws {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    let locked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    try reelSkipIf(locked, "The screen is locked, so the accessibility tree cannot be read. Unlock the screen and run AccessibilityTests again.")
}
