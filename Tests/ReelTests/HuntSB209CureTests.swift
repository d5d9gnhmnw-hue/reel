import AppKit
import XCTest
@testable import Reel

/// Hunt SB209: goes with the cure in NativeEngine+Lines.swift (it does not compile without it).
@MainActor
final class HuntSB209CureTests: XCTestCase {
    private var scratch: URL!
    private var rooms: [SB209.Room] = []
    private let asked = ForcedSubtitleRule.captionsAlwaysOn
    override func setUpWithError() throws { scratch = try X5.scratch("sb209c") }
    override func tearDownWithError() throws {
        rooms.forEach { $0.end() }; rooms = []
        ForcedSubtitleRule.captionsAlwaysOn = asked
        try? FileManager.default.removeItem(at: scratch)
    }
    private func room(_ mode: EngineSelector.Mode = .automatic, size: CGSize = CGSize(width: 640, height: 360), _ change: (Preferences) -> Void = { _ in }) -> SB209.Room {
        let r = SB209.Room(mode, size: size, change); rooms.append(r); return r
    }

    // MARK: The lines of an MP4 drawn by Reel

    /// Whoever draws them: never both at once, never none, whatever is done while a line stands. (Prints how long nothing or both stood.)
    func testOneOfTheTwoDrawsTheLinesOfAnMP4() throws {
        let film = try SB209.film(scratch, "Who.mp4", seconds: 12, size: "640x360", subtitles: [.init("inside"), .init("dedans", "fra")])
        let r = room()
        XCTAssertTrue(r.open(film)); r.wait(0.4)
        let engine = try XCTUnwrap(r.model.engine as? NativeEngine)
        r.model.selectSubtitleTrack(try XCTUnwrap(r.model.embeddedSubtitleTracks.first { $0.title.contains("English") && !$0.isForced }?.id))
        r.model.seek(to: 3.4)
        func now() -> String {
            let system = SB209.systemLines(r.model).isEmpty ? 0 : 1, own = r.model.activeCues.isEmpty ? 0 : 1
            return "\(system) by the system, \(own) by Reel" + (own == 1 ? " (\(r.model.activeCues[0].text ?? ""))" : "")
        }
        func demand(_ what: String, _ words: String?) {
            r.wait(4) { r.model.activeCues.first?.text == words && SB209.systemLines(r.model).isEmpty == (words != nil || !what.contains("small")) }
            r.wait(0.3)
            SB209.say("WHO \(what): \(now())")
            XCTAssertEqual(r.model.activeCues.first?.text, words, what)
            XCTAssertEqual(SB209.systemLines(r.model).isEmpty, !what.contains("small window up"), "\(what): \(now())")
        }
        demand("chosen while paused", "inside 3")
        r.model.setSubtitleDelay(1); demand("a second later", "inside 2")
        r.model.setSubtitleDelay(0); demand("in time again", "inside 3")
        r.model.selectSubtitleTrack(nil); demand("off", nil)
        r.model.selectSubtitleTrack(r.model.embeddedSubtitleTracks.first { $0.title.contains("French") && !$0.isForced }?.id); demand("another track", "dedans 3")
        engine.pictureInPictureChanged(true); demand("small window up", nil)
        engine.pictureInPictureChanged(false); demand("small window gone", "dedans 3")
        r.model.seek(to: 7.4); demand("a jump", "dedans 7")
        r.model.stepFrame(forward: true); demand("a step", "dedans 7")
        XCTAssertNil(r.model.subtitleDelayUnavailableReason); XCTAssertNil(r.model.subtitleSizeUnavailableReason)
        // In time while it plays.
        r.model.play(); r.wait(0.5)
        var late: [Double] = [], last = r.model.activeCues.first?.text
        r.wait(3.2) {
            let text = r.model.activeCues.first?.text
            if text != last { last = text; if let text, let n = Double(text.split(separator: " ")[1]) { late.append((r.model.engine?.currentTime ?? 0) - n) } }
            return false
        }
        SB209.say("WHO in time: \(late.map { String(format: "%.0f ms", $0 * 1000) })")
        XCTAssertGreaterThanOrEqual(late.count, 2)
    }

    // MARK: After the check

    /// Who has captions "always on" in System Settings has asked for them: what the system player puts on over sound in the viewer's own language stays.
    func testCaptionsAlwaysOnLeaveWhatTheSystemPutsOn() throws {
        let film = try SB209.film(scratch, "Always.mp4", seconds: 8, subtitles: [.init("inside")])
        for always in [false, true] {
            ForcedSubtitleRule.captionsAlwaysOn = { always }
            let r = room { $0.preferredAudioLanguage = "en" }
            XCTAssertTrue(r.open(film, autoplay: true))
            r.wait(2.5) { always && !r.model.activeCues.isEmpty }
            XCTAssertEqual(!r.model.activeCues.isEmpty || !SB209.systemLines(r.model).isEmpty, always, "always on \(always): chosen \(r.model.selectedSubtitleTrackID ?? "none")")
            r.end(); rooms.removeAll { $0 === r }
        }
    }

    /// A track whose lines are partly marked as forced is offered twice; the "Forced" one has no stream of its own and is refused plainly as the second track.
    func testTheForcedLinesOfATrackCannotBeTheSecondTrack() throws {
        let film = try SB209.film(scratch, "Second.mp4", seconds: 4, subtitles: [.init("inside")])
        try SB209.setTextFlags(film, 0x4000_0000)
        let r = room { $0.forcedSubtitleRule = false }
        XCTAssertTrue(r.open(film)); r.wait(0.5)
        r.model.selectSubtitleTrack(nil); r.wait(0.2)
        let tracks = r.model.embeddedSubtitleTracks
        XCTAssertEqual(tracks.map(\.title), ["English", "English Forced"])
        let forced = try XCTUnwrap(tracks.first { $0.isForced }), full = try XCTUnwrap(tracks.first { !$0.isForced })
        XCTAssertNil(r.model.secondSubtitleUnavailableReason(for: full.id))
        XCTAssertEqual(r.model.secondSubtitleUnavailableReason(for: forced.id), SecondSubtitleReason.unreadable)
    }

    /// No track is called "Forced" twice, neither in the system player's list nor in the extended engine's.
    func testNoTrackIsCalledForcedTwice() throws {
        let film = try SB209.film(scratch, "Twice.mp4", seconds: 4, subtitles: [.init("one", "eng", "Forced"), .init("two", "eng", "Forced signs")])
        var data = try Data(contentsOf: film), at = data.startIndex
        while let found = data.range(of: Data("tx3g".utf8), in: at..<data.endIndex) {
            data[found.upperBound + 8] = 0xC0   // all lines are forced
            at = found.upperBound
        }
        try data.write(to: film)
        for mode in [EngineSelector.Mode.native, .extended] {
            let r = room(mode)
            XCTAssertTrue(r.open(film)); r.wait(0.5)
            let titles = r.model.embeddedSubtitleTracks.map(\.title)
            SB209.say("TWICE \(mode): \(titles)")
            XCTAssertEqual(titles.count, 2, "\(mode): \(titles)")
            for title in titles { XCTAssertEqual(title.lowercased().components(separatedBy: "forced").count, 2, "\(mode): \(title)") }
            r.end(); rooms.removeAll { $0 === r }
        }
    }

    /// A file's own name "Forced" and the file's mark for the same: the extended engine's line says it once.
    func testAStreamCalledForcedIsNotCalledForcedAgain() {
        for name in ["Forced", "English (forced)", "Signs"] {
            var stream = StreamInfo(index: 2, kind: .subtitle, codecName: "subrip")
            stream.title = name; stream.language = "en"; stream.isForced = true
            XCTAssertEqual(stream.displayName.lowercased().components(separatedBy: "forced").count, 2, stream.displayName)
        }
    }

    /// What Settings and the list of features say about who draws the subtitles of an MP4.
    func testTheTextsSayWhoDrawsTheLines() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (file, old) in [("Sources/Reel/Views/SettingsView.swift", "AVFoundation draws"), ("docs/FEATURES.md", "AVFoundation draws"), ("docs/FEATURES.md", "system subtitles")] {
            XCTAssertFalse(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8).contains(old), "\(file): \(old)")
        }
    }
}
