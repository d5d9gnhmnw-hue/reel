import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Reel

/// Audit findings 1 (file checks in menus), 2 (At End of Playlist with other windows), 8 (Night Mode in every window), 16 (US spellings).
@MainActor
final class HuntF2AppTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("huntf2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [Bool] = []
        func add(_ main: Bool) { lock.lock(); all.append(main); lock.unlock() }
        var values: [Bool] { lock.lock(); defer { lock.unlock() }; return all }
    }

    // MARK: 1

    func testBuildingTheMenuBarNeverLooksAtARecentDiscOnTheMainThread() throws {
        let disc = try scratch().appendingPathComponent("MOVIE", isDirectory: true)
        try FileManager.default.createDirectory(at: disc.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: disc.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
        RecentDiscs.shared.clear()
        defer { RecentDiscs.shared.clear() }
        RecentDiscs.shared.note(DiscSource(opened: disc, root: disc, origin: .folder, kind: .dvd, name: "MOVIE"), titleURL: nil)
        let seen = Seen()
        RecentDiscs.fileCheckObserver = { seen.add($0) }
        defer { RecentDiscs.fileCheckObserver = nil }
        for _ in 0..<5 { _ = ReelCommands(manager: WindowManager.shared).body }
        spin(1)
        XCTAssertEqual(seen.values.filter { $0 }.count, 0, "disc checks made on the main thread")
    }

    /// The disc of the video that is playing is looked up once per open, not each time the Disc menu is built.
    func testTheDiscMenuDoesNotLookForTheDiscAgain() throws {
        let disc = try scratch().appendingPathComponent("Movie", isDirectory: true)
        try FileManager.default.copyItem(at: X5.fixture("disc/dvd-basic"), to: disc)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(disc, autoplay: false)
        defer { model.shutdown() }
        XCTAssertNotNil(model.discSource)
        try FileManager.default.removeItem(at: disc)
        XCTAssertNotNil(model.discSource, "the menu asked the file system again")
    }

    /// Edit Details in the menu bar: the file is looked at away from the menu, not each time it is built.
    func testTheEditDetailsMenuItemDoesNotLookAtTheFileEachTime() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let made = try Fixtures.make("huntf2-edit.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let file = try scratch().appendingPathComponent("edit.mp4")
        try FileManager.default.copyItem(at: made, to: file)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(file, autoplay: false)
        defer { model.shutdown(); try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        spin(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        let item = MediaInfoActions(model: model, details: nil, showsEditor: .constant(false))
        _ = item.blocked
        spin(5) { item.blocked == nil }
        XCTAssertNil(item.blocked)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        XCTAssertNil(item.blocked, "the menu read the file again")
        XCTAssertNil(EditDetailsMenuItem(model: model).blocked, "the menu read the file again")
    }

    // MARK: 2

    private typealias Window = EndOfPlaylistActionTests.Window

    func testNothingSleepsWhileAnotherWindowIsPlayingOrARecordingRuns() {
        var clock = Date(timeIntervalSince1970: 1000)
        var done: [EndOfPlaylistAction.Action] = []
        let ended = Window(), film = Window()
        film.playing = true
        var recording = false
        let end = EndOfPlaylistAction(now: { clock }, drivesItself: false, perform: { done.append($0) }, isPlaying: { ended.playing || film.playing }, isRecording: { recording })
        end.choose(.sleepMac)
        end.playlistDidEnd(in: ended)
        clock += 31; end.tick()
        XCTAssertEqual(done, [], "another window is playing")
        XCTAssertFalse(end.isCounting)
        XCTAssertEqual(end.action, .sleepMac, "the choice stays for when that one ends")

        film.playing = false
        recording = true
        end.playlistDidEnd(in: film)
        clock += 31; end.tick()
        XCTAssertEqual(done, [], "a recording is running")

        recording = false
        end.playlistDidEnd(in: film)
        XCTAssertTrue(end.isCounting)
        film.playing = false
        ended.playing = true   // something starts during the notice
        clock += 31; end.tick()
        XCTAssertEqual(done, [])
        XCTAssertFalse(end.isCounting)
        XCTAssertEqual(end.action, .sleepMac, "something starting during the notice postpones it; the choice stays")
    }

    /// Nothing ends a second time by itself: what was held back is asked about again once nothing is busy.
    func testAnEndingHeldBackIsAskedAboutAgain() {
        var clock = Date(timeIntervalSince1970: 1000)
        var done: [EndOfPlaylistAction.Action] = []
        var recording = true
        let end = EndOfPlaylistAction(now: { clock }, drivesItself: false, perform: { done.append($0) }, isPlaying: { false }, isRecording: { recording })
        let film = Window()
        end.choose(.sleepMac); end.playlistDidEnd(in: film)
        end.tick()
        XCTAssertFalse(end.isCounting)
        recording = false; end.tick()
        XCTAssertTrue(end.isCounting, "the recording or the other window is done")
        recording = true; end.tick()
        XCTAssertFalse(end.isCounting)
        recording = false; end.tick()
        XCTAssertTrue(end.isCounting, "held back again, asked again")
        clock += 31; end.tick()
        XCTAssertEqual(done, [.sleepMac])
        end.tick()
        XCTAssertFalse(end.isCounting, "once")
    }

    func testAHeldEndingIsForgottenWhenItsWindowMovesOn() {
        var recording = true
        let end = EndOfPlaylistAction(drivesItself: false, perform: { _ in }, isPlaying: { false }, isRecording: { recording })
        let film = Window()
        let forget: [(String, () -> Void)] = [
            ("plays again", { film.playing = true; end.tick(); film.playing = false }),
            ("opens something else", { end.windowMovedOn(film) }),
            ("closes", { end.windowDidClose(film) }),
            ("Do Nothing", { end.choose(.nothing) }),
        ]
        for (what, step) in forget {
            recording = true
            end.choose(.sleepMac); end.playlistDidEnd(in: film)
            recording = false
            step()
            end.tick()
            XCTAssertFalse(end.isCounting, what)
            end.choose(.nothing)
        }
    }

    func testAHeldEndingIsAskedAboutByItself() {
        var recording = true
        let end = EndOfPlaylistAction(perform: { _ in }, isPlaying: { false }, isRecording: { recording })
        let film = Window()
        end.choose(.sleepMac); end.playlistDidEnd(in: film)
        recording = false
        spin(5) { end.isCounting }
        XCTAssertTrue(end.isCounting)
        end.cancel()
    }

    /// A film started later and then paused must not bring back the ending of an earlier one.
    func testAnotherWindowPlayingEndsTheWaitAndKeepsTheChoice() {
        var clock = Date(timeIntervalSince1970: 1000)
        var done: [EndOfPlaylistAction.Action] = []
        var recording = false
        let first = Window(), later = Window()
        let end = EndOfPlaylistAction(now: { clock }, drivesItself: false, perform: { done.append($0) },
                                      isPlaying: { first.playing || later.playing }, isRecording: { recording })
        func pauseTheLaterOne(_ what: String) {
            end.tick()
            later.playing = false
            clock += 7200; end.tick(); clock += 31; end.tick()
            XCTAssertFalse(end.isCounting, what)
            XCTAssertEqual(done, [], what)
            XCTAssertFalse(first.offer, what)
            XCTAssertEqual(end.action, .sleepMac, what)
        }
        end.choose(.sleepMac)
        later.playing = true
        end.playlistDidEnd(in: first)   // the other one is already playing
        XCTAssertFalse(end.isCounting)
        pauseTheLaterOne("playing when the first ended")

        end.playlistDidEnd(in: first)   // the notice shows, then the other one starts
        XCTAssertTrue(end.isCounting)
        later.playing = true
        pauseTheLaterOne("started during the notice")

        recording = true
        end.playlistDidEnd(in: first)   // held for the recording, then the other one starts
        later.playing = true
        end.tick()
        recording = false
        pauseTheLaterOne("started while held")

        later.playing = false
        end.playlistDidEnd(in: later)   // that one reaches its own end
        XCTAssertTrue(end.isCounting)
        XCTAssertTrue(later.offer, "the notice is in the window that ended last")
    }

    func testAHeldEndingSaysWhatItWaitsFor() {
        let end = EndOfPlaylistAction(drivesItself: false, perform: { _ in }, isPlaying: { false }, isRecording: { true })
        let film = Window()
        end.choose(.sleepMac); end.playlistDidEnd(in: film)
        XCTAssertEqual(film.shown, ["Sleep the Mac waits until the recording is done"])
        end.tick(); end.tick()
        XCTAssertEqual(film.shown.count, 1, "said once")
        end.choose(.nothing)
    }

    func testAWindowStillOpeningCountsAsPlaying() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let clip = try Fixtures.make("huntf2-loading.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let controller = WindowManager.shared.newWindow()
        defer { controller.window?.close() }
        XCTAssertFalse(EndOfPlaylistAction.appIsPlaying())
        controller.model.open(clip, autoplay: false)
        XCTAssertEqual(controller.model.status, .loading)
        XCTAssertFalse(controller.model.sleepIsPlaying)
        XCTAssertTrue(EndOfPlaylistAction.appIsPlaying())
        spin(20) { controller.model.status == .ready }
        XCTAssertFalse(EndOfPlaylistAction.appIsPlaying())
    }

    func testALiveRecordingInAPausedWindowCountsAsBusy() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let clip = try Fixtures.make("huntf2-rec.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(clip, autoplay: false)
        defer { RecordingRegistry.shared.endForSnapshot(model); model.shutdown() }
        spin(20) { model.status == .ready }
        XCTAssertFalse(EndOfPlaylistAction.appIsBusy())
        RecordingRegistry.shared.beginForSnapshot(model)
        XCTAssertFalse(EndOfPlaylistAction.appIsBusy(), "a clip only marks a start and follows the player")
        RecordingRegistry.shared.beginForSnapshot(model, kind: .live)
        XCTAssertTrue(EndOfPlaylistAction.appIsBusy())
    }

    /// A disc that answers after the time limit is listed when it does, with its title, and is not dropped by a second look meanwhile.
    func testASlowDiscStaysInTheMenuAndArrivesWhenItAnswers() throws {
        let folder = try scratch()
        let source = RecentDiscs(defaults: MemoryDefaults())
        var paths: [String] = []
        for name in ["FAST", "SLOW"] {
            let disc = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: disc.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
            try Data(count: 100).write(to: disc.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
            source.note(DiscSource(opened: disc, root: disc, origin: .folder, kind: .dvd, name: name), titleURL: URL(string: disc.absoluteString + "#title=1"))
            paths.append(disc.standardizedFileURL.path)
        }
        let slow = paths[1]
        defer { RecentDiscs.lookSeam = nil }
        for stage in [0, 1] {
            let gate = DispatchSemaphore(value: 0)
            RecentDiscs.lookSeam = { path, at in if path == slow, at == stage { gate.wait(); gate.signal() } }
            let menu = RecentDiscsMenu(source: source, timeout: 0.3)
            spin(1.5)
            XCTAssertTrue(menu.entries.contains { $0.name == "FAST" && $0.lastTitleURL != nil }, "stage \(stage)")
            XCTAssertEqual(menu.entries.contains { $0.name == "SLOW" }, stage == 1, "stage \(stage): only a disc that was found is listed")
            menu.refresh()
            spin(1.5)
            XCTAssertEqual(menu.entries.contains { $0.name == "SLOW" }, stage == 1, "stage \(stage): a second look dropped it")
            gate.signal()
            spin(3) { menu.entries.filter { $0.lastTitleURL != nil }.count == 2 }
            XCTAssertEqual(menu.entries.filter { $0.lastTitleURL != nil }.count, 2, "stage \(stage): it arrives by itself, with its title")
        }
    }

    /// One disc that never answers must not keep a slow one from arriving.
    func testADiscThatNeverAnswersDoesNotHoldBackASlowOne() throws {
        let folder = try scratch()
        let source = RecentDiscs(defaults: MemoryDefaults())
        var paths: [String: String] = [:]
        for name in ["FAST", "SLOW", "DEAD"] {
            let disc = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: disc.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
            try Data(count: 100).write(to: disc.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
            source.note(DiscSource(opened: disc, root: disc, origin: .folder, kind: .dvd, name: name), titleURL: nil)
            paths[disc.standardizedFileURL.path] = name
        }
        let slow = DispatchSemaphore(value: 0), dead = DispatchSemaphore(value: 0)
        RecentDiscs.lookSeam = { [paths] path, at in
            guard at == 0 else { return }
            if paths[path] == "SLOW" { slow.wait() }
            if paths[path] == "DEAD" { dead.wait() }
        }
        defer { RecentDiscs.lookSeam = nil; dead.signal() }
        let menu = RecentDiscsMenu(source: source, timeout: 0.3)
        spin(1.5)
        XCTAssertEqual(menu.entries.map(\.name), ["FAST"])
        slow.signal()
        spin(3) { menu.entries.count == 2 }
        XCTAssertEqual(menu.entries.map(\.name), ["SLOW", "FAST"])
    }

    func testClosingTheWindowWithTheNoticeEndsIt() {
        var clock = Date(timeIntervalSince1970: 1000)
        var done: [EndOfPlaylistAction.Action] = []
        let end = EndOfPlaylistAction(now: { clock }, drivesItself: false, perform: { done.append($0) }, isPlaying: { false }, isRecording: { false })
        let window = Window()
        end.choose(.sleepMac); end.playlistDidEnd(in: window)
        end.windowDidClose(window)
        clock += 31; end.tick()
        XCTAssertEqual(done, [])
        XCTAssertFalse(end.isCounting)

        var gone: Window? = Window()
        end.choose(.quitReel); end.playlistDidEnd(in: gone!)
        gone = nil
        clock += 31; end.tick()
        XCTAssertEqual(done, [], "the window that showed the notice no longer exists")
    }

    func testTheAppCountsAPlayingWindowAsBusy() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let clip = try Fixtures.make("huntf2-busy.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 30)
        let manager = WindowManager.shared
        let controller = manager.newWindow()
        defer { controller.window?.close() }
        XCTAssertFalse(EndOfPlaylistAction.appIsBusy())
        controller.model.open(clip)
        spin(20) { controller.model.isPlaying }
        XCTAssertTrue(EndOfPlaylistAction.appIsBusy())
        controller.model.pause()
        spin(5) { !controller.model.isPlaying }
        XCTAssertFalse(EndOfPlaylistAction.appIsBusy(), "a paused window does not block")
    }

    /// The window whose own video just ended does not count itself as playing (a real engine, not a stub).
    func testAVideoThatEndsStillStartsTheNotice() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let clip = try Fixtures.make("huntf2-end.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 2)
        let end = EndOfPlaylistAction.shared
        let real = end.perform
        end.perform = { _ in }   // never the real thing: nothing sleeps or quits from a test
        let controller = WindowManager.shared.newWindow()
        controller.model.preferences.resumePlayback = false
        defer { end.cancel(); end.choose(.nothing); end.perform = real; controller.window?.close() }
        controller.model.open(clip)
        spin(20) { controller.model.isPlaying }
        end.choose(.sleepMac)
        spin(20) { end.isCounting }
        XCTAssertTrue(end.isCounting)
        controller.window?.close()
        XCTAssertFalse(end.isCounting, "closing the window ends the notice")
    }

    // MARK: 8

    func testNightModeAndDialogueBoostReachEveryWindow() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let clip = try Fixtures.make("huntf2-night.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 30)
        let manager = WindowManager.shared
        let a = manager.newWindow(), b = manager.newWindow()
        let was = (a.model.preferences.nightMode, a.model.preferences.dialogueBoost)
        defer {
            a.model.preferences.nightMode = was.0; a.model.preferences.dialogueBoost = was.1
            a.window?.close(); b.window?.close()
        }
        a.model.preferences.nightMode = false; a.model.preferences.dialogueBoost = false
        a.model.open(clip, autoplay: false); b.model.open(clip, autoplay: false)
        spin(20) { a.model.status == .ready && b.model.status == .ready }
        let other = try XCTUnwrap(b.model.engine as? NativeEngine)
        a.model.setNightMode(true)
        XCTAssertTrue(other.enhancementBox.nightMode, "the other window's sound did not change")
        a.model.setDialogueBoost(true)
        XCTAssertTrue(other.enhancementBox.dialogueBoost)
        a.model.setNightMode(false); a.model.setDialogueBoost(false)
        XCTAssertFalse(other.enhancementBox.nightMode || other.enhancementBox.dialogueBoost)
    }

    // MARK: 16

    func testNoBritishSpellingInTheAppsText() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")
        let british = try NSRegularExpression(pattern: #"\b(cancelled|cancelling|colour\w*|favourite\w*|behaviour\w*|neighbour\w*|organis\w+|recognis\w+|initialis\w+|licence|centre[ds]?|grey|labelled|catalogue)\b"#, options: .caseInsensitive)
        let literal = try NSRegularExpression(pattern: #""(?:[^"\\\n]|\\.)*""#)
        let interpolation = try NSRegularExpression(pattern: #"\\\((?:[^()]|\([^()]*\))*\)"#)
        var found: [String] = []
        for case let file as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" && !file.path.contains("/Debug/") {
            for (number, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                for match in literal.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                    var text = String(code[Range(match.range, in: code)!])
                    text = interpolation.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
                    if british.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { found.append("\(file.lastPathComponent):\(number + 1) \(text)") }
                }
            }
        }
        XCTAssertEqual(found, [])
    }
}
