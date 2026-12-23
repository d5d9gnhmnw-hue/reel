import AppKit
import AVFoundation
import CoreMedia
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Reel

/// Bug hunt 16 (0.1.17): stabilization hunt. The stuck-clock scan, then the app-shell findings.
@MainActor
class BugHunt16Case: XCTestCase {
    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func makePrefs() -> Preferences {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        prefs.queueNextEpisodes = false
        prefs.autoAdvance = false
        return prefs
    }

    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
    }
}

/// A rate change fired at every moment of a start or a seek must never leave the clock standing (one soak saw a 1.5x change at 0.27 s leave the clock still for 5 s). REEL_SCAN_STEP_MS=10 REEL_SCAN_MAX_MS=600 is the
/// full scan; the default samples it coarsely so the test stays fast.
@MainActor
final class BugHunt16RateScanTests: BugHunt16Case {
    private var step: Int { Int(ProcessInfo.processInfo.environment["REEL_SCAN_STEP_MS"] ?? "") ?? 250 }
    private var maxMs: Int { Int(ProcessInfo.processInfo.environment["REEL_SCAN_MAX_MS"] ?? "") ?? 600 }

    private func moves(_ engine: HybridEngine, within seconds: Double) -> Bool {
        let t0 = engine.currentTime
        let duration = engine.duration
        spin(seconds) { engine.currentTime > t0 + 0.12 || (duration > 0 && engine.currentTime >= duration - 0.1) }
        return engine.currentTime > t0 + 0.12 || (duration > 0 && engine.currentTime >= duration - 0.1)
    }

    private func scan(_ name: String, url: URL, afterSeek: Bool, line: UInt = #line) throws {
        var failures: [String] = []
        var delay = 0
        while delay <= maxMs {
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.load()
            if afterSeek {
                spin(3) { engine.diagnostics.videoFrames > 2 }
                engine.play()
                spin(1) { engine.currentTime > 0.15 }
                engine.seek(to: 0.4)
            } else {
                engine.play()
            }
            spin(Double(delay) / 1000)
            engine.rate = 1.5
            if !moves(engine, within: 1.0) {
                failures.append("\(name) \(afterSeek ? "seek" : "load") +\(delay) ms: clock \(engine.currentTime) playing=\(engine.isPlaying) \(engine.traceLine) | \(engine.clockStateLine)")
            }
            engine.shutdown()
            delay += step
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"), line: line)
    }

    func testRateChangeDuringStartNeverStopsTheClock() throws {
        try scan("interlaced ts (no audio)", url: fixture("interlaced-mpeg2-tff.ts"), afterSeek: false)
        try scan("mkv", url: fixture("pattern-h264-aac.mkv"), afterSeek: false)
    }

    func testRateChangeAfterSeekNeverStopsTheClock() throws {
        try scan("interlaced ts (no audio)", url: fixture("interlaced-mpeg2-tff.ts"), afterSeek: true)
        try scan("mkv", url: fixture("pattern-h264-aac.mkv"), afterSeek: true)
    }

    func testRateChangeOnAnAudioLessProgressiveFile() throws {
        try reelSkipUnless(Fixtures.available)
        let url = try Fixtures.make("bh16-noaudio.mkv", ["-map", "0:v", "-c:v", "libx264", "-preset", "ultrafast", "-g", "15"], seconds: 4)
        try scan("mkv (no audio)", url: url, afterSeek: false)
        try scan("mkv (no audio)", url: url, afterSeek: true)
    }
}

/// Found by the soak (seed 540, interlaced TS): paused, the Mac goes to sleep, the viewer seeks and presses Play, the Mac
/// wakes. The wake restarted the run at the position the Mac went to sleep at and only played if it had been playing
/// then, so the clock stood still while the player claimed to play (stuck for good), and the seek was thrown away.
@MainActor
final class BugHunt16SleepWakeTests: BugHunt16Case {
    private func pausedEngine(_ name: String, at time: Double) throws -> HybridEngine {
        let engine = try HybridEngine(url: fixture(name), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 2 }
        engine.rate = 1.25
        engine.play()
        spin(2) { engine.currentTime > 0.2 }
        engine.pause()
        engine.seek(to: time)
        spin(1)
        return engine
    }

    func testPlayPressedDuringSleepWhilePausedBeforeSleepKeepsTheClockMoving() throws {
        for name in ["interlaced-mpeg2-tff.ts", "pattern-h264-aac.mkv"] {
            for pressAfter in [0.0, 0.5] {
                let engine = try pausedEngine(name, at: 0.42)
                XCTAssertFalse(engine.isPlaying)
                engine.handleSystemWillSleep()
                engine.seek(to: 1.07)
                spin(pressAfter)
                engine.play()
                spin(0.3)
                engine.handleSystemDidWake()
                let start = engine.currentTime
                spin(3) { engine.currentTime > start + 0.3 }
                XCTAssertTrue(engine.isPlaying, "\(name) +\(pressAfter): the engine stopped claiming to play")
                XCTAssertGreaterThan(engine.currentTime, start + 0.25, "\(name) +\(pressAfter): playing, but the clock stands at \(engine.currentTime) \(engine.clockStateLine)")
                engine.shutdown()
            }
        }
    }

    func testSeekDuringSleepIsNotUndoneByTheWakeWhenPausedBeforeSleep() throws {
        let engine = try pausedEngine("pattern-h264-aac.mkv", at: 0.42)
        engine.handleSystemWillSleep()
        engine.seek(to: 1.2)
        spin(0.3)
        engine.handleSystemDidWake()
        spin(0.5)
        XCTAssertGreaterThanOrEqual(engine.currentTime, 1.1, "the wake sent the player back to where it went to sleep")
        XCTAssertFalse(engine.isPlaying, "it was paused before the sleep and nobody pressed Play")
        engine.shutdown()
    }
}

/// Closing the last window: the sound stops and the player and its engine are released.
@MainActor
final class BugHunt16CloseWindowTests: BugHunt16Case {
    private final class Refs {
        weak var model: PlayerModel?
        weak var engine: AnyObject?
        weak var controller: PlayerWindowController?
    }

    private func openAndClose(_ name: String, closeWhileLoading: Bool) -> Refs {
        let refs = Refs()
        autoreleasepool {
            let model = PlayerModel(preferences: makePrefs())
            model.isMuted = true
            let controller = PlayerWindowController(model: model)
            refs.model = model
            refs.controller = controller
            controller.window?.orderBack(nil)
            model.open(fixture(name), autoplay: true)
            if closeWhileLoading {
                spin(0.002)
            } else {
                spin(6) { model.status == .ready && model.currentTime > 0.2 }
                refs.engine = model.engine as AnyObject?
            }
            controller.window?.close()
            XCTAssertNil(model.engine, "\(name): the engine outlived the window")
            XCTAssertFalse(model.isPlaying)
        }
        return refs
    }

    func testWindowTitleAndProxyIconFollowThePlaylist() throws {
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = PlayerWindowController(model: model)
        controller.window?.orderBack(nil)
        let first = fixture("pattern-h264-aac.mkv"), second = fixture("pattern-h264-aac.mp4")
        model.open(first, playlist: .explicit([first, second]), autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(controller.window?.representedURL, first)
        XCTAssertEqual(controller.window?.title, model.title)
        model.openNext()
        spin(10) { model.url == second && model.status == .ready }
        XCTAssertEqual(controller.window?.representedURL, second, "the proxy icon stayed on the previous file")
        XCTAssertEqual(controller.window?.title, model.title)
        XCTAssertTrue(controller.window?.title.contains("aac") ?? false)
        controller.window?.close()
    }

    /// Command-Q does not close windows, so the resume point has to be saved when the app is told it is quitting.
    func testQuittingWhilePlayingKeepsTheResumePoint() throws {
        try reelSkipUnless(Fixtures.available)
        let url = try Fixtures.make("bh16-long.mkv", ["-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-c:a", "aac"], seconds: 40)
        let prefs = makePrefs()
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        let controller = PlayerWindowController(model: model)
        controller.window?.orderBack(nil)
        model.open(url, autoplay: true)
        spin(10) { model.status == .ready && model.currentTime > 0.2 }
        model.seek(to: 12)
        spin(5) { model.currentTime > 12.3 }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        let saved = prefs.savedPosition(for: url)
        XCTAssertNotNil(saved, "quitting while a video plays lost the place to resume from")
        XCTAssertEqual(saved ?? 0, 12.3, accuracy: 1.5)
        controller.window?.close()
    }

    func testClosingAPlayingWindowReleasesThePlayerAndItsEngine() throws {
        for name in ["pattern-h264-aac.mkv", "pattern-h264-aac.mp4"] {
            let refs = openAndClose(name, closeWhileLoading: false)
            spin(2) { refs.model == nil && refs.engine == nil && refs.controller == nil }
            XCTAssertNil(refs.engine, "\(name): the engine is still alive after its window closed")
            XCTAssertNil(refs.model, "\(name): the player model is still alive after its window closed")
            XCTAssertNil(refs.controller, "\(name): the window controller is still alive after its window closed")
        }
    }

    /// The file finishes opening after the window was closed: nothing may start playing in a window nobody sees.
    func testClosingAWindowWhileTheFileIsOpeningNeverStartsAnEngine() throws {
        for name in ["pattern-h264-aac.mkv", "interlaced-mpeg2-tff.ts"] {
            let refs = openAndClose(name, closeWhileLoading: true)
            spin(1.2)
            XCTAssertNil(refs.model, "\(name): the model is still alive after the window closed while opening")
        }
    }
}

/// Menu items must be enabled only when they would do something.
@MainActor
final class BugHunt16MenuStateTests: BugHunt16Case {
    private func ready(_ name: String) -> PlayerModel {
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        model.open(fixture(name), autoplay: false)
        spin(10) { model.status == .ready }
        return model
    }

    func testPictureItemsAreDisabledForAudioOnlyFiles() {
        let model = ready("tone.flac")
        XCTAssertTrue(model.isAudioOnly)
        XCTAssertTrue(model.hasMedia)
        XCTAssertFalse(model.canResizeWindow, "Actual/Half/Double Size and Fit to Screen have no picture to size around")
        XCTAssertFalse(model.canStepFrames, "an audio file has no frames to step")
        XCTAssertFalse(model.canPictureInPicture, "an audio file has no picture for Picture in Picture")
        model.shutdown()
    }

    func testPictureItemsAreEnabledForVideoAndOffInFullScreen() {
        let model = ready("pattern-h264-aac.mkv")
        XCTAssertTrue(model.canResizeWindow)
        XCTAssertTrue(model.canStepFrames)
        XCTAssertTrue(model.canPictureInPicture)
        model.isFullScreen = true
        XCTAssertFalse(model.canResizeWindow, "the window cannot be resized in full screen")
        model.isFullScreen = false
        model.shutdown()
        XCTAssertFalse(model.canResizeWindow)
        XCTAssertFalse(model.canStepFrames)
        XCTAssertFalse(model.canPictureInPicture)
    }
}

/// Dropping on a window and opening from Finder or File ▸ Open follow the same rules about what is playable.
@MainActor
final class BugHunt16DropTests: BugHunt16Case {
    private func scratch() throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("bh16-drop-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAFileWithoutAnExtensionIsAcceptedByDropAsItIsByOpen() throws {
        let dir = try scratch()
        let bare = dir.appendingPathComponent("movie-without-extension")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mkv"), to: bare)
        XCTAssertEqual(WindowManager.mediaURLs(in: [bare]), [bare], "File ▸ Open takes it")
        let plan = WindowManager.dropPlan(for: [bare], windowHasMedia: true)
        XCTAssertEqual(plan?.media, [bare], "a drop must take it too")
    }

    func testACoverPictureDroppedBesideAVideoIsNotQueued() throws {
        let dir = try scratch()
        let cover = dir.appendingPathComponent("cover.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: cover)
        let video = fixture("pattern-h264-aac.mkv")
        XCTAssertEqual(WindowManager.dropPlan(for: [cover, video], windowHasMedia: false)?.media, [video])
        XCTAssertNil(WindowManager.dropPlan(for: [dir], windowHasMedia: false), "a folder is not media")
    }

    func testASubtitleDroppedOnAnEmptyWindowIsAcceptedAndHandledNotSwallowed() {
        let srt = fixture("pattern.srt")
        XCTAssertEqual(WindowManager.dropPlan(for: [srt], windowHasMedia: false)?.subtitles, [srt], "round 19: a subtitle dropped on an empty window plays its video or says what is missing")
        XCTAssertEqual(WindowManager.dropPlan(for: [srt], windowHasMedia: true)?.subtitles, [srt])
    }
}

/// Settings ▸ Show playback statistics reaches windows that are already open.
@MainActor
final class BugHunt16SettingsLiveTests: BugHunt16Case {
    func testShowStatisticsSwitchAppliesToOpenWindows() {
        let manager = WindowManager()
        let a = manager.newWindow(), b = manager.newWindow()
        XCTAssertFalse(a.model.showsStatistics)
        manager.applyShowStatistics(true)
        XCTAssertTrue(a.model.showsStatistics && b.model.showsStatistics)
        manager.applyShowStatistics(false)
        XCTAssertFalse(a.model.showsStatistics || b.model.showsStatistics)
        for c in [a, b] { c.window?.close() }
    }

    func testEveryPreferenceSurvivesARelaunch() {
        let store = MemoryDefaults()
        let p = Preferences(defaults: store)
        p.engineMode = .extended; p.hardwareDecoding = false; p.downmixToStereo = true; p.systemDolbyVision = false
        p.volume = 0.4; p.skipInterval = 30; p.controlsHideDelay = 4.5; p.subtitleScale = 1.4
        p.subtitleTextColor = .yellow; p.subtitleBackground = .none; p.subtitleBottomMargin = 0.2
        p.autoLoadSubtitles = false; p.openMultipleAsPlaylist = false; p.autoAdvance = false; p.queueNextEpisodes = false
        p.resumePlayback = false; p.rememberTracks = false; p.rememberWindow = false
        p.preferredAudioLanguage = "de"; p.preferredSubtitleLanguage = "off"
        p.pauseWhenMinimized = true; p.floatOnTop = true; p.showStatistics = true; p.interfaceHDR = .bright
        let q = Preferences(defaults: store)
        XCTAssertEqual(q.engineMode, .extended); XCTAssertFalse(q.hardwareDecoding); XCTAssertTrue(q.downmixToStereo); XCTAssertFalse(q.systemDolbyVision)
        XCTAssertEqual(q.volume, 0.4); XCTAssertEqual(q.skipInterval, 30); XCTAssertEqual(q.controlsHideDelay, 4.5); XCTAssertEqual(q.subtitleScale, 1.4)
        XCTAssertEqual(q.subtitleTextColor, .yellow); XCTAssertEqual(q.subtitleBackground, SubtitleStyle.Background.none); XCTAssertEqual(q.subtitleBottomMargin, 0.2)
        XCTAssertFalse(q.autoLoadSubtitles); XCTAssertFalse(q.openMultipleAsPlaylist); XCTAssertFalse(q.autoAdvance); XCTAssertFalse(q.queueNextEpisodes)
        XCTAssertFalse(q.resumePlayback); XCTAssertFalse(q.rememberTracks); XCTAssertFalse(q.rememberWindow)
        XCTAssertEqual(q.preferredAudioLanguage, "de"); XCTAssertEqual(q.preferredSubtitleLanguage, "off")
        XCTAssertTrue(q.pauseWhenMinimized); XCTAssertTrue(q.floatOnTop); XCTAssertTrue(q.showStatistics); XCTAssertEqual(q.interfaceHDR, .bright)
    }
}

/// Open Recent lists only files that are still there.
@MainActor
final class BugHunt16RecentTests: BugHunt16Case {
    func testOpenRecentLeavesOutFilesThatMovedAway() throws {
        let dir = Fixtures.dir.appendingPathComponent("bh16-recent-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let kept = dir.appendingPathComponent("kept.mkv"), moved = dir.appendingPathComponent("moved.mkv")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mkv"), to: kept)
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mkv"), to: moved)
        let recents = RecentFiles()
        recents.note(kept); recents.note(moved)
        XCTAssertEqual(recents.existingURLs, [moved, kept])
        try FileManager.default.moveItem(at: moved, to: dir.appendingPathComponent("elsewhere.mkv"))
        XCTAssertEqual(recents.existingURLs, [kept], "a file that moved away is still offered")
    }
}

/// Real-world names and shapes of files.
@MainActor
final class BugHunt16FileShapeTests: BugHunt16Case {
    private func play(_ url: URL, engine: EngineSelector.Mode) -> PlayerModel {
        let prefs = makePrefs()
        prefs.engineMode = engine
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        model.open(url, autoplay: true)
        spin(6) { model.status == .ready && model.currentTime > 0.2 }
        return model
    }

    private func scratch() throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("bh16-shape-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testPathsWithEmojiNewlinesAndLongNamesPlayOnBothEngines() throws {
        let dir = try scratch()
        let names = ["🎬 film 🍿.mp4", "line one\nline two.mp4", String(repeating: "long ", count: 48) + ".mp4", "ünï cödé – ‘quotes’ #1 %20 ?x=1&y.mp4"]
        for name in names {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mp4"), to: url)
            for mode in [EngineSelector.Mode.native, .extended] {
                let model = play(url, engine: mode)
                XCTAssertEqual(model.status, .ready, "\(name.prefix(12)) \(mode)")
                XCTAssertGreaterThan(model.currentTime, 0.1, "\(name.prefix(12)) \(mode): not playing")
                XCTAssertFalse(model.title.isEmpty)
                model.shutdown()
            }
        }
    }

    func testAFinderAliasPlaysTheFileItPointsTo() throws {
        let dir = try scratch()
        let target = dir.appendingPathComponent("target.mp4")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mp4"), to: target)
        let alias = dir.appendingPathComponent("alias to target.mp4")
        try URL.writeBookmarkData(try target.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let model = play(alias, engine: .automatic)
        XCTAssertEqual(model.status, .ready, "an alias file is not the media itself")
        XCTAssertGreaterThan(model.currentTime, 0.1)
        model.shutdown()
    }

    func testASymbolicLinkPlaysTheFileItPointsTo() throws {
        let dir = try scratch()
        let target = dir.appendingPathComponent("real.mkv")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mkv"), to: target)
        let link = dir.appendingPathComponent("link.mkv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let model = play(link, engine: .automatic)
        XCTAssertEqual(model.status, .ready)
        model.shutdown()
    }

    func testAFileDeletedOrRenamedWhilePlayingKeepsPlayingAndSeeking() throws {
        let dir = try scratch()
        for ext in ["mkv", "mp4"] {
            let url = dir.appendingPathComponent("vanishing.\(ext)")
            try FileManager.default.copyItem(at: fixture("pattern-h264-aac.\(ext)"), to: url)
            let model = play(url, engine: .automatic)
            XCTAssertEqual(model.status, .ready, ext)
            try FileManager.default.moveItem(at: url, to: dir.appendingPathComponent("renamed.\(ext)"))
            try FileManager.default.removeItem(at: dir.appendingPathComponent("renamed.\(ext)"))
            model.seek(to: 0.5)
            let start = model.currentTime
            spin(3) { model.currentTime > start + 0.3 }
            XCTAssertGreaterThan(model.currentTime, start + 0.2, "\(ext): stopped when the file disappeared")
            if case .failed = model.status { XCTFail("\(ext): reported a failure when the file disappeared") }
            model.shutdown()
        }
    }

    func test500DroppedFilesBecomeOnePlaylistQuickly() throws {
        let dir = try scratch()
        let urls = (0..<500).map { dir.appendingPathComponent(String(format: "episode %03d.mkv", $0)) }
        for u in urls { try Data().write(to: u) }
        let started = Date()
        let plan = WindowManager.dropPlan(for: urls, windowHasMedia: true)
        XCTAssertEqual(plan?.media.count, 500)
        let model = PlayerModel(preferences: makePrefs())
        model.open(urls[0], playlist: .explicit(urls))
        XCTAssertEqual(model.playlist.items.count, 500)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        model.shutdown()
    }
}

/// Info.plist document types versus what the engines accept.
final class BugHunt16DocumentTypeTests: XCTestCase {
    private var plist: [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        return (try? PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)) as? [String: Any] ?? [:]
    }

    /// True when Finder would offer Reel for the extension: a document type lists it, or lists a content type it belongs to.
    private func claimed(_ ext: String) -> Bool {
        let types = plist["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        if types.contains(where: { ($0["CFBundleTypeExtensions"] as? [String])?.contains(ext) == true }) { return true }
        let ids = Set(types.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] })
        for decl in plist["UTImportedTypeDeclarations"] as? [[String: Any]] ?? [] {
            let exts = (decl["UTTypeTagSpecification"] as? [String: Any])?["public.filename-extension"] as? [String] ?? []
            if exts.contains(ext), ids.contains(decl["UTTypeIdentifier"] as? String ?? "") { return true }
        }
        if let type = UTType(filenameExtension: ext), !type.isDynamic {
            return ids.contains { UTType($0).map { type.conforms(to: $0) } ?? false }
        }
        return false
    }

    func testEveryPlayableExtensionIsClaimed() {
        let missing = (MediaTypes.video + MediaTypes.audio).filter { !claimed($0) }
        XCTAssertEqual(missing, [], "Finder's Open With and the Dock icon do not know these playable extensions")
    }

    func testEverySubtitleExtensionIsClaimed() {
        let missing = MediaTypes.subtitles.filter { !claimed($0) }.sorted()
        XCTAssertEqual(missing, [], "subtitle extensions Reel loads but Finder does not offer it for")
    }

    func testNothingIsClaimedThatCannotPlay() {
        let known = Set(MediaTypes.video + MediaTypes.audio + MediaTypes.subtitles + Array(PlaylistFormat.extensions) + DiscDetector.imageExtensions + ["cue"])   // playlist files open through File > Open Playlist; a CUE sheet opens its album file (openCueSheetIfNeeded)
        for type in plist["CFBundleDocumentTypes"] as? [[String: Any]] ?? [] {
            for ext in type["CFBundleTypeExtensions"] as? [String] ?? [] { XCTAssertTrue(known.contains(ext), "claims .\(ext), which Reel does not open") }
        }
        for decl in plist["UTImportedTypeDeclarations"] as? [[String: Any]] ?? [] {
            for ext in (decl["UTTypeTagSpecification"] as? [String: Any])?["public.filename-extension"] as? [String] ?? [] {
                XCTAssertTrue(known.contains(ext), "declares .\(ext), which Reel does not open")
            }
        }
    }
}

/// Help ▸ What's New against the real CHANGELOG.md.
final class BugHunt16WhatsNewTests: XCTestCase {
    func testRealChangelogListsEveryVersionNewestFirstWithoutMarkdown() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CHANGELOG.md")
        let text = try String(contentsOf: url, encoding: .utf8)
        let headings = text.components(separatedBy: "\n").filter { $0.hasPrefix("## ") && !$0.contains("Unreleased") }
        let entries = Changelog.parse(text)
        XCTAssertEqual(entries.count, headings.count, "a version in CHANGELOG.md is missing from What's New")
        XCTAssertEqual(entries.first?.version, headings.first.map { String($0.dropFirst(3)).split(separator: " ").first.map(String.init) ?? "" }, "the newest heading comes first")
        XCTAssertEqual(entries.last?.version, "0.1.0")
        let numbers = entries.map { $0.version.split(separator: ".").compactMap { Int($0) } }
        XCTAssertEqual(numbers, numbers.sorted { $0.lexicographicallyPrecedes($1) }.reversed(), "not newest first")
        for e in entries {
            XCTAssertFalse(e.lines.isEmpty, "\(e.version) has no lines")
            XCTAssertTrue(e.date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil, "\(e.version) date '\(e.date)'")
            for line in e.lines {
                XCTAssertFalse(line.hasPrefix("- ") || line.hasPrefix("#") || line.contains("**") || line.contains("`"), "raw markdown in \(e.version): \(line)")
            }
        }
        XCTAssertEqual(Changelog.parse("# Reel changelog\n\n## Unreleased\n\n## 0.1.1 — 2026-12-14\n\n- One.\n").map(\.version), ["0.1.1"])
        XCTAssertEqual(Changelog.parse("## Unreleased\n- not shipped yet\n").count, 0)
    }
}
