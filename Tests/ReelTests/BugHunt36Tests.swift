import AVFoundation
import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Round 36 (0.1.40 work): the display-layer hand-over added in 0.1.39 (a file change waits for the old layer to be cleared).
@MainActor
class BugHunt36PoolCase: BugHunt35Case {
    /// Makes the first picture clearing after `arm()` hang until `release()`; later ones pass at once.
    @MainActor
    final class StuckClear {
        private var armed = false, held = false, taken = false
        func arm() { armed = true; held = true; taken = false }
        func release() { held = false }
        func install() {
            HybridEngine.clearHook = { [self] in
                let mine = armed && !taken
                if mine { taken = true }
                guard mine else { return }
                while held { try? await Task.sleep(for: .milliseconds(5)) }
            }
        }
    }

    override func tearDown() async throws {
        HybridEngine.clearHook = nil
        try await super.tearDown()
    }

    /// Seconds from `open` until the model has an engine (nil when it never did).
    func timeToEngine(_ model: PlayerModel, open url: URL, timeout: Double = 5) -> Double? {
        let start = Date()
        model.open(url, autoplay: false)
        spin(timeout) { model.engine != nil }
        return model.engine == nil ? nil : Date().timeIntervalSince(start)
    }
}

@MainActor
final class BugHunt36StuckClearTests: BugHunt36PoolCase {
    /// A clearing that never ends costs the next file one second, once. Every later file used to wait the full second again.
    func testAStuckClearingDelaysOnlyTheNextFile() throws {
        let a = try clip("bh36-a.mkv", seconds: 3), b = try clip("bh36-b.mkv", seconds: 3), c = try clip("bh36-c.mkv", seconds: 3)
        let stuck = StuckClear(); stuck.install()
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { stuck.release(); controller.window?.close() }
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        stuck.arm()
        let pool = DisplayLayerPool.shared
        let layers = pool.created
        let first = timeToEngine(model, open: b)
        XCTAssertNotNil(first, "the file did not open while a clearing never finished")
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        let second = timeToEngine(model, open: c)
        XCTAssertNotNil(second)
        XCTAssertLessThan(second ?? 99, 0.6, "a clearing that was given up on delayed the following file again (\(second ?? -1) s; the first took \(first ?? -1) s)")
        XCTAssertGreaterThan(pool.created, layers, "the fallback should have made a second layer")
    }

    /// One window's stuck clearing must not delay a different window's file.
    func testAStuckClearingInOneWindowDoesNotDelayAnother() throws {
        let a = try clip("bh36-w1.mkv", seconds: 3), b = try clip("bh36-w2.mkv", seconds: 3)
        let stuck = StuckClear(); stuck.install()
        let one = PlayerModel(preferences: makePrefs()), two = PlayerModel(preferences: makePrefs())
        one.isMuted = true; two.isMuted = true
        let w1 = window(one), w2 = window(two)
        defer { stuck.release(); w1.window?.close(); w2.window?.close() }
        one.open(a, autoplay: false)
        spin(10) { one.status == .ready }
        stuck.arm()
        one.close()
        let t = timeToEngine(two, open: b)
        XCTAssertNotNil(t)
        XCTAssertLessThan(t ?? 99, 0.6, "the second window waited \(t ?? -1) s for the first window's layer")
    }
}

@MainActor
final class BugHunt36HandOverTests: BugHunt36PoolCase {
    /// A layer whose clearing was given up on is never handed out later, even when its clearing finally ends.
    func testAnAbandonedLayerIsNeverReused() throws {
        let a = try clip("bh36-ab-a.mkv", seconds: 3), b = try clip("bh36-ab-b.mkv", seconds: 3)
        let stuck = StuckClear(); stuck.install()
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { stuck.release(); controller.window?.close() }
        let pool = DisplayLayerPool.shared
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        stuck.arm()
        _ = timeToEngine(model, open: b)
        spin(10) { model.status == .ready }
        stuck.release()
        spin(1) { pool.pendingReleases == 0 }
        spin(0.2)
        XCTAssertEqual(pool.freeCount, 0, "a layer whose clearing was abandoned went back into the pool")
        model.close()
        spin(2) { pool.freeCount == 1 }
        XCTAssertEqual(pool.freeCount, 1, "the working layer was not handed back")
    }

    /// The third file asked for during the wait wins; the second never gets an engine and nothing is left running.
    func testTheLastRequestDuringTheWaitWins() throws {
        let a = try clip("bh36-l-a.mkv", seconds: 3), b = try clip("bh36-l-b.mkv", seconds: 3), c = try clip("bh36-l-c.mkv", seconds: 3)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        var held = true
        HybridEngine.clearHook = { while held { try? await Task.sleep(for: .milliseconds(5)) } }
        defer { held = false }
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        let before = DisplayLayerPool.shared.created
        model.open(b, autoplay: false)
        spin(0.3) { model.engine != nil }
        XCTAssertNil(model.engine)
        model.open(c, autoplay: false)
        spin(0.3) { model.engine != nil }
        XCTAssertNil(model.engine, "the third file did not wait for the clearing")
        held = false
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.url, c)
        XCTAssertEqual(model.status, .ready)
        spin(0.5)
        XCTAssertEqual(model.url, c, "the dropped request came back")
        XCTAssertEqual(DisplayLayerPool.shared.created, before)
    }

    /// A window closed during the wait never starts the file.
    func testClosingDuringTheWaitStartsNothing() throws {
        let a = try clip("bh36-c-a.mkv", seconds: 3), b = try clip("bh36-c-b.mkv", seconds: 3)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        var held = true
        HybridEngine.clearHook = { while held { try? await Task.sleep(for: .milliseconds(5)) } }
        defer { held = false }
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        model.open(b, autoplay: true)
        spin(0.3) { model.engine != nil }
        XCTAssertNil(model.engine)
        controller.window?.close()
        held = false
        spin(1.5)
        XCTAssertNil(model.engine, "a closed window started a video")
        XCTAssertFalse(model.isPlaying)
    }

    /// The native engine does not use the pool, so a clearing in progress never delays it.
    func testTheNativeEngineDoesNotWait() throws {
        let a = try clip("bh36-n-a.mkv", seconds: 3), b = try clip("bh36-n-b.mp4", seconds: 3)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        var held = true
        HybridEngine.clearHook = { while held { try? await Task.sleep(for: .milliseconds(5)) } }
        defer { held = false }
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        let t = timeToEngine(model, open: b)
        XCTAssertNotNil(t)
        XCTAssertLessThan(t ?? 99, 0.5, "a native file waited \(t ?? -1) s for the extended engine's layer")
        XCTAssertEqual(model.engineKind, .native)
    }

    /// Two windows changing files at once each wait only for their own clearing.
    func testTwoWindowsChangingFilesAtOnce() throws {
        let a = try clip("bh36-t-a.mkv", seconds: 4), b = try clip("bh36-t-b.mkv", seconds: 4)
        let one = PlayerModel(preferences: makePrefs()), two = PlayerModel(preferences: makePrefs())
        one.isMuted = true; two.isMuted = true
        let w1 = window(one), w2 = window(two)
        defer { w1.window?.close(); w2.window?.close() }
        one.open(a, autoplay: true); two.open(b, autoplay: true)
        spin(10) { one.status == .ready && two.status == .ready }
        var worst = 0.0
        for round in 0..<6 {
            let start = Date()
            one.open(round % 2 == 0 ? b : a, autoplay: true)
            two.open(round % 2 == 0 ? a : b, autoplay: true)
            spin(5) { one.engine != nil && two.engine != nil }
            worst = max(worst, Date().timeIntervalSince(start))
            spin(5) { one.status == .ready && two.status == .ready }
            XCTAssertNotNil(one.engine); XCTAssertNotNil(two.engine)
        }
        XCTAssertLessThan(worst, 0.8, "a file change took \(worst) s with two windows")
    }
}

/// Open latency of a file change (REEL_LATENCY_TABLE=1 prints the table; otherwise this does nothing). The numbers are milliseconds
/// from `open` to the first frame handed to the renderer, over 50 changes, with the wait for the old layer on and off (off = the 0.1.38 path).
@MainActor
final class BugHunt36LatencyTests: BugHunt36PoolCase {
    func testOpenLatencyTable() throws {
        guard ProcessInfo.processInfo.environment["REEL_LATENCY_TABLE"] == "1" else { return }
        let rows: [(String, [String], EngineSelector.Mode)] = [
            ("MKV HEVC 10-bit", ["pattern-hevc10-ac3-vorbis.mkv", "hlg.mkv"], .automatic),
            ("MKV same file reopened", ["pattern-hevc10-ac3-vorbis.mkv", "pattern-hevc10-ac3-vorbis.mkv"], .automatic),
            ("MP4 H.264 (extended engine forced)", ["pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"], .extended),
            ("MP4 H.264 (automatic, native)", ["pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"], .automatic),
            ("TS MPEG-2", ["pattern-mpeg2-mp2.ts", "interlaced-mpeg2-tff.ts"], .automatic),
            ("HDR10 MKV", ["hdr10-pq.mkv", "hdr10-tagged.mkv"], .automatic),
            ("Dolby Vision MKV", ["dv-p81-rpu.mkv", "dv-p84-rpu.mkv"], .automatic),
        ]
        var lines: [String] = []
        for (name, files, mode) in rows {
            for waits in [false, true] {
                DisplayLayerPool.waitsForRelease = waits
                let prefs = makePrefs(); prefs.engineMode = mode
                let model = PlayerModel(preferences: prefs)
                model.isMuted = true
                let controller = window(model)
                var times: [Double] = [], misses = 0
                let layers = DisplayLayerPool.shared.created
                for i in 0..<50 {
                    let url = fixture(files[i % 2])
                    let start = Date()
                    model.open(url, autoplay: true)
                    spin(8) {
                        if let hybrid = model.engine as? HybridEngine { return hybrid.diagnostics.videoFrames > 0 }
                        return model.status == .ready
                    }
                    let ok = model.status == .ready || ((model.engine as? HybridEngine)?.diagnostics.videoFrames ?? 0) > 0
                    if ok { times.append(Date().timeIntervalSince(start) * 1000) } else { misses += 1 }
                    spin(0.15)
                }
                controller.window?.close()
                spin(0.3)
                let sorted = times.sorted()
                let median = sorted.isEmpty ? -1 : sorted[sorted.count / 2]
                let p95 = sorted.isEmpty ? -1 : sorted[Int(Double(sorted.count - 1) * 0.95)]
                lines.append(String(format: "LATENCY | %@ | wait %@ | median %.0f ms | p95 %.0f ms | worst %.0f ms | misses %d | layers made %d",
                                    name, waits ? "on " : "off", median, p95, sorted.last ?? -1, misses, DisplayLayerPool.shared.created - layers))
            }
        }
        DisplayLayerPool.waitsForRelease = true
        let d = DisplayLayerPool.shared.clearDurations.sorted()
        lines.append(String(format: "CLEAR | %d clearings | median %.1f ms | worst %.1f ms", d.count, (d.isEmpty ? 0 : d[d.count / 2]) * 1000, (d.last ?? 0) * 1000))
        print(lines.joined(separator: "\n"))
    }
}

/// The 120-second dv soak at seed 3240 (tools/stress.sh with REEL_STRESS_SEED=3190) failed on "a decoder context outlived its file" in both the
/// installed 0.1.39 and the debug build: the two workers it counted were the hover-preview decoder, which lives as long as the file is open.
@MainActor
final class BugHunt36PreviewDecoderTests: BugHunt36PoolCase {
    func testThePreviewDecoderHoldsTwoWorkersAndFreesThemWithTheProvider() throws {
        func decoderWorkers() -> Int { ThreadProbe.census().byName.filter { $0.key.hasPrefix("av:") }.values.reduce(0, +) }
        let base = decoderWorkers()
        var provider: ThumbnailProvider? = ThumbnailProvider(url: fixture("dv-p81-rpu.mkv"), info: nil, engine: .extended, duration: 10)
        XCTAssertNotNil(provider)
        XCTAssertEqual(provider?.decoderWorkers, 0, "workers are counted before the first preview")
        var shown = 0
        provider?.request(at: 1.0) { _ in shown += 1 }
        spin(10) { shown > 0 }
        XCTAssertGreaterThan(shown, 0)
        XCTAssertEqual(provider?.decoderWorkers, FFmpegFrameGenerator.decoderWorkers)
        XCTAssertEqual(decoderWorkers() - base, FFmpegFrameGenerator.decoderWorkers, "the preview decoder's threads are not the ones the soak is told about")
        provider?.shutdown()
        provider = nil
        XCTAssertTrue(ThreadProbe.settle { decoderWorkers() <= base }, "the preview decoder's threads outlived its provider: \(ThreadProbe.census().description)")
    }
}

/// Every kind of failed open says the right thing in plain words (0.1.39's card), and Open Another works from the card.
@MainActor
final class BugHunt36FailedOpenTests: BugHunt36PoolCase {
    func failure(of model: PlayerModel, _ url: URL) -> (url: String, text: String)? {
        model.open(url, autoplay: true)
        spin(15) { if case .failed = model.status { return true }; return false }
        guard case .failed(let message) = model.status else { return (model.url?.lastPathComponent ?? "-", "status \(model.status)") }
        return (model.url?.lastPathComponent ?? "-", FailureWording.plain(for: message, fileExists: !url.isFileURL || FileManager.default.fileExists(atPath: url.path)) + " | " + message)
    }

    /// A subtitle file (or any file with no picture and no sound) opened as a video used to say "ready" and leave a dead window.
    func testASubtitleOpenedAsAVideoIsRefusedWithAReason() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("bh36-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let srt = work.appendingPathComponent("just-subtitles.mkv")
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: srt, atomically: true, encoding: .utf8)
        let model = PlayerModel(preferences: makePrefs())
        model.open(srt, autoplay: true)
        spin(15) { if case .failed = model.status { return true }; return false }
        guard case .failed(let message) = model.status else { return XCTFail("a file with no picture and no sound ended as \(model.status)") }
        XCTAssertTrue(FailureWording.plain(for: message, fileExists: true).contains("does not recognize"), message)
    }

    /// A text file named like a video: AVFoundation's own "Cannot Open" reached the card as the generic sentence.
    func testAnUnsupportedFileSaysItIsNotRecognized() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("bh36-fail2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let bad = work.appendingPathComponent("not-a-video.mkv")
        try Data("this is plain text, not a video".utf8).write(to: bad)
        let model = PlayerModel(preferences: makePrefs())
        guard let result = failure(of: model, bad) else { return XCTFail() }
        XCTAssertTrue(result.text.contains("does not recognize"), result.text)
        XCTAssertTrue(FailureWording.plain(for: "Cannot Open", fileExists: true).contains("does not recognize"))
    }

    /// A server that cannot be reached is not "the file is not there any more".
    func testAnUnreachableServerSaysSo() {
        for message in ["Could not connect to the server.", "The request timed out.", "The Internet connection appears to be offline.", "Connection to tcp://127.0.0.1:9 failed: Connection refused"] {
            let text = FailureWording.plain(for: message, fileExists: true, isRemote: true)
            XCTAssertTrue(text.contains("could not reach the server"), "\(message) -> \(text)")
        }
        XCTAssertFalse(FailureWording.plain(for: "Could not connect to the server.", fileExists: true, isRemote: false).contains("reach the server"))
    }

    /// Open Another… on the failed card used to leave the card's window behind and open the next file in a new one.
    func testOpenAnotherReusesTheWindowThatShowsTheFailureCard() throws {
        let good = try clip("bh36-reuse.mkv", seconds: 2)
        let manager = WindowManager.shared
        let controller = manager.newWindow()
        controller.window?.orderBack(nil)
        let before = manager.controllers.count
        defer { manager.controllers.map { $0 }.forEach { $0.window?.close() } }
        controller.model.open(URL(fileURLWithPath: "/nonexistent/bh36-gone.mkv"), autoplay: true)
        spin(10) { if case .failed = controller.model.status { return true }; return false }
        guard case .failed = controller.model.status else { return XCTFail("the missing file did not fail") }
        manager.current = controller.model
        manager.open([good])
        spin(10) { controller.model.status == .ready }
        XCTAssertEqual(manager.controllers.count, before, "the failed window was left behind and a second one opened")
        XCTAssertEqual(controller.model.url?.lastPathComponent, good.lastPathComponent)
        XCTAssertEqual(controller.model.status, .ready)
    }

    /// A file that could not be opened is not added to Open Recent (clicking it there would only fail again); one that plays is.
    func testOnlyFilesThatOpenGoToOpenRecent() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("bh36-recent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let bad = work.appendingPathComponent("not-a-video.mkv")
        try Data("this is plain text, not a video".utf8).write(to: bad)
        let good = try clip("bh36-recent-good.mkv", seconds: 2)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        model.open(bad, autoplay: false)
        spin(10) { if case .failed = model.status { return true }; return false }
        XCTAssertFalse(RecentFiles.shared.urls.contains(bad), "a file that failed to open is in Open Recent")
        model.open(good, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(RecentFiles.shared.urls.first, good)
        model.close()
    }
}

/// The accessibility checks of the dump's new scenes that run on a locked screen, where the launched-binary dump cannot read the tree (SwiftUI
/// builds its accessibility tree only for a client, so an unshown view has none to read in this process). Every picture-only control and every
/// symbol image in these views must be named or hidden from VoiceOver, read from the source the way the HDR-style tests read it.
@MainActor
final class BugHunt36AccessibilityTests: XCTestCase {
    static let files = ["KeyboardShortcutsView", "GoToTimeSheet", "SyncSubtitlesSheet", "GenerateSubtitlesSheet", "TranslateSubtitlesSheet", "WhatsNewView", "PlayerRootView", "Scrubber", "ControlsOverlay"]

    func testEverySymbolImageInTheNewViewsIsNamedOrHidden() throws {
        var problems: [String] = []
        for name in Self.files {
            let url = ReelSources.folder.appendingPathComponent("Views/\(name).swift")
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("Image(systemName:") && !line.contains("\\(Image(systemName:") {
                // The image's own modifiers, or the enclosing button's or menu's, within the next few lines. A symbol inside a Text is read as its description.
                let window = lines[max(0, index - 2)..<min(lines.count, index + 14)].joined(separator: "\n")
                let named = window.contains("accessibilityHidden") || window.contains("accessibilityLabel") || window.contains("Label(") || window.contains("accessibilityElement")
                if !named { problems.append("\(name).swift:\(index + 1): \(line.trimmingCharacters(in: .whitespaces))") }
            }
        }
        XCTAssertTrue(problems.isEmpty, "symbol images neither named nor hidden:\n" + problems.joined(separator: "\n"))
    }

    func testEveryShortcutRowIsOneNamedElementWithItsKeysSpoken() {
        let rows = ShortcutCatalog.rows(menu: nil, prefs: Preferences(defaults: MemoryDefaults()))
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            XCTAssertFalse(row.accessibilityLabel.contains("⌘") || row.accessibilityLabel.contains("⌥") || row.accessibilityLabel.contains("⇧") || row.accessibilityLabel.contains("⌃"), row.accessibilityLabel)
            XCTAssertTrue(row.accessibilityLabel.hasPrefix(row.action))
        }
        let source = try? String(contentsOf: ReelSources.folder.appendingPathComponent("Views/KeyboardShortcutsView.swift"), encoding: .utf8)
        XCTAssertTrue(source?.contains(".accessibilityElement(children: .ignore)") == true)
        XCTAssertTrue(source?.contains(".accessibilityAddTraits(.isHeader)") == true)
    }

    /// The dump gate must keep its new scenes (they only run when the screen is unlocked).
    func testTheDumpHasTheNewScenes() throws {
        let source = try String(contentsOf: ReelSources.folder.appendingPathComponent("Debug/AccessibilityDump.swift"), encoding: .utf8)
        for scene in ["bookmark markers", "Go to Time sheet", "Add Bookmark with Name sheet", "Generate Subtitles sheet", "Translate Subtitles sheet", "Sync Subtitles sheet (start)",
                      "Sync Subtitles sheet (found)", "Keyboard Shortcuts"] {
            XCTAssertTrue(source.contains(scene), "the accessibility dump lost its scene: \(scene)")
        }
    }
}

/// The Keyboard Shortcuts list against the menu bar the system adds its own items to.
@MainActor
final class BugHunt36ShortcutListTests: XCTestCase {
    func menu(_ build: (NSMenu) -> Void) -> NSMenu {
        let main = NSMenu(title: "Main")
        let app = NSMenuItem(title: "Reel", action: nil, keyEquivalent: ""); app.submenu = NSMenu(title: "Reel"); main.addItem(app)
        build(main)
        return main
    }

    func item(_ title: String, _ key: String, _ flags: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: key)
        i.keyEquivalentModifierMask = flags
        return i
    }

    /// Items macOS puts into every app's menus (full screen, dictation, window tiling, Emoji & Symbols) answer to system keys, some of them
    /// Globe-key combinations the menu reports with a key that is not the one pressed. Listing them taught wrong keys; Services entries belong
    /// to other apps and change with what is installed.
    func testSystemAddedItemsAndServicesAreNotListed() {
        let services = NSMenu(title: "Services")
        services.addItem(item("Open in Some Other App", "o", [.control, .option]))
        let main = menu { main in
            let view = NSMenuItem(title: "View", action: nil, keyEquivalent: ""); view.submenu = NSMenu(title: "View")
            view.submenu?.addItem(item("Zoom In", "+"))
            view.submenu?.addItem(item("Enter Full Screen", "f", [.control, .command]))
            view.submenu?.addItem(item("Exit Full Screen", "f", [.control, .command]))
            main.addItem(view)
            let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""); edit.submenu = NSMenu(title: "Edit")
            edit.submenu?.addItem(item("Copy", "c"))
            edit.submenu?.addItem(item("Start Dictation…", "", []))
            edit.submenu?.addItem(item("Emoji & Symbols", " ", [.command]))
            main.addItem(edit)
            let window = NSMenuItem(title: "Window", action: nil, keyEquivalent: ""); window.submenu = NSMenu(title: "Window")
            window.submenu?.addItem(item("Minimize", "m"))
            window.submenu?.addItem(item("Fill", "f", [.control, .function]))
            window.submenu?.addItem(item("Center", "c", [.control, .function]))
            window.submenu?.addItem(item("Return to Previous Size", "r", [.control, .function]))
            main.addItem(window)
            let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: ""); servicesItem.submenu = services
            main.items[0].submenu?.addItem(servicesItem)
        }
        let saved = NSApplication.shared.servicesMenu
        NSApplication.shared.servicesMenu = services
        defer { NSApplication.shared.servicesMenu = saved }
        let actions = ShortcutCatalog.menuRows(from: main).map(\.action)
        XCTAssertEqual(actions, ["Zoom In", "Copy", "Minimize"], "the list has items the system or other apps own: \(actions)")
    }

    /// Search in symbols, words and accents finds the same rows.
    func testSearchByGlyphWordAndArrow() {
        let rows = [
            ShortcutRow(kind: .menu, group: "Playback", action: "Skip Forward 1 Minute", caps: ["⌥", "⌘", "→"], spoken: "Option Command Right Arrow", dump: "⌥⌘Right"),
            ShortcutRow(kind: .menu, group: "Playback", action: "Play or Pause", caps: ["Space"], spoken: "Space", dump: "Space"),
            ShortcutRow(kind: .menu, group: "File", action: "Café Mode", caps: ["⌘", "K"], spoken: "Command K", dump: "⌘K"),
        ]
        func found(_ q: String) -> [String] { ShortcutCatalog.filter(rows, query: q).map(\.action) }
        XCTAssertEqual(found("→"), ["Skip Forward 1 Minute"])
        XCTAssertEqual(found("right arrow"), ["Skip Forward 1 Minute"])
        XCTAssertEqual(found("⌘"), ["Skip Forward 1 Minute", "Café Mode"])
        XCTAssertEqual(found("cmd"), ["Skip Forward 1 Minute", "Café Mode"])
        XCTAssertEqual(found("command"), ["Skip Forward 1 Minute", "Café Mode"])
        XCTAssertEqual(found("space"), ["Play or Pause"])
        XCTAssertEqual(found("cafe"), ["Café Mode"])
        XCTAssertEqual(found("CAFÉ"), ["Café Mode"])
        XCTAssertEqual(found("zzz"), [])
        XCTAssertEqual(found("   "), rows.map(\.action))
    }

    /// Bookmark entries and Open Recent entries are menu items without keys: never rows, however many there are.
    func testDynamicEntriesWithoutKeysAreNotListed() {
        let main = menu { main in
            let playback = NSMenuItem(title: "Playback", action: nil, keyEquivalent: ""); playback.submenu = NSMenu(title: "Playback")
            let bookmarks = NSMenuItem(title: "Bookmarks", action: nil, keyEquivalent: ""); bookmarks.submenu = NSMenu(title: "Bookmarks")
            bookmarks.submenu?.addItem(item("Add Bookmark", "d"))
            for i in 0..<30 { bookmarks.submenu?.addItem(item("0:\(i):10 - Name \(i)", "", [])) }
            playback.submenu?.addItem(bookmarks)
            main.addItem(playback)
            let file = NSMenuItem(title: "File", action: nil, keyEquivalent: ""); file.submenu = NSMenu(title: "File")
            let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: ""); recent.submenu = NSMenu(title: "Open Recent")
            for i in 0..<10 { recent.submenu?.addItem(item("Movie \(i).mkv", "", [])) }
            file.submenu?.addItem(recent)
            main.addItem(file)
        }
        XCTAssertEqual(ShortcutCatalog.menuRows(from: main).map(\.action), ["Add Bookmark"])
    }
}

@MainActor
final class BugHunt36MenuTests: XCTestCase {
    /// 0.1.39 gave every disabled item a reason, but only the first level of each menu; the commands inside Bookmarks, A–B Loop, Speed and the like had none.
    func testEveryDisabledCommandInsideASubmenuSaysWhy() throws {
        var missing: [String] = []
        for line in try ReelCLI.menus() where ["File", "View", "Playback", "Audio", "Subtitles"].contains(line.menu) && line.depth >= 3 && !line.enabled {
            if line.title.hasPrefix("Audio Delay:") || line.title.hasPrefix("Subtitle Delay:") || line.title.isEmpty { continue }
            if line.tooltip.isEmpty { missing.append(line.path) }
            else {
                XCTAssertLessThan(line.tooltip.count, 80, "\(line.path): the reason is not short")
                XCTAssertFalse(line.tooltip.hasSuffix("."), "\(line.path): \(line.tooltip)")
            }
        }
        XCTAssertTrue(missing.isEmpty, "disabled commands in submenus with no reason: \(missing)")
    }
}

@MainActor
final class BugHunt36WhatsNewTests: XCTestCase {
    /// The whole history (every version of the changelog) opens at once: parsing and the first layout together stay well under a second.
    func testTheWholeHistoryOpensQuickly() throws {
        let start = Date()
        let entries = Changelog.load()
        let parsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(entries.count, 40)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 440), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WhatsNewView(entries: entries))
        host.frame = NSRect(x: 0, y: 0, width: 460, height: 440)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let total = Date().timeIntervalSince(start)
        window.close()
        XCTAssertLessThan(parsed, 0.25, "parsing the changelog took \(parsed) s")
        XCTAssertLessThan(total, 1.0, "opening What's New took \(total) s")
        // Newest first, and the top entry is the version the app says it is once a release is cut (Unreleased lines have no entry yet).
        XCTAssertEqual(entries.first.map { $0.version }, Changelog.newestFirst(entries).first?.version)
    }
}
