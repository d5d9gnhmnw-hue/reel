import AVFoundation
import CoreMedia
import SwiftUI
import XCTest
@testable import Reel

/// Round 24 (0.1.28 work): what round 23 left undriven.

// MARK: - Audio priming on MPEG-TS and FLV

@MainActor
final class BugHunt24PrimerTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }
    private let events = Events()

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func mpegTS() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("bh24-gop15.ts", ["-c:v", "mpeg2video", "-g", "15", "-bf", "0", "-b:v", "1M", "-pix_fmt", "yuv420p", "-c:a", "mp2"], seconds: 20)
    }

    private func flv() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("bh24-gop15.flv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-keyint_min", "15", "-sc_threshold", "0", "-c:a", "aac"], seconds: 20)
    }

    private func engine(_ url: URL) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.delegate = events
        e.load()
        spin(6) { e.diagnostics.audioBuffers > 0 }
        return e
    }

    private func check(_ url: URL, label: String) throws {
        let e = try engine(url)
        XCTAssertGreaterThan(e.diagnostics.audioBuffers, 0, "\(label): sound starts")
        for delay in [0.0, 2.0, 5.0] {
            e.audioDelay = delay
            e.play()
            spin(3) { e.currentTime > 1.0 }
            var worstGap = 0.0, worstStale = 0.0, worstResume = 0.0, worstHole = 0.0
            for target in [8.3, 12.6, 9.05] {
                e.seek(to: target)
                let started = Date()
                spin(5) { e.currentTime > target + 0.15 }
                worstResume = max(worstResume, Date().timeIntervalSince(started))
                spin(5) { e.firstAudioTimestamp != nil }
                let first = try XCTUnwrap(e.firstAudioTimestamp, "\(label) delay \(delay): sound after the seek")
                worstGap = max(worstGap, first - target)
                worstStale = max(worstStale, target - first)   // sound from before the target
                spin(1.5)
                worstHole = max(worstHole, e.audioPlacement?.largestGap ?? 0)
            }
            print("BH24 \(label) delay \(delay): worst first-sound gap \(String(format: "%.3f", worstGap)) s, stale \(String(format: "%.3f", worstStale)) s, resume \(String(format: "%.3f", worstResume)) s, hole \(String(format: "%.3f", worstHole)) s, primers \(e.audioPrimersStarted)")
            XCTAssertLessThan(worstGap, 0.12, "\(label) delay \(delay): sound starts at the seek target")
            XCTAssertLessThan(worstStale, 0.12, "\(label) delay \(delay): no sound from before the target")
            XCTAssertLessThan(worstResume, 1.5, "\(label) delay \(delay): the picture resumes within 1.5 s")
            XCTAssertLessThan(worstHole, 0.05, "\(label) delay \(delay): no hole in the sound")
        }
        e.shutdown()
    }

    func testMpegTransportStreamWithALargeAudioDelaySeeksWithoutSilenceOrStaleSound() throws { try check(try mpegTS(), label: "ts") }
    func testFlvWithALargeAudioDelaySeeksWithoutSilenceOrStaleSound() throws { try check(try flv(), label: "flv") }
}

// MARK: - Plain-letter shortcuts while a text field has focus

@MainActor
final class BugHunt24KeysTests: XCTestCase {
    final class Counter: NSObject { var hits = 0; @objc func hit(_ sender: Any?) { hits += 1 } }

    /// The Open URL sheet is an alert with a text field. Every bare-key shortcut of the menu bar (as the real key path, `NSApp.sendEvent`,
    /// delivers it) must type into the field and fire nothing.
    func testEveryBareKeyTypesIntoTheOpenURLFieldAndFiresNoMenuItem() throws {
        let app = NSApplication.shared
        let counter = Counter()
        let menu = NSMenu()
        let top = NSMenuItem(); menu.addItem(top)
        let sub = NSMenu(title: "T"); top.submenu = sub
        let keys = ["k", "a", "s", "m", "f", "z", "x", ",", ".", "[", "]", "\\", " "]
        for key in keys {
            let item = NSMenuItem(title: "Key \(key)", action: #selector(Counter.hit(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = []
            item.target = counter
            sub.addItem(item)
        }
        app.mainMenu = menu
        let alert = NSAlert()
        alert.messageText = "Open URL"
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.layout()
        let window = alert.window
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
        for (i, key) in keys.enumerated() {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(i))!
            app.sendEvent(event)
        }
        XCTAssertEqual(counter.hits, 0, "no menu item fired while typing")
        XCTAssertEqual(field.currentEditor()?.string, keys.joined(), "every key was typed")
        window.orderOut(nil)
    }

    /// A menu item's `.disabled(!keysFree)` is what keeps a bare key away from the video while a sheet is up. Every shortcut without a
    /// modifier in the menu bar sources must sit under it (its own `.disabled`, or the `Menu` around it).
    func testEveryBareKeyShortcutIsDisabledWhileASheetIsUp() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = ["Commands.swift", "TimingMenus.swift"].map { root.appendingPathComponent("Sources/Reel/App/\($0)") }
        var unguarded: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains(".keyboardShortcut(") && line.contains("modifiers: []") {
                // The guard is within the next two lines, or on the enclosing Menu (after the closing brace of Speed's group).
                var near = lines[(i + 1)..<min(lines.count, i + 3)].joined(separator: " ")
                if !near.contains("keysFree"), line.contains("\"[\"") || line.contains("\"]\"") || line.contains("\"\\\\\"") {
                    near = lines[(i + 1)..<min(lines.count, i + 14)].joined(separator: " ")
                }
                if !near.contains("keysFree"), !near.contains("enabled") { unguarded.append("\(file.lastPathComponent):\(i + 1) \(line.trimmingCharacters(in: .whitespaces))") }
            }
        }
        XCTAssertEqual(unguarded, [], "bare-key shortcuts that stay active under a sheet")
    }

    /// The Settings window has no text field at all (switches, pickers and sliders), so there is no field for a bare key to land in; this
    /// keeps that true, because the day one is added the bare keys of the menu need the same protection.
    func testSettingsHasNoTextFields() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Views/SettingsView.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("TextField("), "Settings has a text field: bare-key shortcuts need a guard there")
    }
}

// MARK: - The welcome screen with eight cached cards, and the Continue Watching fixes

@MainActor
final class BugHunt24WelcomeTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.002)) }
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, Bool)] = []
        func add(_ op: String) { lock.lock(); items.append((op, Thread.isMainThread)); lock.unlock() }
        var all: [(String, Bool)] { lock.lock(); defer { lock.unlock() }; return items }
    }

    @MainActor private final class Ticker {
        var last = Date(), worst = 0.0
        var timer: Timer?
        init() {
            timer = Timer(timeInterval: 0.001, repeats: true) { [unowned self] _ in
                MainActor.assumeIsolated { let now = Date(); worst = max(worst, now.timeIntervalSince(last)); last = now }
            }
            RunLoop.main.add(timer!, forMode: .common)
        }
        func stop() -> Double {
            timer?.invalidate()
            worst = max(worst, Date().timeIntervalSince(last))
            return worst
        }
    }

    /// The longest time the main run loop went without turning while `body` ran (a ticker every millisecond).
    private func worstStall(while body: () -> Void) -> Double {
        var last = Date(), worst = 0.0
        let timer = Timer(timeInterval: 0.001, repeats: true) { _ in
            let now = Date(); worst = max(worst, now.timeIntervalSince(last)); last = now
        }
        RunLoop.main.add(timer, forMode: .common)
        body()
        timer.invalidate()
        worst = max(worst, Date().timeIntervalSince(last))   // a stall that ended with the body
        return worst
    }

    private func video() throws -> (URL, Double) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let v = try Fixtures.make("bh24-welcome.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        return (v, try MediaProbe.probe(v).duration)
    }

    /// Eight cards whose pictures are already cached: the first layout is quick, the main thread never touches the cache folder, and the
    /// main run loop never stops for long while the pictures arrive.
    func testEightCachedCardsLaunchQuicklyAndNeverTouchTheDiskOnTheMainThread() async throws {
        let locked = ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false
        print("BH24 screen locked: \(locked)")
        let (v, length) = try video()
        let prefs = Preferences(defaults: MemoryDefaults())
        var items: [ContinueWatchingItem] = []
        for i in 0..<8 {
            let copy = Fixtures.dir.appendingPathComponent("bh24-card-\(i).mp4")
            if !FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.copyItem(at: v, to: copy) }
            prefs.savePosition(length * (0.3 + 0.05 * Double(i)), for: copy, duration: length)
            items.append(ContinueWatchingItem(url: copy, position: length * (0.3 + 0.05 * Double(i)), duration: length))
        }
        // The pictures a previous launch left behind, in the folder the welcome screen itself uses.
        let thumbs = ContinueWatchingThumbnails(directory: ContinueWatchingThumbnails.defaultDirectory)
        for item in items { _ = await thumbs.image(for: item) }
        XCTAssertEqual(items.filter { thumbs.cached(for: $0) != nil }.count, 8, "all eight pictures are on disk")

        let sink = Sink()
        ContinueWatchingThumbnails.diskObserver = { sink.add($0) }
        defer { ContinueWatchingThumbnails.diskObserver = nil }
        let m = PlayerModel(preferences: prefs)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let ticker = Ticker()
        let started = Date()
        let host = NSHostingView(rootView: WelcomeView(model: m).frame(width: 960, height: 600))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let firstLayout = Date().timeIntervalSince(started)
        // A window hosted in a test run never sends onAppear, so the refresh the view makes there is made by the same store, here.
        let store = ContinueWatchingStore(preferences: m.preferences)
        await store.refreshAndWait()
        for _ in 0..<60 where items.contains(where: { store.picture(for: $0) == nil && prefs.savedPosition(for: $0.url) != nil }) { try await Task.sleep(for: .milliseconds(100)) }
        let stall = ticker.stop()
        XCTAssertEqual(store.items.count, 8)
        XCTAssertEqual(items.filter { store.picture(for: $0) != nil }.count, 8, "all eight have their pictures")
        store.stop()
        print("BH24 welcome 8 cached cards: first layout \(Int(firstLayout * 1000)) ms, worst main-loop stall \(Int(stall * 1000)) ms, disk operations \(sink.all.map { "\($0.0)\($0.1 ? "@main" : "")" }.joined(separator: ","))")
        XCTAssertLessThan(firstLayout, 0.5)
        XCTAssertLessThan(stall, 0.25, "the main run loop never stops for long")
        let reads = sink.all.filter { $0.0 == "read" }
        XCTAssertGreaterThanOrEqual(reads.count, 8, "the cached pictures were read")
        XCTAssertEqual(sink.all.filter { $0.1 }.map(\.0), [], "no cache disk operation on the main thread")
        window.orderOut(nil)
    }

    /// A card whose file is gone drops its picture; that unlink must not happen on the main thread either.
    func testRemovingTheStalePictureOfAGoneFileIsNotDoneOnTheMainThread() async throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bh24-gone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let gone = URL(fileURLWithPath: "/videos/Gone.mkv")
        prefs.savePosition(600, for: gone, duration: 3000)
        let sink = Sink()
        ContinueWatchingThumbnails.diskObserver = { sink.add($0) }
        defer { ContinueWatchingThumbnails.diskObserver = nil }
        let store = ContinueWatchingStore(preferences: prefs, thumbnails: ContinueWatchingThumbnails(directory: dir), checkTimeout: 1) { _ in false }
        await store.refreshAndWait()
        spin(0.3)
        XCTAssertTrue(sink.all.contains { $0.0 == "remove" }, "the stale picture is removed")
        XCTAssertEqual(sink.all.filter { $0.1 }.map(\.0), [], "and not on the main thread")
        store.stop()
    }

    /// The 0.1.27 hung-volume fix against what came before. Before: the existence checks ran one after another on the main thread, so
    /// a volume that stopped answering stalled the window for its whole delay, once per file. Now the main run loop keeps turning, the
    /// refresh returns at once, and the cards that answered are there after the limit.
    func testAHungVolumeStallsTheOldWayAndNotTheNewWay() async throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let slow = 0.4
        let paths = (0..<6).map { URL(fileURLWithPath: "/Volumes/Dead/Show \($0).mkv") } + [URL(fileURLWithPath: "/videos/Fine.mkv")]
        for (i, url) in paths.enumerated() { prefs.savePosition(600 + Double(i), for: url, duration: 3000) }
        let checker: @Sendable (URL) -> Bool = { url in
            if url.path.hasPrefix("/Volumes/Dead") { Thread.sleep(forTimeInterval: slow) }
            return true
        }
        // The old behavior: the same checks, in line, on the main thread.
        let oldStall = worstStall {
            _ = ContinueWatching.items(points: prefs.resumePoints(), duration: { prefs.savedDuration(for: $0) }, exists: checker, hidden: { _, _ in false })
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bh24-hung-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ContinueWatchingStore(preferences: prefs, thumbnails: ContinueWatchingThumbnails(directory: dir), checkTimeout: 0.2, fileExists: checker)
        var returned = 0.0
        let newStall = worstStall {
            let started = Date()
            store.refresh()
            returned = Date().timeIntervalSince(started)
            spin(0.6)
        }
        print("BH24 hung volume: old way stalled \(Int(oldStall * 1000)) ms, new way refresh returned in \(Int(returned * 1000)) ms and stalled \(Int(newStall * 1000)) ms")
        XCTAssertGreaterThan(oldStall, slow * 5, "the old, in-line check froze the main thread for the sum of the delays")
        XCTAssertLessThan(returned, 0.05)
        XCTAssertLessThan(newStall, 0.1, "the main run loop keeps turning")
        await store.refreshAndWait()
        XCTAssertEqual(store.items.map(\.url.lastPathComponent), ["Fine.mkv"], "only the file that answered shows")
        store.stop()
    }
}
