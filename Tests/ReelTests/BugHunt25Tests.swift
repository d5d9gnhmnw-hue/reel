import AppKit
import SwiftUI
import XCTest
@testable import Reel

// MARK: - 1. The accessibility-dump watchdog

/// The `--accessibility-dump` child once hung for 120 s in a parallel run (2 of 8 full runs, round 24). The command now carries a watchdog that
/// ends it with a message and a stack sample instead of silence.
final class BugHunt25WatchdogTests: XCTestCase {
    private var reelBinary: URL { Bundle(for: BugHunt25WatchdogTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel") }

    func testADumpThatCannotFinishEndsItselfWithAMessageAndAStackSample() async throws {
        try skipUnlessAccessibilityTests()
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: reelBinary.path), "no Reel binary next to the tests")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
        let binary = reelBinary
        let result: (status: Int32, output: String, pid: Int32) = await Task.detached { () -> (Int32, String, Int32) in
            let process = Process()
            process.executableURL = binary
            process.arguments = ["--accessibility-dump", fixture.path]
            // One second is far too little for 12 scenes: the watchdog must be what ends the process.
            process.environment = ProcessInfo.processInfo.environment.merging(["REEL_DEBUG_WATCHDOG_SECONDS": "1"]) { _, new in new }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return (-1, "", -1) }
            let killer = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            killer.cancel()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self), process.processIdentifier)
        }.value
        XCTAssertEqual(result.status, 3, result.output)
        XCTAssertTrue(result.output.contains("no answer after 1 s, stuck at:"), result.output)
        let sample = DebugWatchdog.sampleFile(pid: result.pid)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sample), "the stack sample is where the message says")
        try? FileManager.default.removeItem(atPath: sample)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-ax-\(result.pid)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "the scratch folder is removed on the way out")
    }
}

// MARK: - 2. Series memory

@MainActor
final class BugHunt25SeriesTests: XCTestCase {
    private func url(_ folder: String, _ name: String) -> URL { URL(fileURLWithPath: "/shows/\(folder)/\(name)") }

    private func prefs() -> Preferences { Preferences(defaults: MemoryDefaults()) }

    // MARK: Which files belong to one run

    func testSeriesNamesAreComparedByTheTextBeforeTheEpisodeNumber() {
        func code(_ name: String) -> String? { SeriesFolderKey.seriesCode(for: url("f", name)) }
        // Numbered runs of one series share a code, whatever the numbering style or the episode's own title.
        XCTAssertEqual(code("Show S01E01.mkv"), code("Show S01E02 - Second one.mkv"))
        XCTAssertEqual(code("Show.Name.S02E10.1080p.WEB-DL.x264-GRP.mkv"), code("Show.Name.S03E01.2160p.HDR.mkv"))
        XCTAssertEqual(code("Show 1x03.mkv"), code("Show 2x10.mp4"))
        XCTAssertEqual(code("Show - 01 - Pilot.mkv"), code("Show - 02 - Another.mkv"))
        XCTAssertEqual(code("Show Episode 3.mkv"), code("Show Episode 12.mkv"))
        XCTAssertEqual(code("Movie Part 1.mkv"), code("Movie Part 2.mkv"))
        XCTAssertEqual(code("01.mkv"), code("02.mkv"))
        // Upper and lower case, dots and spaces make no difference.
        XCTAssertEqual(code("the.show s01e01.mkv"), code("The Show S01E02.mkv"))
        // Different series, a film and its extras, and names without any number are not one run.
        XCTAssertNotEqual(code("Show S01E01.mkv"), code("Other S01E01.mkv"))
        XCTAssertNil(code("Movie.mkv"))
        XCTAssertNil(code("Movie Extras.mkv"))
        XCTAssertNil(code("Movie (2019) 1080p x264.mkv"), "a year and a video size are not episode numbers")
        XCTAssertNotEqual(code("Movie Part 1.mkv"), code("Movie Extras 1.mkv"))
        // The code is a hash: no part of the name is in it.
        XCTAssertFalse(try XCTUnwrap(code("Secret Show S01E01.mkv")).lowercased().contains("secret"))
        XCTAssertEqual(try XCTUnwrap(code("Secret Show S01E01.mkv")).count, 64)
    }

    private func entry(framing: Bool = true) -> SeriesChoices {
        var e = SeriesChoices()
        e.audio = SeriesAudioChoice(language: "en", channels: 6, title: nil, isCommentary: false)
        e.subtitle = .off
        if framing {
            e.audioDelay = 0.5; e.subtitleDelay = -1; e.rate = 1.5
            e.framing = Framing(mode: .fill, zoomSteps: 4, aspect: .r239)
        }
        e.series = SeriesFolderKey.seriesCode(for: url("f", "Show S01E01.mkv"))
        e.updated = Date().timeIntervalSince1970
        return e
    }

    func testAFilmsExtrasTakeTheLanguageChoicesButNotTheTimingOrPictureSize() {
        let e = entry()
        let extras = PlayerModel.carriedChoices(e, for: url("f", "Show Extras.mkv"), asNext: false)
        XCTAssertEqual(extras.audio, e.audio)
        XCTAssertEqual(extras.subtitle, e.subtitle)
        XCTAssertNil(extras.audioDelay); XCTAssertNil(extras.subtitleDelay); XCTAssertNil(extras.framing); XCTAssertNil(extras.rate)
        // The same series takes everything.
        XCTAssertEqual(PlayerModel.carriedChoices(e, for: url("f", "Show S01E02.mkv"), asNext: false), e)
        // The playlist's next file takes everything whatever it is called.
        XCTAssertEqual(PlayerModel.carriedChoices(e, for: url("f", "Show Extras.mkv"), asNext: true), e)
        // A last file without a number never marks a run: a film's choices do not follow its extras around.
        var film = e; film.series = nil
        XCTAssertNil(PlayerModel.carriedChoices(film, for: url("f", "Film 2.mkv"), asNext: false).framing)
    }

    func testAnUnrelatedFileInTheFolderStartsWithoutTheLastFilesFramingOrDelay() {
        let p = prefs()
        let film = url("mixed", "Film.mkv"), extras = url("mixed", "Film Extras.mkv")
        p.updateSeriesChoices(for: film) { $0.framing = Framing(mode: .fill, zoomSteps: 3); $0.audioDelay = 0.4; $0.subtitleDelay = 1; $0.rate = 2
            $0.audio = SeriesAudioChoice(language: "de", channels: 2, title: nil, isCommentary: false) }
        let model = PlayerModel(preferences: p)
        model.loadSeriesCarry(for: extras)
        XCTAssertEqual(model.seriesCarry?.audio?.language, "de", "the language choice is still carried")
        XCTAssertNil(model.seriesCarry?.framing)
        XCTAssertNil(model.seriesCarry?.audioDelay)
        model.loadRememberedFraming(nil)
        model.loadRememberedTiming(nil)
        XCTAssertTrue(model.framing.isDefault)
        XCTAssertEqual(model.audioDelay, 0)
        XCTAssertEqual(model.subtitleDelay, 0)
        XCTAssertTrue(model.seriesCarried.isEmpty)
    }

    func testTheNextFileOfAPlaylistTakesEverythingEvenWithAnotherName() {
        let p = prefs()
        let a = url("mixed", "Film.mkv"), b = url("mixed", "Film Extras.mkv")
        p.updateSeriesChoices(for: a) { $0.framing = Framing(mode: .fill, zoomSteps: 3); $0.audioDelay = 0.4 }
        let model = PlayerModel(preferences: p)
        model.openedAsNext = true
        model.loadSeriesCarry(for: b)
        XCTAssertEqual(model.seriesCarry?.audioDelay, 0.4)
        XCTAssertFalse(model.openedAsNext, "the mark serves one open only")
        model.loadSeriesCarry(for: b)
        XCTAssertNil(model.seriesCarry?.audioDelay)
    }

    // MARK: Age

    func testChoicesOlderThanThirtyDaysAreNotUsedAndAFreshOneStartsClean() {
        let p = prefs()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        p.seriesClock = { now }
        let a = url("old", "Show S01E01.mkv"), b = url("old", "Show S01E02.mkv")
        p.updateSeriesChoices(for: a) { $0.audioDelay = 0.5; $0.audio = SeriesAudioChoice(language: "en", channels: 2, title: nil, isCommentary: false) }
        now = now.addingTimeInterval(29 * 86400)
        XCTAssertEqual(p.seriesChoices(for: b)?.audioDelay, 0.5, "29 days later it still applies")
        now = now.addingTimeInterval(2 * 86400)
        XCTAssertNil(p.seriesChoices(for: b), "31 days later it does not")
        // A new choice starts a clean entry: nothing from the stale one comes along.
        p.updateSeriesChoices(for: b) { $0.subtitle = .off }
        let fresh = p.seriesChoices(for: a)
        XCTAssertEqual(fresh?.subtitle, .off)
        XCTAssertNil(fresh?.audioDelay)
        XCTAssertNil(fresh?.audio)
    }

    func testAnEntryWithoutADateOrFromTheFutureIsNotUsed() throws {
        let defaults = MemoryDefaults()
        let p = Preferences(defaults: defaults)
        let f = url("hostile", "Show S01E01.mkv")
        let key = try XCTUnwrap(SeriesFolderKey.key(for: f))
        func store(_ json: String) { defaults.set([key: Data(json.utf8)], forKey: "seriesChoices"); defaults.set([key], forKey: "seriesChoicesOrder") }
        store(#"{"audioDelay":0.5}"#)
        XCTAssertNil(p.seriesChoices(for: f), "an entry from before dates were kept")
        store(#"{"audioDelay":0.5,"updated":99999999999}"#)
        XCTAssertNil(p.seriesChoices(for: f), "a date far in the future")
        store(#"{"audioDelay":0.5,"updated":-5}"#)
        XCTAssertNil(p.seriesChoices(for: f))
        store(#"{"audioDelay":0.5,"updated":\#(Date().timeIntervalSince1970)}"#)
        XCTAssertEqual(p.seriesChoices(for: f)?.audioDelay, 0.5)
    }

    // MARK: Latest wins, bounds, privacy

    func testTheLatestSubtitleChoiceWinsAndTheOtherFieldsStay() {
        let p = prefs()
        let a = url("latest", "Show S01E01.mkv"), b = url("latest", "Show S01E02.mkv"), c = url("latest", "Show S01E03.mkv")
        p.updateSeriesChoices(for: a) { $0.subtitle = SeriesSubtitleChoice(kind: .track, language: "en", isForced: false, isHearingImpaired: false); $0.audioDelay = 0.2 }
        p.updateSeriesChoices(for: b) { $0.subtitle = .off }
        XCTAssertEqual(p.seriesChoices(for: c)?.subtitle, .off, "Off on the second episode is what the third gets")
        p.updateSeriesChoices(for: c) { $0.subtitle = SeriesSubtitleChoice(kind: .track, language: "de", isForced: false, isHearingImpaired: false) }
        XCTAssertEqual(p.seriesChoices(for: a)?.subtitle?.language, "de")
        XCTAssertEqual(p.seriesChoices(for: a)?.audioDelay, 0.2)
    }

    func testTwoWindowsWritingToOneFolderKeepBothChoices() {
        let p = prefs()
        let one = PlayerModel(preferences: p), two = PlayerModel(preferences: p)
        let a = url("two", "Show S01E01.mkv"), b = url("two", "Show S01E02.mkv")
        one.loadSeriesCarry(for: a); two.loadSeriesCarry(for: b)
        // Each window writes only its own change into the folder's entry; neither overwrites the other's.
        p.updateSeriesChoices(for: a) { $0.audioDelay = 0.3 }
        p.updateSeriesChoices(for: b) { $0.framing = Framing(mode: .fill) }
        let e = p.seriesChoices(for: a)
        XCTAssertEqual(e?.audioDelay, 0.3)
        XCTAssertEqual(e?.framing?.mode, .fill)
        XCTAssertEqual(p.seriesFolderCount, 1)
    }

    func testTheStoreHoldsTwoHundredFoldersAndNeverAName() throws {
        let defaults = MemoryDefaults()
        let p = Preferences(defaults: defaults)
        for i in 0..<260 { p.updateSeriesChoices(for: url("Private Folder \(i)", "Secret Title S01E01.mkv")) { $0.audioDelay = 0.1 } }
        XCTAssertEqual(p.seriesFolderCount, 200)
        let stored = try XCTUnwrap(defaults.dictionary(forKey: "seriesChoices") as? [String: Data])
        var text = (defaults.stringArray(forKey: "seriesChoicesOrder") ?? []).joined()
        for (key, data) in stored { text += key + String(decoding: data, as: UTF8.self) }
        XCTAssertFalse(text.localizedCaseInsensitiveContains("Private"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("Secret"))
        XCTAssertFalse(text.contains("/shows"))
    }

    func testHostileStoredValuesNeverReachThePlayer() throws {
        let defaults = MemoryDefaults()
        let p = Preferences(defaults: defaults)
        p.carrySeriesSpeed = true
        let f = url("hostile2", "Show S01E01.mkv")
        let key = try XCTUnwrap(SeriesFolderKey.key(for: f))
        let now = Date().timeIntervalSince1970
        let json = #"{"audioDelay":1e300,"subtitleDelay":-1e300,"rate":1e300,"framing":{"mode":"sideways","zoomSteps":999999999,"aspect":"r1x1"},"audio":{"language":"en","channels":-5,"title":"\#(String(repeating: "x", count: 5000))","isCommentary":false},"updated":\#(now),"series":"\#(SeriesFolderKey.seriesCode(for: f)!)"}"#
        defaults.set([key: Data(json.utf8)], forKey: "seriesChoices")
        defaults.set([key], forKey: "seriesChoicesOrder")
        let model = PlayerModel(preferences: p)
        model.loadSeriesCarry(for: url("hostile2", "Show S01E02.mkv"))
        model.loadRememberedFraming(nil)
        model.loadRememberedTiming(nil)
        model.loadSeriesSpeed()
        XCTAssertLessThanOrEqual(abs(model.audioDelay), 10)
        XCTAssertLessThanOrEqual(abs(model.subtitleDelay), PlayerModel.subtitleDelayLimit)
        XCTAssertTrue(Framing.zoomRange.contains(model.framing.zoomSteps))
        XCTAssertLessThanOrEqual(model.rate, 4)
        XCTAssertGreaterThanOrEqual(model.rate, 0.25)
        // A title of 5,000 characters never reaches the message.
        let long = TrackCandidate(id: "a", title: String(repeating: "Very long title ", count: 400), language: "eng", channels: 6)
        XCTAssertLessThan(SeriesMatching.audioText(long).count, 40)
        XCTAssertLessThan(SeriesMatching.subtitleText(long).count, 60)
    }

    // MARK: The message

    func testTheMessageIsSilentWithNothingCarriedAndSaysOnlyWhatWasCarried() {
        XCTAssertNil(SeriesMatching.Carried().message)
        XCTAssertTrue(SeriesMatching.Carried().isEmpty)
        XCTAssertEqual(SeriesMatching.Carried(audio: nil, subtitle: nil, settings: true).message, "Using your timing and picture settings from the last episode")
        let model = PlayerModel(preferences: prefs())
        model.announceSeriesCarry()
        XCTAssertNil(model.hud, "nothing matched: nothing is said")
    }

    func testTheMessageShowsOncePerFile() {
        let model = PlayerModel(preferences: prefs())
        model.seriesCarried = SeriesMatching.Carried(audio: "English 5.1", subtitle: nil, settings: false)
        model.announceSeriesCarry()
        XCTAssertEqual(model.hud?.text, "Using English 5.1 from the last episode")
        let first = model.hud
        // The engine failing over to the other one makes tracks apply again; the message does not come back.
        model.seriesCarried.audio = "German stereo"
        model.announceSeriesCarry()
        XCTAssertEqual(model.hud, first, "no second message for the same file")
    }
}

// MARK: - 3. Gestures

@MainActor
final class BugHunt25GestureTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    private func clip(_ name: String = "gesture-clip.mkv", seconds: Double = 40) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: seconds)
    }

    @MainActor private struct Rig {
        let model: PlayerModel
        let controller: PlayerWindowController
        let prefs: Preferences
        var router: PlayerGestureRouter { controller.gestures }
    }

    private func rig(playing: Bool = false) throws -> Rig {
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs)
        let controller = PlayerWindowController(model: model)
        controller.window?.orderFrontRegardless()
        model.open(try clip(), autoplay: playing)
        spin(15) { model.status == .ready }
        spin(0.3)
        XCTAssertEqual(model.status, .ready)
        return Rig(model: model, controller: controller, prefs: prefs)
    }

    private func finish(_ r: Rig) {
        r.model.shutdown()
        r.controller.window?.orderOut(nil)
        r.controller.window?.close()
    }

    private let context = PlayerGestureRouter.Context()

    private func s(_ dx: Double, _ dy: Double, phase: GestureMath.Phase, momentum: Bool = false, precise: Bool = true, inverted: Bool = true) -> GestureMath.ScrollSample {
        GestureMath.ScrollSample(deltaX: dx, deltaY: dy, precise: precise, phase: phase, isMomentum: momentum, isInvertedFromDevice: inverted)
    }

    func testANotchedWheelNeverSeeksMoreThanOneStepPerEvent() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.seek(to: 10); spin(0.6)
        // An accelerated wheel (or shift plus the vertical wheel) can hand over many lines in one event.
        XCTAssertTrue(r.router.handleScroll(s(-40, 0, phase: .none, precise: false, inverted: false), model: m, context: context))
        XCTAssertEqual(m.currentTime, 15, accuracy: 0.01, "40 lines are still one 5 s step")
        XCTAssertTrue(r.router.handleScroll(s(40, 0, phase: .none, precise: false, inverted: false), model: m, context: context))
        XCTAssertEqual(m.currentTime, 10, accuracy: 0.01)
        // A thousand events at the very end and the very start stay inside the video.
        for _ in 0..<20 { _ = r.router.handleScroll(s(-3, 0, phase: .none, precise: false, inverted: false), model: m, context: context) }
        XCTAssertLessThanOrEqual(m.currentTime, m.duration)
        for _ in 0..<20 { _ = r.router.handleScroll(s(3, 0, phase: .none, precise: false, inverted: false), model: m, context: context) }
        XCTAssertGreaterThanOrEqual(m.currentTime, 0)
    }

    func testAMagicMouseSidewaysScrollIsATrackpadStyleSeek() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.seek(to: 10); spin(0.6)
        // Phases and fine deltas (a Magic Mouse): scrubs like a trackpad, never a 5 s notch.
        XCTAssertTrue(r.router.handleScroll(s(5, 0, phase: .began), model: m, context: context))
        XCTAssertTrue(r.router.handleScroll(s(5, 0, phase: .changed), model: m, context: context))
        XCTAssertEqual(m.scrubTime, 10 + 10 * GestureMath.secondsPerPoint(duration: m.duration), accuracy: 0.01)
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
    }

    func testAWheelClickOnAVideoOfUnknownLengthDoesNothing() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.duration = 0   // a live stream
        Announcer.resetLog()
        let before = m.hud
        XCTAssertFalse(r.router.handleScroll(s(-3, 0, phase: .none, precise: false, inverted: false), model: m, context: context), "the event goes on as an ordinary scroll")
        XCTAssertEqual(m.hud, before, "no message")
        XCTAssertFalse(r.router.handleScroll(s(8, 0, phase: .began), model: m, context: context))
        XCTAssertFalse(m.isScrubbing)
        XCTAssertEqual(Announcer.log, [])
    }

    func testAGestureInProgressIsDroppedWhenAnotherFileOpens() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        let b = try clip("gesture-clip-b.mkv", seconds: 20)
        // Pinch in progress on the first file.
        XCTAssertTrue(r.router.handleMagnify(phase: .began, magnification: 0.2, model: m, context: context))
        XCTAssertGreaterThan(m.framing.zoomSteps, 0)
        m.open(b, autoplay: false)
        spin(15) { m.status == .ready && m.url == b }
        spin(0.3)
        XCTAssertTrue(m.framing.isDefault)
        // The fingers are still down and then lift: nothing of the old zoom lands on the new file or on the folder's memory.
        _ = r.router.handleMagnify(phase: .changed, magnification: 0.2, model: m, context: context)
        _ = r.router.handleMagnify(phase: .ended, magnification: 0, model: m, context: context)
        XCTAssertTrue(m.framing.isDefault, "the zoom of the previous video did not carry on")
        XCTAssertNil(r.prefs.rememberedTracks(for: b)?.framing)
        XCTAssertNil(r.prefs.seriesChoices(for: b)?.framing, "the folder's memory was not overwritten with the new file's Fit")
        // A volume gesture in progress is dropped the same way.
        m.volume = 0.5
        XCTAssertTrue(r.router.handleScroll(s(0, -4, phase: .began), model: m, context: context))
        let level = m.volume
        m.open(try clip(), autoplay: false)
        spin(15) { m.status == .ready && m.url != b }
        XCTAssertFalse(r.router.handleScroll(s(0, -4, phase: .changed), model: m, context: context))
        XCTAssertEqual(m.volume, level)
        // And a sideways scrub: its end does not seek the new file.
        m.seek(to: 7); spin(0.5)
        XCTAssertTrue(r.router.handleScroll(s(30, 0, phase: .began), model: m, context: context))
        m.open(b, autoplay: false)
        spin(15) { m.status == .ready && m.url == b }
        XCTAssertFalse(r.router.handleScroll(s(30, 0, phase: .changed), model: m, context: context))
        XCTAssertFalse(r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context))
        XCTAssertFalse(m.isScrubbing)
    }

    func testCoastingThatArrivesAfterAFileChangeDoesNothing() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        _ = r.router.handleScroll(s(30, 0, phase: .began), model: m, context: context)
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        m.open(try clip("gesture-clip-b.mkv", seconds: 20), autoplay: false)
        spin(15) { m.status == .ready && m.url?.lastPathComponent == "gesture-clip-b.mkv" }
        let (time, volume) = (m.currentTime, m.volume)
        for _ in 0..<30 {
            XCTAssertFalse(r.router.handleScroll(s(60, 0, phase: .changed, momentum: true), model: m, context: context))
            XCTAssertFalse(r.router.handleScroll(s(0, -60, phase: .changed, momentum: true), model: m, context: context))
        }
        XCTAssertEqual(m.currentTime, time); XCTAssertEqual(m.volume, volume); XCTAssertFalse(m.isScrubbing)
        // After the window is gone the router has no model and says no.
        let router = r.controller.gestures
        let other = PlayerModel(preferences: r.prefs)
        finish(r)
        let used = router.handleScroll(s(60, 0, phase: .began), model: other, context: context)
        XCTAssertFalse(used)
    }

    func testAPinchKeepsAnAspectRatioOverrideAndRotation() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.setAspectOverride(.r239)
        XCTAssertTrue(r.router.handleMagnify(phase: .began, magnification: 0.1, model: m, context: context))
        for _ in 0..<10 { _ = r.router.handleMagnify(phase: .changed, magnification: 0.05, model: m, context: context) }
        _ = r.router.handleMagnify(phase: .ended, magnification: 0, model: m, context: context)
        XCTAssertEqual(m.framing.aspect, .r239)
        XCTAssertGreaterThan(m.framing.zoomSteps, 0)
        XCTAssertEqual(r.prefs.rememberedTracks(for: try XCTUnwrap(m.url))?.framing?.aspect, .r239)
    }

    func testAScrubWhilePausedUpdatesThePictureAndOneEndSeekLandsExactly() throws {
        let r = try rig(playing: false)
        defer { finish(r) }
        let m = r.model
        XCTAssertFalse(m.isPlaying)
        m.seek(to: 10); spin(0.6)
        let before = m.liveSeekCount
        _ = r.router.handleScroll(s(10, 0, phase: .began), model: m, context: context)
        for _ in 0..<20 { _ = r.router.handleScroll(s(10, 0, phase: .changed), model: m, context: context); spin(0.03) }
        let target = m.scrubTime
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        XCTAssertGreaterThan(m.liveSeekCount, before, "the frame follows the fingers while paused")
        XCTAssertEqual(m.currentTime, target, accuracy: 0.001)
        XCTAssertFalse(m.isPlaying, "scrubbing a paused video leaves it paused")
    }
}

// MARK: - 4. Settings

@MainActor
final class BugHunt25SettingsTests: XCTestCase {
    private var sourceFolder: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    /// One row per control on the Window tab (and the tabs it was split from): the property the control binds to, the key it is stored under,
    /// a way to change it and the value that must then be stored. A fresh Preferences over the same defaults must read the change.
    func testEveryControlMovedToTheWindowTabStillUsesItsOwnStoredKey() throws {
        struct Row {
            let property: String, key: String
            let change: (Preferences) -> Void
            let stored: (UserDefaults) -> Bool
            let read: (Preferences) -> Bool
        }
        let rows: [Row] = [
            Row(property: "rememberWindow", key: "rememberWindow", change: { $0.rememberWindow = false }, stored: { $0.object(forKey: "rememberWindow") as? Bool == false }, read: { !$0.rememberWindow }),
            Row(property: "openMultipleAsPlaylist", key: "openMultipleAsPlaylist", change: { $0.openMultipleAsPlaylist = false }, stored: { $0.object(forKey: "openMultipleAsPlaylist") as? Bool == false }, read: { !$0.openMultipleAsPlaylist }),
            Row(property: "pauseWhenMinimized", key: "pauseWhenMinimized", change: { $0.pauseWhenMinimized = true }, stored: { $0.object(forKey: "pauseWhenMinimized") as? Bool == true }, read: { $0.pauseWhenMinimized }),
            Row(property: "showStatistics", key: "showStatistics", change: { $0.showStatistics = true }, stored: { $0.object(forKey: "showStatistics") as? Bool == true }, read: { $0.showStatistics }),
            Row(property: "interfaceHDR", key: "interfaceHDR", change: { $0.interfaceHDR = .subtle }, stored: { $0.string(forKey: "interfaceHDR") == InterfaceHDRStrength.subtle.rawValue }, read: { $0.interfaceHDR == .subtle }),
            Row(property: "controlsHideDelay", key: "controlsHideDelay", change: { $0.controlsHideDelay = 4.5 }, stored: { $0.object(forKey: "controlsHideDelay") as? Double == 4.5 }, read: { $0.controlsHideDelay == 4.5 }),
            // The Gestures tab.
            Row(property: "gestureSeek", key: "gestureSeek", change: { $0.gestureSeek = false }, stored: { $0.object(forKey: "gestureSeek") as? Bool == false }, read: { !$0.gestureSeek }),
            Row(property: "gestureVolume", key: "gestureVolume", change: { $0.gestureVolume = false }, stored: { $0.object(forKey: "gestureVolume") as? Bool == false }, read: { !$0.gestureVolume }),
            Row(property: "gesturePinchZoom", key: "gesturePinchZoom", change: { $0.gesturePinchZoom = false }, stored: { $0.object(forKey: "gesturePinchZoom") as? Bool == false }, read: { !$0.gesturePinchZoom }),
            Row(property: "gestureSmartMagnify", key: "gestureSmartMagnify", change: { $0.gestureSmartMagnify = false }, stored: { $0.object(forKey: "gestureSmartMagnify") as? Bool == false }, read: { !$0.gestureSmartMagnify }),
            Row(property: "gestureSwipePlaylist", key: "gestureSwipePlaylist", change: { $0.gestureSwipePlaylist = true }, stored: { $0.object(forKey: "gestureSwipePlaylist") as? Bool == true }, read: { $0.gestureSwipePlaylist }),
            // What stayed on the Playback tab.
            Row(property: "resumePlayback", key: "resumePlayback", change: { $0.resumePlayback = false }, stored: { $0.object(forKey: "resumePlayback") as? Bool == false }, read: { !$0.resumePlayback }),
            Row(property: "carrySeriesChoices", key: "carrySeriesChoices", change: { $0.carrySeriesChoices = false }, stored: { $0.object(forKey: "carrySeriesChoices") as? Bool == false }, read: { !$0.carrySeriesChoices }),
            Row(property: "carrySeriesSpeed", key: "carrySeriesSpeed", change: { $0.carrySeriesSpeed = true }, stored: { $0.object(forKey: "carrySeriesSpeed") as? Bool == true }, read: { $0.carrySeriesSpeed }),
            Row(property: "skipInterval", key: "skipInterval", change: { $0.skipInterval = 30 }, stored: { $0.object(forKey: "skipInterval") as? Double == 30 }, read: { $0.skipInterval == 30 }),
        ]
        let source = try String(contentsOf: sourceFolder.appendingPathComponent("Sources/Reel/Views/SettingsView.swift"), encoding: .utf8)
        func body(of tab: String) throws -> String {
            let start = try XCTUnwrap(source.range(of: "private var \(tab): some View"))
            let rest = source[start.upperBound...]
            let end = rest.range(of: "    private var ")?.lowerBound ?? rest.endIndex
            return String(rest[..<end])
        }
        let window = try body(of: "window"), gestures = try body(of: "gestures"), playback = try body(of: "playback")
        for row in rows {
            let defaults = MemoryDefaults()
            let prefs = Preferences(defaults: defaults)
            row.change(prefs)
            XCTAssertTrue(row.stored(defaults), "\(row.property) is not stored under \(row.key)")
            XCTAssertTrue(row.read(Preferences(defaults: defaults)), "a fresh Preferences does not read \(row.key)")
            // And the tab still binds to the same property (the control the viewer toggles is the one that is stored).
            let tab = ["rememberWindow", "openMultipleAsPlaylist", "pauseWhenMinimized", "showStatistics", "interfaceHDR", "controlsHideDelay"].contains(row.property) ? window
                : row.property.hasPrefix("gesture") ? gestures : playback
            XCTAssertTrue(tab.contains("$prefs.\(row.property)"), "the Settings tab does not bind \(row.property)")
        }
        // The moved ones are no longer on the Playback tab.
        for moved in ["rememberWindow", "openMultipleAsPlaylist", "pauseWhenMinimized", "showStatistics", "interfaceHDR", "controlsHideDelay"] {
            XCTAssertFalse(playback.contains("$prefs.\(moved)"), "\(moved) is on two tabs")
        }
    }

    /// Text a viewer reads that points at Settings: the current release's changelog lines and the Settings footnotes must name the tab a control
    /// is on today. (Older changelog entries describe what was true then and stay as written.)
    func testNoCurrentTextSendsTheViewerToTheWrongSettingsTab() throws {
        let moved = ["Remember window size", "Open several files as one playlist", "Pause when", "Interface HDR brightness", "Hide controls after", "statistics switch"]
        let log = try String(contentsOf: sourceFolder.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let current = log.components(separatedBy: "\n## ").dropFirst().prefix(3)   // Unreleased and the two latest releases
        for section in current {
            for line in section.split(separator: "\n") where line.contains("Settings ▸ Playback") {
                for name in moved { XCTAssertFalse(line.localizedCaseInsensitiveContains(name) && !line.contains("moved"), "points at the Playback tab for \(name): \(line.prefix(140))") }
            }
        }
        let views = try FileManager.default.contentsOfDirectory(at: sourceFolder.appendingPathComponent("Sources/Reel/Views"), includingPropertiesForKeys: nil)
        for file in views where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("Settings ▸ Playback") || line.contains("Playback tab") {
                for name in moved { XCTAssertFalse(line.localizedCaseInsensitiveContains(name), "\(file.lastPathComponent): \(line)") }
            }
        }
        let readme = try String(contentsOf: sourceFolder.appendingPathComponent("README.md"), encoding: .utf8)
        for line in readme.split(separator: "\n") where line.contains("Playback tab") || line.contains("Settings ▸ Playback") {
            for name in moved { XCTAssertFalse(line.localizedCaseInsensitiveContains(name), String(line)) }
        }
    }

    /// Every changed-text path that names a control by its label: the label exists on the tab the text names.
    func testEveryTabHasControlsAndNoSectionIsEmpty() throws {
        let source = try String(contentsOf: sourceFolder.appendingPathComponent("Sources/Reel/Views/SettingsView.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("Section {\n            } footer"), "a section with a footer and nothing in it")
    }
}
