import AVFoundation
import XCTest
@testable import Reel

// MARK: - Matching (pure)

final class SeriesMatchingTests: XCTestCase {
    private func audio(_ id: String, _ title: String, _ language: String?, channels: Int = 2) -> TrackCandidate {
        TrackCandidate(id: id, title: title, language: language, channels: channels)
    }

    private func sub(_ id: String, _ title: String, _ language: String?, forced: Bool = false, sdh: Bool = false) -> TrackCandidate {
        TrackCandidate(id: id, title: title, language: language, isForced: forced, isHearingImpaired: sdh)
    }

    // MARK: Audio

    func testLanguageTagsAllMeanTheSameLanguage() {
        let previous = SeriesAudioChoice(language: "en", channels: 6, title: nil, isCommentary: false)
        let tags: [(String?, String)] = [("eng", "Track"), ("en", "Track"), ("en-US", "Track"), ("English", "Track"), (nil, "English · AC3"), ("und", "English")]
        for (tag, title) in tags {
            let pool = [audio("a:0", "Deutsch", "ger", channels: 6), audio("a:1", title, tag, channels: 6)]
            XCTAssertEqual(SeriesMatching.audio(previous, in: pool)?.id, "a:1", "tag \(tag ?? "none") title \(title)")
        }
        // A recorded pick uses the same normalized code whatever the file called it.
        for tag in ["eng", "en", "en-GB", "English"] {
            XCTAssertEqual(SeriesMatching.audioChoice(from: audio("a:1", "Main", tag)).language, "en", tag)
        }
    }

    func testTheSameLayoutBeatsAnotherOneOfTheSameLanguage() {
        let pool = [audio("a:0", "English · AAC · stereo", "eng", channels: 2), audio("a:1", "English · AC3 · 5.1", "eng", channels: 6)]
        let surround = SeriesAudioChoice(language: "en", channels: 6, title: nil, isCommentary: false)
        let stereo = SeriesAudioChoice(language: "en", channels: 2, title: nil, isCommentary: false)
        XCTAssertEqual(SeriesMatching.audio(surround, in: pool)?.id, "a:1")
        XCTAssertEqual(SeriesMatching.audio(stereo, in: pool)?.id, "a:0")
        XCTAssertEqual(SeriesMatching.audio(surround, in: pool.reversed())?.id, "a:1", "the order of the file does not matter")
        // 7.1 asked, only 5.1 and stereo there: the other surround layout is the closer one.
        let big = SeriesAudioChoice(language: "en", channels: 8, title: nil, isCommentary: false)
        XCTAssertEqual(SeriesMatching.audio(big, in: pool)?.id, "a:1")
    }

    func testAnEquivalentWithAnotherLayoutIsStillTheLanguage() {
        let only = [audio("a:0", "English · AAC · stereo", "eng", channels: 2), audio("a:1", "Deutsch", "ger", channels: 2)]
        let surround = SeriesAudioChoice(language: "en", channels: 6, title: nil, isCommentary: false)
        XCTAssertEqual(SeriesMatching.audio(surround, in: only)?.id, "a:0", "5.1 on the last episode, stereo of the same language here")
        // Unknown channel counts (the system player does not say) still match on language and title.
        let unknown = SeriesAudioChoice(language: "en", channels: 0, title: nil, isCommentary: false)
        XCTAssertEqual(SeriesMatching.audio(unknown, in: only)?.id, "a:0")
    }

    func testTheTitleBreaksTiesBetweenTracksOfOneLayout() {
        let pool = [audio("a:0", "English · Original", "eng", channels: 6), audio("a:1", "English · Remastered", "eng", channels: 6)]
        let previous = SeriesAudioChoice(language: "en", channels: 6, title: "English · remastered", isCommentary: false)
        XCTAssertEqual(SeriesMatching.audio(previous, in: pool)?.id, "a:1")
    }

    func testCommentaryIsNeverAnEquivalentUnlessItWasTheChoice() {
        let pool = [audio("a:0", "English commentary by the director", "eng", channels: 2), audio("a:1", "English · AAC", "eng", channels: 2),
                    audio("a:2", "Audio Description", "eng", channels: 2)]
        let main = SeriesAudioChoice(language: "en", channels: 2, title: nil, isCommentary: false)
        XCTAssertEqual(SeriesMatching.audio(main, in: pool)?.id, "a:1")
        XCTAssertNil(SeriesMatching.audio(main, in: [pool[0], pool[2]]), "only commentary and description tracks: nothing to carry")
        let commentary = SeriesAudioChoice(language: "en", channels: 2, title: "English commentary by the director", isCommentary: true)
        XCTAssertEqual(SeriesMatching.audio(commentary, in: pool)?.id, "a:0")
        XCTAssertNil(SeriesMatching.audio(commentary, in: [pool[1]]), "a commentary is never replaced by the main track")
        XCTAssertTrue(SeriesMatching.audioChoice(from: pool[0]).isCommentary)
        XCTAssertFalse(SeriesMatching.audioChoice(from: pool[1]).isCommentary)
    }

    func testMissingTracksCarryNothing() {
        let japanese = SeriesAudioChoice(language: "ja", channels: 2, title: nil, isCommentary: false)
        XCTAssertNil(SeriesMatching.audio(japanese, in: [audio("a:0", "English", "eng")]))
        XCTAssertNil(SeriesMatching.audio(japanese, in: []))
        // A choice without a language is recognized by its exact title only.
        let untagged = SeriesAudioChoice(language: nil, channels: 2, title: "Track 2", isCommentary: false)
        XCTAssertEqual(SeriesMatching.audio(untagged, in: [audio("a:0", "Track 1", nil), audio("a:1", "track 2", nil)])?.id, "a:1")
        XCTAssertNil(SeriesMatching.audio(untagged, in: [audio("a:0", "Track 1", nil)]))
        XCTAssertNil(SeriesMatching.audio(SeriesAudioChoice(language: nil, channels: 2, title: nil, isCommentary: false), in: [audio("a:0", "Track 1", nil)]))
    }

    // MARK: Subtitles

    func testForcedAndFullSubtitlesAreDifferentKinds() {
        let pool = [sub("l:0", "English", "eng"), sub("l:1", "English forced", "eng", forced: true), sub("l:2", "Deutsch", "ger")]
        let full = SeriesSubtitleChoice(kind: .track, language: "en", isForced: false, isHearingImpaired: false)
        let forced = SeriesSubtitleChoice(kind: .track, language: "en", isForced: true, isHearingImpaired: false)
        XCTAssertEqual(SeriesMatching.subtitle(full, in: pool), .select(pool[0]))
        XCTAssertEqual(SeriesMatching.subtitle(forced, in: pool), .select(pool[1]))
        XCTAssertEqual(SeriesMatching.subtitle(full, in: pool.reversed()), .select(pool[0]))
        XCTAssertEqual(SeriesMatching.subtitle(full, in: [pool[1], pool[2]]), .none, "only a forced track of that language: a full one is not swapped for it")
        XCTAssertEqual(SeriesMatching.subtitle(forced, in: [pool[0], pool[2]]), .none)
    }

    func testHearingImpairedSubtitlesAreMatchedToTheSameKindFirst() {
        let pool = [sub("l:0", "English SDH", "eng", sdh: true), sub("l:1", "English", "eng")]
        let plain = SeriesSubtitleChoice(kind: .track, language: "en", isForced: false, isHearingImpaired: false)
        let sdh = SeriesSubtitleChoice(kind: .track, language: "en", isForced: false, isHearingImpaired: true)
        XCTAssertEqual(SeriesMatching.subtitle(plain, in: pool), .select(pool[1]))
        XCTAssertEqual(SeriesMatching.subtitle(sdh, in: pool), .select(pool[0]))
        XCTAssertEqual(SeriesMatching.subtitle(plain, in: [pool[0]]), .select(pool[0]), "the other flavor of the same language is better than none")
        XCTAssertTrue(SeriesMatching.subtitleChoice(from: sub("l:0", "English · SDH", "eng")).isHearingImpaired, "SDH in the title counts (the system player says it there)")
    }

    func testOffExternalAndMissingSubtitles() {
        XCTAssertEqual(SeriesMatching.subtitle(.off, in: [sub("l:0", "English", "eng")]), .off)
        XCTAssertEqual(SeriesMatching.subtitle(.off, in: []), .off)
        XCTAssertEqual(SeriesMatching.subtitle(SeriesSubtitleChoice(kind: .external, language: nil, isForced: false, isHearingImpaired: false), in: [sub("l:0", "English", "eng")]), .none)
        let french = SeriesSubtitleChoice(kind: .track, language: "fr", isForced: false, isHearingImpaired: false)
        XCTAssertEqual(SeriesMatching.subtitle(french, in: [sub("l:0", "English", "eng")]), .none)
        XCTAssertEqual(SeriesMatching.subtitle(french, in: []), .none)
        XCTAssertEqual(SeriesMatching.subtitle(SeriesSubtitleChoice(kind: .track, language: nil, isForced: false, isHearingImpaired: false), in: [sub("l:0", "English", "eng")]), .none)
    }

    // MARK: Words

    func testTheMessage() {
        typealias C = SeriesMatching.Carried
        XCTAssertNil(C().message)
        XCTAssertEqual(C(audio: "English 5.1", subtitle: "English subtitles").message, "Using English 5.1 and English subtitles from the last episode")
        XCTAssertEqual(C(audio: "English stereo").message, "Using English stereo from the last episode")
        XCTAssertEqual(C(subtitle: "no subtitles").message, "Using no subtitles from the last episode")
        XCTAssertEqual(C(settings: true).message, "Using your timing and picture settings from the last episode")
        XCTAssertEqual(C(audio: "German 5.1", subtitle: "English forced subtitles", settings: true).message,
                       "Using German 5.1, English forced subtitles and your timing and picture settings from the last episode")
        XCTAssertEqual([0, 1, 2, 6, 8, 10].map(SeriesMatching.channelText), [nil, "mono", "stereo", "5.1", "7.1", "10 channels"])
        XCTAssertEqual(SeriesMatching.audioText(audio("a:0", "x", "ger", channels: 6)), "German 5.1")
        XCTAssertEqual(SeriesMatching.audioText(audio("a:0", "Director commentary", "eng")), "the English commentary")
        XCTAssertEqual(SeriesMatching.subtitleText(sub("l:0", "x", "fre", forced: true)), "French forced subtitles")
        XCTAssertEqual(SeriesMatching.subtitleText(sub("l:0", "x", "eng", sdh: true)), "English SDH subtitles")
    }
}

// MARK: - The store

@MainActor
final class SeriesStoreTests: XCTestCase {
    private func prefs() -> Preferences { Preferences(defaults: MemoryDefaults()) }

    func testTheKeyIsAHashOfTheFolderAndNothingElse() {
        let a = URL(fileURLWithPath: "/Volumes/Media/Shows/Private Show Name/Season 1/Episode 1.mkv")
        let b = URL(fileURLWithPath: "/Volumes/Media/Shows/Private Show Name/Season 1/Episode 2.mkv")
        let other = URL(fileURLWithPath: "/Volumes/Media/Shows/Private Show Name/Season 2/Episode 1.mkv")
        let keyA = SeriesFolderKey.key(for: a), keyB = SeriesFolderKey.key(for: b), keyOther = SeriesFolderKey.key(for: other)
        XCTAssertNotNil(keyA)
        XCTAssertEqual(keyA, keyB, "two episodes of one folder share it")
        XCTAssertNotEqual(keyA, keyOther)
        XCTAssertEqual(keyA?.count, 64)
        XCTAssertNil(SeriesFolderKey.key(for: URL(string: "https://example.com/show/ep1.mkv")!), "a stream has no folder")
        // Nothing the store keeps carries a name.
        let store = MemoryDefaults()
        let p = Preferences(defaults: store)
        p.updateSeriesChoices(for: a) { $0.audio = SeriesAudioChoice(language: "en", channels: 6, title: nil, isCommentary: false) }
        p.updateRememberedTracks(for: a) { $0.subtitleDelay = 1 }   // the per-file store is keyed by the full path: only the series store is judged here
        var defaults = ""
        for key in ["seriesChoices", "seriesChoicesOrder"] {
            if let dictionary = store.dictionary(forKey: key) {
                for (k, v) in dictionary { defaults += k + String(data: v as? Data ?? Data(), encoding: .utf8)! }
            }
            defaults += (store.stringArray(forKey: key) ?? []).joined()
        }
        for secret in ["Private Show Name", "Season 1", "Episode 1", "Media"] { XCTAssertFalse(defaults.contains(secret), "\(secret) is stored") }
        XCTAssertEqual(p.seriesChoices(for: b)?.audio?.language, "en")
        XCTAssertNil(p.seriesChoices(for: other))
    }

    func testAtMostTwoHundredFoldersAndTheMostRecentStay() {
        let p = prefs()
        let folders = (0..<205).map { URL(fileURLWithPath: "/shows/s\($0)/ep.mkv") }
        for url in folders { p.updateSeriesChoices(for: url) { $0.audioDelay = 0.5 } }
        XCTAssertEqual(p.seriesFolderCount, 200)
        for url in folders.prefix(5) { XCTAssertNil(p.seriesChoices(for: url)) }
        for url in folders.dropFirst(5) { XCTAssertNotNil(p.seriesChoices(for: url)) }
        // Touching a folder makes it the newest.
        p.updateSeriesChoices(for: folders[5]) { $0.subtitleDelay = 1 }
        p.updateSeriesChoices(for: URL(fileURLWithPath: "/shows/new/ep.mkv")) { $0.audioDelay = 1 }
        XCTAssertNotNil(p.seriesChoices(for: folders[5]))
        XCTAssertNil(p.seriesChoices(for: folders[6]))
    }

    func testChoicesSurviveAnotherUpdateAndAnUnreadableEntryIsIgnored() {
        let p = prefs()
        let url = URL(fileURLWithPath: "/shows/a/ep.mkv")
        p.updateSeriesChoices(for: url) { $0.audio = SeriesAudioChoice(language: "de", channels: 2, title: "x", isCommentary: false) }
        p.updateSeriesChoices(for: url) { $0.subtitle = .off }
        XCTAssertEqual(p.seriesChoices(for: url)?.audio?.language, "de")
        XCTAssertEqual(p.seriesChoices(for: url)?.subtitle, SeriesSubtitleChoice.off)
        let defaults = MemoryDefaults()
        defaults.set(["\(SeriesFolderKey.key(for: url)!)": Data("not json".utf8)], forKey: "seriesChoices")
        XCTAssertNil(Preferences(defaults: defaults).seriesChoices(for: url))
    }

    func testTheSwitchesAndTheirDefaults() {
        let p = prefs()
        XCTAssertTrue(p.carrySeriesChoices, "on by default")
        XCTAssertFalse(p.carrySeriesSpeed, "speed is off by default")
        let defaults = MemoryDefaults()
        let q = Preferences(defaults: defaults)
        q.carrySeriesChoices = false
        q.carrySeriesSpeed = true
        let again = Preferences(defaults: defaults)
        XCTAssertFalse(again.carrySeriesChoices)
        XCTAssertTrue(again.carrySeriesSpeed)
    }
}

// MARK: - Engine level

@MainActor
final class SeriesEngineTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func srt() throws -> URL { try Fixtures.srt() }

    private func folder(_ name: String) throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("series-\(name)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Episode 1: audio English stereo, English 5.1, German stereo, an English commentary; subtitles English, English forced, German.
    /// Episode 2 lists the same things in another order, with titles in other words.
    private func episodes(into dir: URL) throws -> (URL, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let sub = try srt().path
        func build(_ name: String, audioOrder: [Int], subOrder: [Int]) throws -> URL {
            // Inputs 2...5 are the audio tracks (0 picture, 1 the standard tone), 6...8 the subtitles.
            let audioSpecs: [(String, String, String)] = [   // layout source, language, title
                ("sine=frequency=330:sample_rate=48000", "eng", "Stereo Main"),
                ("anullsrc=channel_layout=5.1:sample_rate=48000", "eng", "Surround Main"),
                ("sine=frequency=550:sample_rate=48000", "ger", "Deutsch Stereo"),
                ("sine=frequency=660:sample_rate=48000", "eng", "Director Commentary"),
            ]
            let subSpecs: [(String, String, Bool)] = [("eng", "English", false), ("eng", "English Forced", true), ("ger", "Deutsch", false)]
            var args: [String] = []
            for spec in audioSpecs { args += ["-f", "lavfi", "-i", spec.0] }
            for _ in subSpecs { args += ["-i", sub] }
            args += ["-map", "0:v"]
            for i in audioOrder { args += ["-map", "\(2 + i)"] }
            for i in subOrder { args += ["-map", "\(2 + audioSpecs.count + i)"] }
            args += ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "srt"]
            for (n, i) in audioOrder.enumerated() { args += ["-metadata:s:a:\(n)", "language=\(audioSpecs[i].1)", "-metadata:s:a:\(n)", "title=\(audioSpecs[i].2)"] }
            for (n, i) in subOrder.enumerated() {
                args += ["-metadata:s:s:\(n)", "language=\(subSpecs[i].0)", "-metadata:s:s:\(n)", "title=\(subSpecs[i].1)"]
                args += ["-disposition:s:\(n)", subSpecs[i].2 ? "forced" : "0"]
            }
            // Fixtures.make writes into its own folder; move the result next to its sibling.
            let made = try Fixtures.make("series-\(name)-\(dir.lastPathComponent).mkv", args, seconds: 6)
            let target = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: made, to: target) }
            return target
        }
        let one = try build("Episode 1.mkv", audioOrder: [0, 1, 2, 3], subOrder: [0, 1, 2])
        let two = try build("Episode 2.mkv", audioOrder: [2, 3, 1, 0], subOrder: [2, 1, 0])
        return (one, two)
    }

    private func makePrefs() -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.engineMode = .extended
        return p
    }

    private func ready(_ model: PlayerModel) {
        spin(15) { model.status == .ready && !model.audioTracks.isEmpty }
        spin(0.6)
    }

    private func audioTitle(_ model: PlayerModel) -> String? { model.audioTracks.first { $0.id == model.selectedAudioTrackID }?.title }
    private func subtitleTitle(_ model: PlayerModel) -> String? { model.embeddedSubtitleTracks.first { $0.id == model.selectedEmbeddedSubtitleID }?.title }
    private func track(_ model: PlayerModel, audio: Bool, containing text: String) throws -> String {
        let list = audio ? model.audioTracks : model.embeddedSubtitleTracks
        return try XCTUnwrap(list.first { $0.title.contains(text) }, "a track containing \(text) in \(list.map(\.title))").id
    }

    func testTheNextEpisodeStartsWithTheChoicesOfTheLastOneOnTheExtendedEngine() throws {
        let (one, two) = try episodes(into: try folder("a"))
        let prefs = makePrefs()
        let model = PlayerModel(preferences: prefs)
        model.open(one, autoplay: false)
        ready(model)
        model.selectAudioTrack(try track(model, audio: true, containing: "Surround Main"))
        model.selectSubtitleTrack(try XCTUnwrap(model.embeddedSubtitleTracks.first { $0.title.contains("English") && !$0.title.contains("Forced") }).id)
        model.setSubtitleDelay(0.5)
        model.setAudioDelay(0.25)
        model.setFramingMode(.fill)
        model.zoomFramingIn()
        XCTAssertEqual(prefs.seriesChoices(for: one)?.audio, SeriesAudioChoice(language: "en", channels: 6, title: model.audioTracks.first { $0.title.contains("Surround") }?.title, isCommentary: false))
        XCTAssertEqual(prefs.seriesChoices(for: one)?.subtitle?.isForced, false)
        XCTAssertEqual(prefs.seriesChoices(for: one)?.subtitle?.language, "en")

        // The same window moves on to the next episode, whose tracks are listed in another order.
        model.open(two, autoplay: false)
        ready(model)
        XCTAssertTrue(audioTitle(model)?.contains("Surround Main") == true, "the 5.1 English track, not the track at the same index: \(audioTitle(model) ?? "none")")
        XCTAssertTrue(subtitleTitle(model)?.contains("English") == true && subtitleTitle(model)?.contains("Forced") == false, "the full English subtitles, not the forced ones listed before them: \(subtitleTitle(model) ?? "none")")
        XCTAssertEqual(model.subtitleDelay, 0.5)
        XCTAssertEqual(model.audioDelay, 0.25)
        XCTAssertEqual(model.framing.mode, .fill)
        XCTAssertEqual(model.framing.zoomSteps, 1)
        XCTAssertEqual(model.hud?.text, "Using English 5.1, English subtitles and your timing and picture settings from the last episode")
        XCTAssertNil(prefs.rememberedTracks(for: two), "carrying writes nothing for the new file itself")
        XCTAssertEqual(try XCTUnwrap(model.engine as? HybridEngine).audioDelay, 0.25, "the engine got the carried delay")

        // A new window and a third open from the folder get it too.
        let other = PlayerModel(preferences: prefs)
        other.open(two, autoplay: false)
        ready(other)
        XCTAssertTrue(audioTitle(other)?.contains("Surround Main") == true)
        model.shutdown(); other.shutdown()
    }

    func testTheFilesOwnChoicesAlwaysWinAndASwitchOrAnotherFolderCarriesNothing() throws {
        let (one, two) = try episodes(into: try folder("b"))
        let prefs = makePrefs()
        let model = PlayerModel(preferences: prefs)
        model.open(one, autoplay: false)
        ready(model)
        model.selectAudioTrack(try track(model, audio: true, containing: "Surround Main"))
        model.selectSubtitleTrack(try track(model, audio: false, containing: "English Forced"))
        model.setAudioDelay(0.25)
        model.setFramingMode(.fill)

        // Own remembered audio and an own delay of zero beat the series.
        prefs.updateRememberedTracks(for: two) {
            $0.audio = TrackChoice(kind: .track, id: nil, language: "de", title: "Deutsch Stereo")
            $0.setReset("audioDelay", true)
        }
        model.open(two, autoplay: false)
        ready(model)
        XCTAssertTrue(audioTitle(model)?.contains("Deutsch Stereo") == true, "the file's own audio choice wins: \(audioTitle(model) ?? "none")")
        XCTAssertTrue(subtitleTitle(model)?.contains("English Forced") == true, "what the file has no choice for still comes from the series")
        XCTAssertEqual(model.audioDelay, 0, "a deliberate return to zero on this file wins over the series")
        XCTAssertEqual(model.framing.mode, .fill)
        model.shutdown()

        // Switch off: nothing carried, nothing said.
        let off = makePrefs(); off.carrySeriesChoices = false
        let m1 = PlayerModel(preferences: off)
        m1.open(one, autoplay: false); ready(m1)
        m1.selectAudioTrack(try track(m1, audio: true, containing: "Surround Main"))
        XCTAssertNil(off.seriesChoices(for: one), "nothing is recorded with the switch off")
        m1.open(two, autoplay: false); ready(m1)
        XCTAssertFalse(audioTitle(m1)?.contains("Surround Main") == true)
        XCTAssertFalse(m1.hud?.text?.hasPrefix("Using") == true, "nothing is said (what shows is the earlier pick's own message)")
        m1.shutdown()

        // Another folder has no memory.
        let elsewhere = try folder("c")
        let copy = elsewhere.appendingPathComponent("Episode 2.mkv")
        try FileManager.default.copyItem(at: two, to: copy)
        let m2 = PlayerModel(preferences: prefs)
        m2.open(copy, autoplay: false); ready(m2)
        XCTAssertEqual(m2.framing, Framing())
        XCTAssertEqual(m2.subtitleDelay, 0)
        m2.shutdown()
    }

    func testNoEquivalentFallsBackToTheLanguagePreferenceAndSaysNothing() throws {
        let (one, two) = try episodes(into: try folder("d"))
        let prefs = makePrefs()
        prefs.preferredAudioLanguage = "de"
        let model = PlayerModel(preferences: prefs)
        // The last episode's choice was Japanese: nothing like it here.
        prefs.updateSeriesChoices(for: one) {
            $0.audio = SeriesAudioChoice(language: "ja", channels: 2, title: "Japanese", isCommentary: false)
            $0.subtitle = SeriesSubtitleChoice(kind: .track, language: "ja", isForced: false, isHearingImpaired: false)
        }
        model.open(two, autoplay: false)
        ready(model)
        XCTAssertTrue(audioTitle(model)?.contains("Deutsch") == true, "the language preference decided: \(audioTitle(model) ?? "none")")
        XCTAssertFalse(model.hud?.text?.hasPrefix("Using") == true, "nothing carried, nothing said")
        model.shutdown()
    }

    func testSubtitlesOffAndTheSpeedSwitch() throws {
        let (one, two) = try episodes(into: try folder("e"))
        let prefs = makePrefs()
        prefs.preferredSubtitleLanguage = "en"
        let model = PlayerModel(preferences: prefs)
        model.open(one, autoplay: false); ready(model)
        model.selectSubtitleTrack(nil)
        model.rate = 1.5
        XCTAssertNil(prefs.seriesChoices(for: one)?.rate, "speed is not recorded while its switch is off")
        model.open(two, autoplay: false); ready(model)
        XCTAssertNil(subtitleTitle(model), "subtitles stay off although the language preference would turn them on")
        XCTAssertEqual(model.rate, 1.5, "the rate of the window itself is unchanged by opening a file (as before)")
        model.shutdown()

        prefs.carrySeriesSpeed = true
        let m = PlayerModel(preferences: prefs)
        m.open(one, autoplay: false); ready(m)
        m.rate = 1.25
        XCTAssertEqual(prefs.seriesChoices(for: one)?.rate, 1.25)
        let fresh = PlayerModel(preferences: prefs)
        fresh.open(two, autoplay: false); ready(fresh)
        XCTAssertEqual(fresh.rate, 1.25, "with the switch on a new window starts at the last episode's speed")
        XCTAssertTrue(fresh.hud?.text?.contains("timing and picture") == true || fresh.hud != nil)
        m.shutdown(); fresh.shutdown()
    }

    /// The system player: English audio and English subtitles picked on one episode; the next one lists its tracks the other way round.
    func testTheNextEpisodeStartsWithTheChoicesOfTheLastOneOnTheNativeEngine() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("Fixtures/subs-movtext.mp4")
        let dir = try folder("n")
        let one = dir.appendingPathComponent("Episode 1.mp4")
        try FileManager.default.copyItem(at: source, to: one)
        // Episode 2: the same tracks, in reverse order.
        let reordered = try Fixtures.transcode(source, to: "series-native-\(dir.lastPathComponent).mp4",
                                               ["-map", "0:v", "-map", "0:a:1", "-map", "0:a:0", "-map", "0:s:2", "-map", "0:s:1", "-map", "0:s:0", "-c", "copy"])
        let two = dir.appendingPathComponent("Episode 2.mp4")
        try FileManager.default.copyItem(at: reordered, to: two)

        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = .native
        let model = PlayerModel(preferences: prefs)
        model.open(one, autoplay: false)
        spin(15) { model.status == .ready && model.audioTracks.count >= 2 && !model.embeddedSubtitleTracks.isEmpty }
        spin(0.8)
        XCTAssertEqual(model.engineKind, .native)
        // English audio and English subtitles: the reversed second episode lists German first (and flags its German subtitles as the default),
        // so only the carried choice can bring English back.
        let german = try XCTUnwrap(model.audioTracks.first { $0.language == "en" }, "\(model.audioTracks)")
        let french = try XCTUnwrap(model.embeddedSubtitleTracks.first { $0.language == "en" }, "\(model.embeddedSubtitleTracks)")
        model.selectAudioTrack(german.id)
        model.selectSubtitleTrack(french.id)
        model.open(two, autoplay: false)
        spin(15) { model.status == .ready && model.audioTracks.count >= 2 && !model.embeddedSubtitleTracks.isEmpty }
        spin(1.0)
        let audio = model.audioTracks.first { $0.id == model.selectedAudioTrackID }
        let subtitle = model.embeddedSubtitleTracks.first { $0.id == model.selectedEmbeddedSubtitleID }
        XCTAssertEqual(audio?.language, "en", "English audio, wherever the file lists it")
        XCTAssertEqual(subtitle?.language, "en")
        XCTAssertNotEqual(audio?.id, german.id, "a different position than on the last episode: matched by language, not by index")
        XCTAssertNotNil(model.hud?.text)
        XCTAssertTrue(model.hud?.text?.hasPrefix("Using English") == true, model.hud?.text ?? "no message")
        model.shutdown()
    }
}
