import XCTest
@testable import Reel

/// Hunt X5, part 1: the three items hunt X4 left unfixed. Each test failed before its fix.
@MainActor
final class BugHuntX5CaptionCheckTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("capcheck") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func convert(_ source: URL, preset: ConvertPreset, ext: String, from: Double, to: Double) throws -> (ConvertCaptions.Result, URL) {
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("o-\(UUID().uuidString.prefix(5)).\(ext)"), preset: preset)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == ext }) { request.container = c }
        request.from = from; request.to = to; request.isClip = true
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        return (ConvertCaptions.finish(info: info, convertPlan: plan, request: request, output: result.url), result.url)
    }

    /// Captions only in the first twelve seconds, the clip is taken later: the clip has none, so nothing is "lost".
    func testAClipWithoutCaptionsFromASourceThatHasThemEarlierIsNotReportedAsLost() throws {
        _ = try X5.plain(seconds: 15, in: scratch, as: "plain.ts")
        let source = try X5.concatenated(["cc-708.ts", "plain.ts"], into: scratch, as: "early.ts")
        XCTAssertFalse(CaptionCarrying.channels(of: source).isEmpty, "fixture: the start has captions")
        let (r, _) = try convert(source, preset: .keepQuality, ext: "mkv", from: 16, to: 20)
        XCTAssertNotEqual(r.check?.passed, false, "detail: \(r.check?.detail ?? "-")")
    }

    /// Captions only late: the clip holds them, and the hardware encoder drops them, so the sidecar must be written.
    func testAClipWithCaptionsThatStartLateStillGetsItsSidecarOrKeepsThem() throws {
        _ = try X5.plain(seconds: 15, in: scratch, as: "plain.ts")
        let source = try X5.concatenated(["plain.ts", "cc-708.ts"], into: scratch, as: "late.ts")
        XCTAssertTrue(CaptionCarrying.channels(of: source).isEmpty, "fixture: the first seconds have no captions: \(CaptionCarrying.channels(of: source))")
        let (r, out) = try convert(source, preset: .keepQuality, ext: "mkv", from: 16.5, to: 27)
        XCTAssertEqual(r.plan.outcome, .kept, "the clip has captions and stream copy keeps them")
        XCTAssertEqual(r.check?.passed, true, r.check?.detail ?? "no check")
        XCTAssertFalse(CaptionCarrying.channels(of: out).isEmpty)
    }
}

/// Smart-folder rules with empty text: one rule for both kinds, they are ignored.
final class BugHuntX5SmartFolderTests: XCTestCase {
    private let folder = LibraryFolder(id: UUID(), path: "/Lib", bookmark: nil, added: Date())
    private func entry(_ name: String, codec: String?) -> LibraryEntry {
        var e = LibraryEntry(file: LibraryFile(path: "/Lib/\(name)", folderID: folder.id, relativeDirectory: "", name: name, size: 1, modified: Date(), added: Date()), duration: nil, progress: .unwatched, lastPlayed: nil)
        if let codec { var f = LibraryFacts(); f.codec = codec; f.hasVideo = true; e.facts = codec.isEmpty ? nil : f }
        return e
    }

    func testAnEmptyCodecRuleAndAnEmptyFolderRuleBehaveTheSame() {
        let entries = [entry("a.mkv", codec: "hevc"), entry("b.mkv", codec: nil)]
        for rule in [SmartRule.codec(""), .codec("  "), .folder(""), .folder("  ")] {
            XCTAssertTrue(rule.isIgnored, "\(rule)")
            XCTAssertEqual(SmartFolder(name: "x", rules: [rule]).filter(entries).count, 2, "\(rule) alone: every file")
            XCTAssertFalse(SmartFolder(name: "x", rules: [rule]).needsFacts, "an ignored rule needs no file facts")
        }
        // Next to a real rule the empty one changes nothing, in both match modes.
        let real = SmartRule.codec("hevc")
        for all in [true, false] {
            for empty in [SmartRule.codec(""), .folder("")] {
                XCTAssertEqual(SmartFolder(name: "x", matchAll: all, rules: [real, empty]).filter(entries).map(\.file.name), ["a.mkv"], "all=\(all) \(empty)")
            }
        }
        XCTAssertFalse(SmartRule.codec("hevc").isIgnored)
        XCTAssertFalse(SmartRule.hdr.isIgnored)
        XCTAssertEqual(SmartRule.codec("").summary, "is ignored until you type something")
    }
}

/// A disc replaced by another one under the same path must not inherit the old title and place.
@MainActor
final class BugHuntX5DiscSwapTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("discswap") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func place(_ fixtureName: String, at path: URL) throws {
        try? FileManager.default.removeItem(at: path)
        try FileManager.default.copyItem(at: X5.fixture("disc/\(fixtureName)"), to: path)
    }

    func testAnotherDiscUnderTheSamePathStartsFresh() throws {
        let disc = scratch.appendingPathComponent("Movie Night", isDirectory: true)
        try place("dvd-basic", at: disc)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let recents = RecentDiscs(defaults: MemoryDefaults())
        let second = DiscSelection.url(disc, choosing: 2)
        model.noteDiscOpened(second)
        recents.note(try XCTUnwrap(DiscDetector.detect(disc)), titleURL: second)
        model.preferences.savePosition(40, for: second, duration: 100)
        XCTAssertEqual(model.discResumeTarget(for: disc), second, "the same disc still resumes")
        XCTAssertEqual(recents.entries().first?.titleLabel, "Title 2")

        // Another disc takes the same path.
        try place("dvd-menu", at: disc)
        XCTAssertNil(model.discResumeTarget(for: disc), "a different disc does not resume the old title")
        XCTAssertNil(recents.entries().first?.titleLabel, "and the list does not show the old title number")
        XCTAssertNil(recents.entries().first?.lastTitleURL)

        // Opening the new one records it afresh.
        let other = DiscSelection.url(disc, choosing: 1)
        model.noteDiscOpened(other)
        model.preferences.savePosition(10, for: other, duration: 50)
        XCTAssertEqual(model.discResumeTarget(for: disc), other)
    }
}

/// The subtitle store: the same cue read again after a seek, this time with its end known, must close the open one.
final class BugHuntX5SubtitleStoreTests: XCTestCase {
    func testADuplicateCueThatKnowsItsEndClosesTheOpenOne() {
        let track = SubtitleTrack()
        track.add([SubtitleCue(start: 4, end: .infinity, text: "A")])
        XCTAssertEqual(track.cues(at: 7.5).compactMap(\.text), ["A"], "open until something closes it")
        track.add([SubtitleCue(start: 4, end: 7, text: "A")])
        XCTAssertEqual(track.count, 1, "still one cue")
        XCTAssertEqual(track.cues(at: 7.5).compactMap(\.text), [], "the re-read cue ended at 7")
        XCTAssertEqual(track.cues(at: 5).compactMap(\.text), ["A"])
        // The bookkeeping that bounds lookups stays right: a later open cue is found, an old one is not searched for forever.
        track.add([SubtitleCue(start: 20, end: .infinity, text: "B")])
        XCTAssertEqual(track.cues(at: 25).compactMap(\.text), ["B"])
        // A second copy that is still open changes nothing.
        track.add([SubtitleCue(start: 20, end: .infinity, text: "B")])
        XCTAssertEqual(track.count, 2)
    }

    /// A clear event stamped at the same instant as a cue starts (read in the other order after a seek) belongs to the page before it.
    func testAClearAtTheInstantACueStartsDoesNotCloseThatCue() {
        let track = SubtitleTrack()
        track.add([SubtitleCue(start: 4, end: .infinity, text: "A")])
        track.add([SubtitleCue(start: 7, end: .infinity, text: "B")])
        track.add([SubtitleCue.clear(at: 7)])
        XCTAssertEqual(track.cues(at: 5).compactMap(\.text), ["A"])
        XCTAssertEqual(track.cues(at: 7.5).compactMap(\.text), ["B"], "B starts at 7 and stays")
        XCTAssertEqual(track.all.first?.end, 7, "A ended at 7")
    }
}

@MainActor
final class BugHuntX5TeletextSeekTests: CaptionCase {
    /// A page that is on screen at the target is only complete (and emitted) when the next page starts, after the target: the pass before the
    /// target has to read on until then.
    func testPausedSeekIntoATeletextPageShowsIt() {
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.engineMode = .extended; prefs.resumePlayback = false; prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs); m.isMuted = true
        defer { m.shutdown() }
        m.open(fixture("cc-teletext-pages.ts"), autoplay: false)
        spin(10) { m.status == .ready }
        spin(5) { m.subtitleTracks.contains { $0.id.hasPrefix("s:") } }
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("s:") }!.id)
        for (t, text) in [(4.24, "Große ÄÖÜ äöü"), (7.56, "£5 and ¼ ←→"), (2.0, "Hello from Teletext\nsecond line"), (5.0, "Große ÄÖÜ äöü"), (7.56, "£5 and ¼ ←→")] {
            m.seek(to: t)
            spin(3, until: { Set(m.activeCues.compactMap(\.text)) == [text] })
            XCTAssertEqual(Set(m.activeCues.compactMap(\.text)), [text], "at \(t)")
        }
        let all = m.engine?.embeddedSubtitles?.all ?? []
        for cue in all { XCTAssertGreaterThan(cue.end, cue.start, "a zero-length cue: \(cue.start) \(cue.text ?? "")") }
    }
}
