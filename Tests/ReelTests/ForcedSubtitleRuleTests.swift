import XCTest
@testable import Reel

/// The forced-subtitle rule: the pure decision, the order against remembered picks and language preferences, and real generated files in
/// both engines (forced disposition, a forced-only track named "Forced", a mismatched sound language, per-video memory).
final class ForcedSubtitleRuleTests: XCTestCase {
    func track(_ id: String, _ title: String, _ lang: String?, forced: Bool = false, sdh: Bool = false) -> TrackCandidate {
        TrackCandidate(id: id, title: title, language: lang, isForced: forced, isHearingImpaired: sdh)
    }

    func pick(audio: String?, preferredSub: String = "en", preferredAudio: String = "", system: String? = "en", on: Bool = true, _ c: [TrackCandidate]) -> ForcedSubtitleRule.Pick? {
        ForcedSubtitleRule.pick(switchOn: on, audioLanguage: audio, preferredSubtitle: preferredSub, preferredAudio: preferredAudio, system: system, candidates: c)
    }

    // MARK: The decision

    /// Only a track the rule itself would choose is held on to; one that merely shows is left to the system, which may still change to the Mac's language.
    func testATrackThatOnlyShowsIsNotThePick() {
        let french = track("a:1", "Français", "fr"), english = track("a:2", "English", "en")
        func audio(_ preferred: String, _ shows: String?) -> Bool {
            TrackMatching.isPick(shows) { TrackMatching.decideAudio(remembered: nil, preferred: preferred, candidates: [french, english], currentID: $0) }
        }
        XCTAssertTrue(audio("fr", "a:1"))
        XCTAssertFalse(audio("ja", "a:1"), "the film has no Japanese")
        XCTAssertFalse(audio("", "a:1"), "no preference")
        XCTAssertFalse(audio("fr", nil))
        let full = track("s:2", "English", "en"), forced = track("s:3", "English", "en", forced: true), rule = pick(audio: "en", [full, forced])
        func subtitle(_ preferred: String, _ shows: String?, _ rule: ForcedSubtitleRule.Pick?) -> Bool {
            TrackMatching.isPick(shows) { TrackMatching.decideSubtitle(remembered: nil, preferred: preferred, candidates: [full, forced], currentID: $0, forced: rule) }
        }
        XCTAssertTrue(subtitle("", "s:3", rule))
        XCTAssertFalse(subtitle("", "s:3", nil))
        XCTAssertFalse(subtitle("off", "s:3", nil), "a forced track that stays under Off was the system's choice")
        XCTAssertFalse(subtitle("de", "s:2", nil))
    }

    func testFlagOrNameMakesATrackForcedAndLanguageHasToMatch() {
        let full = track("s:2", "English", "en"), flagged = track("s:3", "English", "en", forced: true), named = track("s:4", "English [Forced]", "en")
        XCTAssertEqual(pick(audio: "en", [full, flagged])?.trackID, "s:3")
        XCTAssertEqual(pick(audio: "en", [full, named])?.trackID, "s:4", "a track whose name says Forced counts without the flag")
        XCTAssertEqual(pick(audio: "en", [full, track("s:5", "Forzado", "en")])?.trackID, "s:5")
        XCTAssertNil(pick(audio: "en", [full]), "no forced track")
        XCTAssertNil(pick(audio: "en", [full, track("s:6", "Deutsch Forced", "de", forced: true)]), "a forced track in another language")
    }

    func testSoundLanguageDecides() {
        let list = [track("s:2", "English", "en"), track("s:3", "English Forced", "en", forced: true)]
        XCTAssertNotNil(pick(audio: "eng", list), "three-letter codes are understood")
        XCTAssertNil(pick(audio: "de", list), "German sound: the viewer needs the full English subtitles, not just the forced ones")
        XCTAssertNil(pick(audio: nil, list), "unknown sound language")
        XCTAssertNil(pick(audio: "en", on: false, list), "switch off")
    }

    func testTheViewersLanguageIsTheSubtitlePreferenceThenTheAudioPreferenceThenTheSystem() {
        let list = [track("s:3", "Forced", "fr", forced: true), track("s:4", "Forced", "en", forced: true)]
        XCTAssertEqual(pick(audio: "fr", preferredSub: "fr", list)?.trackID, "s:3")
        XCTAssertNil(pick(audio: "en", preferredSub: "off", preferredAudio: "en", system: "fr", list), "Subtitles preference Off: nothing is shown, forced included")
        XCTAssertEqual(pick(audio: "fr", preferredSub: "", preferredAudio: "", system: "fr", list)?.trackID, "s:3", "System default: the Mac's language")
        XCTAssertNil(pick(audio: "en", preferredSub: "", preferredAudio: "", system: "fr", list))
    }

    func testPlainForcedTrackBeatsTheOneForTheHardOfHearing() {
        let list = [track("s:3", "English SDH Forced", "en", forced: true, sdh: true), track("s:4", "English Forced", "en", forced: true)]
        XCTAssertEqual(pick(audio: "en", list)?.trackID, "s:4")
    }

    func testTheReasonNamesTheLanguage() {
        let why = pick(audio: "en", [track("s:3", "Forced", "en", forced: true)])?.why ?? ""
        XCTAssertTrue(why.contains("English"), why)
        XCTAssertTrue(why.hasPrefix("Forced subtitles"), why)
    }

    // MARK: Order against memory and preference

    func testRememberedChoiceBeatsTheRuleAndTheRuleBeatsThePreference() {
        let full = track("s:2", "English", "en"), forced = track("s:3", "English Forced", "en", forced: true)
        let rule = pick(audio: "en", [full, forced])
        // Preference alone would pick the full track (avoid forced); the rule moves to the forced one.
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "en", candidates: [full, forced], currentID: nil), .select("s:2"))
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "en", candidates: [full, forced], currentID: nil, forced: rule), .select("s:3"))
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "off", candidates: [full, forced], currentID: nil, forced: rule), .select("s:3"))
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "en", candidates: [full, forced], currentID: "s:3", forced: rule), .keep)
        // This video's own memory wins over the rule: its track, and "off".
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: TrackChoice(kind: .track, id: "s:2", language: "en", title: "English"), preferred: "en",
                                                    candidates: [full, forced], currentID: nil, forced: rule), .select("s:2"))
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: TrackChoice(kind: .off), preferred: "en", candidates: [full, forced], currentID: "s:3", forced: rule), .off)
        // A remembered track that no longer exists falls through to the rule.
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: TrackChoice(kind: .track, id: "s:9", language: "ja", title: "Japanese"), preferred: "en",
                                                    candidates: [full, forced], currentID: nil, forced: rule), .select("s:3"))
    }
}

@MainActor
final class ForcedSubtitleEngineTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// One video with one sound track in `audioLanguage` and subtitle tracks (language, title, forced flag).
    private func file(_ name: String, audioLanguage: String, subs: [(String, String, Bool)], ext: String = "mkv") throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let srt = try Fixtures.srt().path
        var args: [String] = []
        for _ in subs { args += ["-i", srt] }
        args += ["-map", "0:v", "-map", "1:a"]
        for i in subs.indices { args += ["-map", "\(2 + i)"] }
        args += ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", ext == "mp4" ? "mov_text" : "srt", "-metadata:s:a:0", "language=\(audioLanguage)"]
        for (n, s) in subs.enumerated() {
            args += ["-metadata:s:s:\(n)", "language=\(s.0)", "-metadata:s:s:\(n)", "title=\(s.1)", "-disposition:s:\(n)", s.2 ? "forced" : "0"]
        }
        return try Fixtures.make(name + "." + ext, args, seconds: 3)
    }

    private func open(_ url: URL, mode: EngineSelector.Mode = .extended, remembered: RememberedTracks? = nil, configure: (Preferences) -> Void = { _ in }) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = mode
        prefs.preferredSubtitleLanguage = "en"
        configure(prefs)
        if let remembered { prefs.updateRememberedTracks(for: url) { $0 = remembered } }
        let model = PlayerModel(preferences: prefs)
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready && !model.audioTracks.isEmpty && !model.embeddedSubtitleTracks.isEmpty }
        spin(0.6)
        return model
    }

    private func shown(_ model: PlayerModel) -> String? { model.embeddedSubtitleTracks.first { $0.id == model.selectedEmbeddedSubtitleID }?.title }

    func testAForcedFlagInEnglishSoundShowsTheForcedTrackAndSaysWhy() throws {
        let url = try file("forced-flag", audioLanguage: "eng", subs: [("eng", "English", false), ("eng", "English Plain", true), ("ger", "Deutsch", false)])
        let model = open(url)
        XCTAssertEqual(shown(model), model.embeddedSubtitleTracks.first { $0.title.contains("Plain") }?.title)
        XCTAssertTrue(model.subtitleWhyLine?.contains("Forced subtitles: the sound is in English") == true, model.subtitleWhyLine ?? "no reason")
        model.shutdown()
    }

    func testAForcedOnlyTrackNamedForcedWithoutTheFlagIsEnoughAndTheSwitchTurnsItOff() throws {
        let url = try file("forced-name", audioLanguage: "eng", subs: [("eng", "English Forced", false), ("ger", "Deutsch", false)])
        let on = open(url)
        XCTAssertEqual(shown(on)?.contains("Forced"), true)
        on.shutdown()
        let off = open(url) { $0.forcedSubtitleRule = false }
        XCTAssertFalse(off.subtitleWhyLine?.hasPrefix("Forced subtitles") == true, "switch off: the rule never speaks")
        off.shutdown()
    }

    func testForeignSoundDoesNotUseTheRuleAndShowsTheFullTrack() throws {
        let url = try file("forced-german-sound", audioLanguage: "ger", subs: [("eng", "English Forced", true), ("eng", "English", false)])
        let model = open(url)
        XCTAssertEqual(shown(model), model.embeddedSubtitleTracks.first { $0.title == "English" || ($0.title.contains("English") && !$0.title.contains("Forced")) }?.title,
                       "German sound with English preferred: the full English track, shown: \(shown(model) ?? "none")")
        XCTAssertNotEqual(model.subtitleWhyLine?.hasPrefix("Forced"), true)
        model.shutdown()
    }

    func testThisVideosOwnMemoryWinsOverTheRule() throws {
        let url = try file("forced-memory", audioLanguage: "eng", subs: [("eng", "English", false), ("eng", "English Plain", true)])
        let probe = open(url)
        let full = try XCTUnwrap(probe.embeddedSubtitleTracks.first { !$0.title.contains("Plain") })
        probe.shutdown()
        let remembered = RememberedTracks(subtitle: TrackChoice(kind: .track, id: full.id, language: "en", title: full.title))
        let model = open(url, remembered: remembered)
        XCTAssertEqual(shown(model), full.title, "the remembered full track, not the forced one")
        XCTAssertFalse(model.subtitleWhyLine?.hasPrefix("Forced") == true)
        model.shutdown()
        let off = open(url, remembered: RememberedTracks(subtitle: TrackChoice(kind: .off)))
        XCTAssertNil(off.selectedEmbeddedSubtitleID, "remembered Off beats the rule")
        off.shutdown()
    }

    func testAPickOfTheViewerClearsTheReasonLine() throws {
        let url = try file("forced-pick", audioLanguage: "eng", subs: [("eng", "English", false), ("eng", "English Plain", true)])
        let model = open(url)
        XCTAssertNotNil(model.subtitleWhyLine)
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.first { !$0.title.contains("Plain") }?.id)
        XCTAssertNil(model.subtitleWhyLine)
        model.shutdown()
    }

    func testMP4WithAForcedDispositionOnTheNativeEngineOrTheExtendedOne() throws {
        let url = try file("forced-mp4", audioLanguage: "eng", subs: [("eng", "English", false), ("eng", "English Plain", true)], ext: "mp4")
        for mode in [EngineSelector.Mode.automatic, .extended] {
            let model = open(url, mode: mode)
            XCTAssertTrue(shown(model)?.lowercased().contains("forced") == true, "\(mode): shown \(shown(model) ?? "none"), tracks \(model.embeddedSubtitleTracks.map(\.title))")
            model.shutdown()
        }
    }
}

final class ForcedRuleOffTests: XCTestCase {
    func testSubtitlesPreferenceOffMeansNoForcedTrackEither() {
        XCTAssertNil(ForcedSubtitleRule.targetLanguage(preferredSubtitle: "off", preferredAudio: "eng", system: "en"))
        let forced = TrackCandidate(id: "s:1", title: "Forced", language: "eng", isForced: true, isHearingImpaired: false)
        XCTAssertNil(ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "eng", preferredSubtitle: "off", preferredAudio: "eng", system: "en", candidates: [forced]))
    }
}
