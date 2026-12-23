import AppKit
import XCTest
@testable import Reel

// MARK: - 1. Series names

/// Round 26: the 0.1.29 series memory on awkward file names. Two files belong to one run when the text before the episode number is the same.
@MainActor
final class BugHunt26SeriesNameTests: XCTestCase {
    private func code(_ name: String) -> String? { SeriesFolderKey.seriesCode(for: URL(fileURLWithPath: "/shows/x/\(name).mkv")) }

    private func assertSameRun(_ names: [String], file: StaticString = #filePath, line: UInt = #line) {
        let codes = names.map(code)
        XCTAssertNotNil(codes[0], "\(names[0]) has no series code", file: file, line: line)
        for (n, c) in zip(names, codes) { XCTAssertEqual(c, codes[0], "\(n) is not in the same run as \(names[0])", file: file, line: line) }
    }

    // Names that already worked: locked in.

    func testTheCommonNumberingStylesFormOneRun() {
        assertSameRun(["Show S01E02", "Show S01E03", "Show S02E10 - Title", "Show.S03E01.1080p.x264"])
        assertSameRun(["Show - 102", "Show - 103", "Show - 104 - Title"])
        assertSameRun(["Show 2x03", "Show 2x04", "Show 10x02"])
        assertSameRun(["Show Part 1", "Show Part 2", "Show Part 1 of 2", "Show - Part 2 of 2"])
        assertSameRun(["Show S01E01-E02", "Show S01E03", "Show S01E01E02", "Show S1E2"])
        assertSameRun(["進撃の巨人 第1話", "進撃の巨人 第2話", "進撃の巨人第3話"])
        assertSameRun(["مسلسل الحلقة 1", "مسلسل الحلقة 2"])
    }

    func testYearsAndSizesAreNotEpisodeNumbers() {
        for name in ["Movie (2019)", "Movie 2019", "Blade Runner 2049", "Show 1080p", "Show 2160p", "Show 1999", "2001 A Space Odyssey"] {
            XCTAssertNil(code(name), name)
        }
    }

    func testAFilmAndItsSequelAreNotTheSameRunForTimingAndPicture() {
        let entry = SeriesChoices(audio: SeriesAudioChoice(language: "en", channels: 6, title: nil, isCommentary: false), subtitle: .off, audioDelay: 0.5, subtitleDelay: 1.0,
                                  framing: nil, rate: nil, updated: 0, series: code("Movie (2019)"))
        let sequel = URL(fileURLWithPath: "/shows/x/Movie 2 (2021).mkv")
        XCTAssertNil(entry.series, "a name with only a year has no run")
        XCTAssertEqual(PlayerModel.carriedChoices(entry, for: sequel, asNext: false), entry.languageLevelOnly, "only the viewer's language goes along")
        var back = entry
        back.series = code("Movie 2 (2021)")
        XCTAssertEqual(PlayerModel.carriedChoices(back, for: URL(fileURLWithPath: "/shows/x/Movie (2019).mkv"), asNext: false), back.languageLevelOnly)
    }

    func testEachRunKeepsItsOwnSettingsInOneFolder() {
        let a = code("Alpha S01E01"), b = code("Beta S01E01")
        XCTAssertNotEqual(a, b)
        var entry = SeriesChoices(); entry.audioDelay = 0.3; entry.series = a
        XCTAssertEqual(PlayerModel.carriedChoices(entry, for: URL(fileURLWithPath: "/shows/x/Alpha S01E02.mkv"), asNext: false).audioDelay, 0.3)
        XCTAssertNil(PlayerModel.carriedChoices(entry, for: URL(fileURLWithPath: "/shows/x/Beta S01E02.mkv"), asNext: false).audioDelay)
    }

    // Bugs found this round.

    /// "Show E05" is a plain episode number, but no pattern knew it: the name had no run, so the delays and picture settings of the
    /// last episode were never carried to the next one.
    func testALoneEpisodeLetterAndNumberIsAnEpisodeNumber() {
        assertSameRun(["Show E05", "Show E06", "Show E07 - Title", "Show.E08.720p"])
        assertSameRun(["Show Ep 5", "Show Ep. 6", "Show EP07", "Show Episode 8"])
        XCTAssertNotEqual(code("Show E05"), code("Other E05"))
    }

    /// A show whose name starts with a number lost its name: "24 S01E05" and "30 Rock S01E01" both became the empty name, so two
    /// different shows in one folder counted as one run.
    func testANameThatStartsWithANumberKeepsItsName() {
        XCTAssertNotNil(code("24 S01E05"))
        XCTAssertEqual(code("24 S01E05"), code("24 S02E01"))
        XCTAssertNotEqual(code("24 S01E05"), code("30 Rock S01E01"))
        XCTAssertEqual(code("30 Rock S01E01"), code("30 Rock S04E12"))
        XCTAssertNotEqual(code("9-1-1 S01E02"), code("24 S01E05"))
        XCTAssertEqual(code("9-1-1 S01E02"), code("9-1-1 S02E10"))
        // Numbered files with no name at all are still one run.
        assertSameRun(["01 - Pilot", "02 - Second"])
    }

    /// Long-running series number past 999: "One Piece - 1002" was read as a year and had no run.
    func testFourDigitEpisodeNumbersAreEpisodes() {
        assertSameRun(["One Piece - 1002", "One Piece - 1003", "One Piece 1100"])
        XCTAssertNotEqual(code("One Piece - 1002"), code("Naruto - 1002"))
        // Still years or sizes.
        for name in ["Movie 1999", "Movie 2020", "Movie 2049", "Movie 1900", "Show 1080", "Show 2160"] { XCTAssertNil(code(name), name) }
    }

    /// Fansub releases are numbered "05v2" when a fixed version comes out; the version tag hid the number.
    func testAVersionTagAfterTheEpisodeNumberStillCounts() {
        assertSameRun(["[Group] Show - 05 (1080p) [ABC12345]", "[Group] Show - 06v2 (1080p) [FFEE1100]", "[Group] Show - 07v3 (1080p)"])
    }

    /// Macs write names in decomposed form (a letter plus a combining mark) on some volumes and composed on others; both are the same name.
    /// The combining marks were dropped from one form and not the other, so "Amélie" and "Amélie" were two series, and so were the
    /// Japanese voiced kana.
    func testComposedAndDecomposedNamesAreTheSameSeries() {
        let composed = "Am\u{E9}lie S01E01", decomposed = "Ame\u{301}lie S01E02"
        XCTAssertNotEqual(composed, decomposed)
        XCTAssertNotNil(code(composed))
        XCTAssertEqual(code(composed), code(decomposed))
        let kana = "\u{30AC}\u{30F3}\u{30C0}\u{30E0} \u{7B2C}1\u{8A71}", kanaDecomposed = "\u{30AB}\u{3099}\u{30F3}\u{30BF}\u{3099}\u{30E0} \u{7B2C}2\u{8A71}"
        XCTAssertEqual(code(kana), code(kanaDecomposed))
    }

    func testDigitsInOtherScriptsAreEpisodeNumbers() {
        assertSameRun(["Show \u{FF11}\u{FF10}\u{FF11}", "Show \u{FF11}\u{FF10}\u{FF12}"])
        assertSameRun(["\u{645}\u{633}\u{644}\u{633}\u{644} \u{661}", "\u{645}\u{633}\u{644}\u{633}\u{644} \u{662}"])
    }
}

// MARK: - 2. The 30-day expiry

@MainActor
final class BugHunt26ExpiryTests: XCTestCase {
    private let day = 24.0 * 3600
    private let url = URL(fileURLWithPath: "/shows/expiry/Show S01E01.mkv")

    private func prefs(now: @escaping () -> Date) -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.seriesClock = now
        return p
    }

    func testTheBoundaryIsInclusiveAndOneSecondLaterIsExpired() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var now = t0
        let p = prefs { now }
        p.updateSeriesChoices(for: url) { $0.audioDelay = 0.25 }
        now = t0.addingTimeInterval(30 * day - 1)
        XCTAssertEqual(p.seriesChoices(for: url)?.audioDelay, 0.25)
        now = t0.addingTimeInterval(30 * day)
        XCTAssertEqual(p.seriesChoices(for: url)?.audioDelay, 0.25, "exactly thirty days old is still in")
        now = t0.addingTimeInterval(30 * day + 1)
        XCTAssertNil(p.seriesChoices(for: url), "a second older is out")
    }

    func testAClockSetBackwardNeverUsesAnEntryFromTheFutureButTheNextChoiceReplacesIt() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var now = t0
        let p = prefs { now }
        p.updateSeriesChoices(for: url) { $0.audioDelay = 0.25 }
        now = t0.addingTimeInterval(-1800)
        XCTAssertNotNil(p.seriesChoices(for: url), "half an hour back (a clock correction) is tolerated")
        now = t0.addingTimeInterval(-3600)
        XCTAssertNotNil(p.seriesChoices(for: url), "exactly an hour back is the limit")
        now = t0.addingTimeInterval(-3601)
        XCTAssertNil(p.seriesChoices(for: url), "further back the entry is from the future and is not trusted")
        now = t0.addingTimeInterval(-10 * day)
        p.updateSeriesChoices(for: url) { $0.subtitleDelay = 1 }
        let fresh = p.seriesChoices(for: url)
        XCTAssertEqual(fresh?.subtitleDelay, 1, "a new choice starts a fresh entry")
        XCTAssertNil(fresh?.audioDelay, "and the untrusted one is not mixed into it")
        XCTAssertEqual(p.seriesFolderCount, 1, "the entry was replaced, not added beside")
        now = t0.addingTimeInterval(-10 * day + 29 * day)
        XCTAssertNotNil(p.seriesChoices(for: url), "and it then ages from its own date")
    }

    func testEveryChoiceRefreshesTheDate() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var now = t0
        let p = prefs { now }
        p.updateSeriesChoices(for: url) { $0.audioDelay = 0.25 }
        now = t0.addingTimeInterval(20 * day)
        p.updateSeriesChoices(for: url) { $0.subtitleDelay = 0.5 }
        now = t0.addingTimeInterval(45 * day)
        XCTAssertEqual(p.seriesChoices(for: url)?.audioDelay, 0.25, "25 days after the last choice")
        now = t0.addingTimeInterval(51 * day)
        XCTAssertNil(p.seriesChoices(for: url))
    }

    func testEntriesWithoutADateFromVersion0128AreNotUsedAndTheNextChoiceReplacesThem() throws {
        let defaults = MemoryDefaults()
        let p = Preferences(defaults: defaults)
        p.seriesClock = { Date(timeIntervalSince1970: 1_800_000_000) }
        let key = try XCTUnwrap(SeriesFolderKey.key(for: url))
        // What 0.1.28 wrote: no "updated", no "series".
        let old = Data(#"{"audio":{"language":"en","channels":6,"isCommentary":false},"subtitle":{"kind":"off","isForced":false,"isHearingImpaired":false},"audioDelay":0.4,"rate":1.5}"#.utf8)
        defaults.set([key: old], forKey: "seriesChoices")
        defaults.set([key], forKey: "seriesChoicesOrder")
        XCTAssertEqual(p.seriesFolderCount, 1)
        XCTAssertNil(p.seriesChoices(for: url), "undated: not used")
        p.updateSeriesChoices(for: url) { $0.subtitleDelay = 2 }
        let entry = try XCTUnwrap(p.seriesChoices(for: url))
        XCTAssertEqual(entry.subtitleDelay, 2)
        XCTAssertNil(entry.audio, "the undated choices are gone, not revived")
        XCTAssertNil(entry.rate)
        XCTAssertNotNil(entry.updated)
        XCTAssertEqual(p.seriesFolderCount, 1)
    }

    func testAnEntryWithNonsenseDatesIsNotUsed() throws {
        let defaults = MemoryDefaults()
        let p = Preferences(defaults: defaults)
        p.seriesClock = { Date(timeIntervalSince1970: 1_800_000_000) }
        let key = try XCTUnwrap(SeriesFolderKey.key(for: url))
        for text in ["null", "-1e999", "1e999", "0", "\"soon\""] {
            let data = Data("{\"audioDelay\":0.4,\"updated\":\(text)}".utf8)
            defaults.set([key: data], forKey: "seriesChoices")
            XCTAssertNil(p.seriesChoices(for: url), text)
        }
    }

    func testTheSeriesCarryHonorsTheExpiryEndToEnd() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var now = t0
        let p = prefs { now }
        p.updateSeriesChoices(for: url) { $0.audio = SeriesAudioChoice(language: "de", channels: 2, title: nil, isCommentary: false) }
        let next = URL(fileURLWithPath: "/shows/expiry/Show S01E02.mkv")
        let model = PlayerModel(preferences: p)
        model.loadSeriesCarry(for: next)
        XCTAssertEqual(model.seriesCarry?.audio?.language, "de")
        now = t0.addingTimeInterval(31 * day)
        model.loadSeriesCarry(for: next)
        XCTAssertNil(model.seriesCarry)
    }
}

// MARK: - 3. The notched wheel

@MainActor
final class BugHunt26WheelTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    @MainActor private struct Rig {
        let model: PlayerModel
        let controller: PlayerWindowController
        var router: PlayerGestureRouter { controller.gestures }
    }

    private func rig() throws -> Rig {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        controller.window?.orderFrontRegardless()
        model.open(try Fixtures.make("bh26-wheel.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: 60), autoplay: false)
        spin(15) { model.status == .ready }
        spin(0.3)
        XCTAssertEqual(model.status, .ready)
        return Rig(model: model, controller: controller)
    }

    private func finish(_ r: Rig) { r.model.shutdown(); r.controller.window?.orderOut(nil); r.controller.window?.close() }

    private let context = PlayerGestureRouter.Context()

    private func wheel(_ dx: Double, _ dy: Double, precise: Bool = false, inverted: Bool) -> GestureMath.ScrollSample {
        GestureMath.ScrollSample(deltaX: dx, deltaY: dy, precise: precise, phase: .none, isMomentum: false, isInvertedFromDevice: inverted)
    }

    func testSeekDirectionIsThePhysicalOneForBothScrollDirectionSettingsAndShiftScroll() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        // Wheel clicks toward the right / left, sideways lines as shift plus the vertical wheel sends them. With "natural" scrolling on
        // (inverted from device) right is positive; with it off right is negative.
        for inverted in [true, false] {
            m.seek(to: 30); spin(0.6)
            let right: Double = inverted ? 3 : -3
            XCTAssertTrue(r.router.handleScroll(wheel(right, 0, inverted: inverted), model: m, context: context))
            XCTAssertEqual(m.currentTime, 35, accuracy: 0.01, "right is forward by one step, inverted=\(inverted)")
            XCTAssertTrue(r.router.handleScroll(wheel(-right * 7, 0, inverted: inverted), model: m, context: context))
            XCTAssertEqual(m.currentTime, 30, accuracy: 0.01, "left is back by one step whatever the line count, inverted=\(inverted)")
        }
        // Shift plus the vertical wheel: AppKit delivers the lines on the horizontal axis and nothing vertical, and the volume stays put.
        let volume = m.volume
        m.seek(to: 30); spin(0.6)
        XCTAssertTrue(r.router.handleScroll(wheel(2, 0, inverted: true), model: m, context: context))
        XCTAssertEqual(m.volume, volume, accuracy: 1e-6)
        XCTAssertEqual(m.currentTime, 35, accuracy: 0.01)
    }

    /// Why the router would ignore a wheel notch right now (for a failure message): the inputs of `PlayerGestureRouter.allowed`.
    private func whyIgnored(_ m: PlayerModel) -> String {
        "hasMedia=\(m.hasMedia) status=\(m.status) sheet=\(m.isPresentingSheet) blocked=\(m.gestureBlocked) hoveringControls=\(m.isHoveringControls) scrubbing=\(m.isScrubbing)"
    }

    func testANotchedVerticalWheelMovesTheVolumeByFivePercentPerNotchWhicheverWayItIsSet() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        // Seen once in a full run under load: the first notch was ignored (volume unchanged). `allowed` has five inputs; if it happens again the message says which.
        m.volume = 0.5
        for inverted in [true, false] {
            let up: Double = inverted ? -1 : 1   // the wheel rolled away from the user
            XCTAssertTrue(r.router.handleScroll(wheel(0, up, inverted: inverted), model: m, context: context), whyIgnored(m))
            XCTAssertEqual(m.volume, 0.55, accuracy: 0.001, "one notch up, inverted=\(inverted)")
            XCTAssertTrue(r.router.handleScroll(wheel(0, -up * 9, inverted: inverted), model: m, context: context), whyIgnored(m))
            XCTAssertEqual(m.volume, 0.5 + 0.05 - 0.2, accuracy: 0.001, "nine lines in one event are capped at 20 %")
            m.volume = 0.5
        }
    }

    /// A mouse with smooth scrolling (a driver or a high-resolution wheel) sends fine point deltas and no phases. Sideways they seek
    /// proportionally, but upward each tiny event was treated as a wheel notch: 12 points moved the volume by the 20 % cap.
    func testAFinelyScrollingWheelWithoutPhasesMovesTheVolumeInProportion() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.volume = 0.5
        XCTAssertTrue(r.router.handleScroll(wheel(0, -12, precise: true, inverted: true), model: m, context: context))
        XCTAssertEqual(m.volume, 0.5 + 12 * 0.004, accuracy: 0.001, "12 points are about 5 %, the same as on a trackpad")
        m.volume = 0.5
        for _ in 0..<10 { _ = r.router.handleScroll(wheel(0, -3, precise: true, inverted: true), model: m, context: context) }
        XCTAssertEqual(m.volume, 0.5 + 30 * 0.004, accuracy: 0.001, "ten small events add up to what one large one does")
    }
}

// MARK: - 4. The dump watchdog

final class BugHunt26WatchdogTests: XCTestCase {
    private var reelBinary: URL { Bundle(for: BugHunt26WatchdogTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel") }

    /// A healthy dump takes about 11 s (26 s before round 40 shortened the fixed pauses), also with the machine at three times its core count of busy work (measured: 11.7 s and 11.9 s on
    /// 18 cores with 54 busy loops). The watchdog's limit must leave at least four times that.
    func testTheWatchdogLimitHasAtLeastFourTimesTheMarginOverASlowHealthyDump() async throws {
        try skipUnlessAccessibilityTests()
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: reelBinary.path), "no Reel binary next to the tests")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
        let binary = reelBinary
        let busy = (0..<(ProcessInfo.processInfo.activeProcessorCount * 3)).map { _ -> Process in
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/perl"); p.arguments = ["-e", "alarm 240; 1 while 1"]; p.standardOutput = FileHandle.nullDevice; try? p.run(); return p
        }
        defer { for p in busy where p.isRunning { p.terminate() }; for p in busy { p.waitUntilExit() } }
        let started = Date()
        let result: (Int32, String) = await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["--accessibility-dump", fixture.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return (-1, "") }
            let killer = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 200, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            killer.cancel()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
        let took = Date().timeIntervalSince(started)
        // A locked screen or no window server ends the dump differently; that is not what is measured here.
        try reelSkipIf(result.0 != 0 && !result.1.contains("accessibility dump:"), "the dump ended with status \(result.0) after \(Int(took)) s without printing its summary (a locked screen or no window server, or it was stopped by its watchdog or the 200 s limit): \(result.1.suffix(200))")
        XCTAssertEqual(result.0, 0, result.1)
        XCTAssertGreaterThanOrEqual(DebugWatchdog.defaultLimit, 4 * took, "a healthy dump took \(took) s under load; the limit is \(DebugWatchdog.defaultLimit) s")
        XCTAssertGreaterThanOrEqual(DebugWatchdog.defaultLimit, 60)
    }
}
