import XCTest
@testable import Reel

/// Remembered audio/subtitle choices, language preferences and window frame clamping.
@MainActor
final class RememberTests: XCTestCase {
    private func makePrefs() -> Preferences {
        let name = "reel.remember.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        return Preferences(defaults: defaults)
    }

    private let audio = [
        TrackCandidate(id: "s:1", title: "English · AAC · stereo", language: "eng"),
        TrackCandidate(id: "s:2", title: "German · AC3 · 5.1", language: "ger"),
        TrackCandidate(id: "s:3", title: "Commentary · English · AAC", language: "eng"),
    ]
    private let subs = [
        TrackCandidate(id: "s:4", title: "English · SRT", language: "eng"),
        TrackCandidate(id: "s:5", title: "English forced · SRT", language: "eng", isForced: true),
        TrackCandidate(id: "s:6", title: "French · SRT", language: "fre"),
    ]

    func testChoiceIsStoredAndReapplied() throws {
        let prefs = makePrefs()
        let url = URL(fileURLWithPath: "/tmp/movie.mkv")
        let choice = TrackMatching.choice(for: "s:2", in: audio)
        XCTAssertEqual(choice.language, "de")
        prefs.updateRememberedTracks(for: url) { $0.audio = choice }
        let stored = try XCTUnwrap(prefs.rememberedTracks(for: url))
        XCTAssertEqual(TrackMatching.decideAudio(remembered: stored.audio, preferred: "", candidates: audio, currentID: "s:1"), .select("s:2"))
        XCTAssertEqual(TrackMatching.decideAudio(remembered: stored.audio, preferred: "", candidates: audio, currentID: "s:2"), .keep)
        // Audio and subtitle are stored independently and survive another update.
        prefs.updateRememberedTracks(for: url) { $0.subtitle = TrackChoice(kind: .off) }
        XCTAssertEqual(prefs.rememberedTracks(for: url)?.audio, choice)
    }

    func testReorderedTracksStillMatch() {
        let choice = TrackMatching.choice(for: "s:2", in: audio)
        // The file was re-muxed: the German track is now stream 7 (same title and language).
        let shuffled = [audio[0], TrackCandidate(id: "s:7", title: audio[1].title, language: "ger"), audio[2]]
        XCTAssertEqual(TrackMatching.match(choice, in: shuffled)?.id, "s:7")
    }

    func testMismatchFallsBack() {
        let choice = TrackChoice(kind: .track, id: "s:9", language: "ja", title: "Japanese · AAC")
        XCTAssertNil(TrackMatching.match(choice, in: audio))
        // No match: language preference takes over, or the engine's choice stays.
        XCTAssertEqual(TrackMatching.decideAudio(remembered: choice, preferred: "de", candidates: audio, currentID: "s:1"), .select("s:2"))
        XCTAssertEqual(TrackMatching.decideAudio(remembered: choice, preferred: "", candidates: audio, currentID: "s:1"), .keep)
        // An ambiguous language alone is not enough to guess.
        XCTAssertNil(TrackMatching.match(TrackChoice(kind: .track, id: "s:9", language: "en", title: "Other"), in: audio))
        // Same index but a different language and title is a different track.
        XCTAssertNil(TrackMatching.match(TrackChoice(kind: .track, id: "s:2", language: "fr", title: "French · AAC"), in: audio))
    }

    func testOffIsRemembered() {
        let off = TrackChoice(kind: .off)
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: off, preferred: "en", candidates: subs, currentID: "s:4"), .off)
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: off, preferred: "en", candidates: subs, currentID: nil), .keep)
        let prefs = makePrefs()
        let url = URL(fileURLWithPath: "/tmp/off.mkv")
        prefs.updateRememberedTracks(for: url) { $0.subtitle = off }
        XCTAssertEqual(prefs.rememberedTracks(for: url)?.subtitle?.kind, .off)
    }

    func testExternalSubtitleRemembered() {
        let ext = TrackChoice(kind: .external, id: "file:///tmp/a.srt", title: "a.srt")
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: ext, preferred: "", candidates: subs, currentID: nil), .external("file:///tmp/a.srt"))
        // The file is gone: fall back to the language preference.
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: ext, preferred: "fr", candidates: subs, currentID: nil, externalAvailable: { _ in false }), .select("s:6"))
    }

    func testCapAndEvictionOrder() {
        let prefs = makePrefs()
        let urls = (0..<205).map { URL(fileURLWithPath: "/tmp/file\($0).mkv") }
        for url in urls { prefs.updateRememberedTracks(for: url) { $0.audio = TrackChoice(kind: .track, id: "s:1") } }
        for url in urls.prefix(5) { XCTAssertNil(prefs.rememberedTracks(for: url)) }
        for url in urls.dropFirst(5) { XCTAssertNotNil(prefs.rememberedTracks(for: url)) }
        // Touching an entry makes it the newest; the next eviction takes the oldest remaining one.
        prefs.updateRememberedTracks(for: urls[5]) { $0.subtitle = TrackChoice(kind: .off) }
        prefs.updateRememberedTracks(for: URL(fileURLWithPath: "/tmp/new.mkv")) { $0.audio = TrackChoice(kind: .track, id: "s:2") }
        XCTAssertNil(prefs.rememberedTracks(for: urls[6]))
        XCTAssertNotNil(prefs.rememberedTracks(for: urls[5]))
    }

    func testLanguageNormalization() {
        XCTAssertEqual(TrackMatching.normalizeLanguage("eng"), "en")
        XCTAssertEqual(TrackMatching.normalizeLanguage("en-US"), "en")
        XCTAssertEqual(TrackMatching.normalizeLanguage("ger"), "de")
        XCTAssertEqual(TrackMatching.normalizeLanguage("deu"), "de")
        XCTAssertEqual(TrackMatching.normalizeLanguage("zh_Hans"), "zh")
        XCTAssertNil(TrackMatching.normalizeLanguage("und"))
        XCTAssertNil(TrackMatching.normalizeLanguage(""))
        XCTAssertEqual(TrackMatching.languageFromTitle("English"), "en")
    }

    func testAudioLanguagePreference() {
        // "en" matches tracks tagged "eng"; the first match wins and the current track is kept when it already matches.
        XCTAssertEqual(TrackMatching.decideAudio(remembered: nil, preferred: "en", candidates: audio, currentID: "s:2"), .select("s:1"))
        XCTAssertEqual(TrackMatching.decideAudio(remembered: nil, preferred: "en", candidates: audio, currentID: "s:1"), .keep)
        XCTAssertEqual(TrackMatching.decideAudio(remembered: nil, preferred: "ja", candidates: audio, currentID: "s:1"), .keep)
        XCTAssertEqual(TrackMatching.decideAudio(remembered: nil, preferred: "", candidates: audio, currentID: "s:2"), .keep)
    }

    func testSubtitleLanguagePreference() {
        // Full subtitles are preferred over forced ones in the same language.
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "en", candidates: subs.reversed(), currentID: nil), .select("s:4"))
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "fr", candidates: subs, currentID: "s:5"), .select("s:6"))
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "ja", candidates: subs, currentID: nil), .keep)
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "", candidates: subs, currentID: "s:4"), .keep)
    }

    func testSubtitlesStayOffWhenSettingIsOff() {
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "off", candidates: subs, currentID: nil), .keep)
        // An engine default that is a normal track is switched off; a forced one stays.
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "off", candidates: subs, currentID: "s:4"), .off)
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: nil, preferred: "off", candidates: subs, currentID: "s:5"), .keep)
        // A remembered pick beats the preference.
        let picked = TrackMatching.choice(for: "s:6", in: subs)
        XCTAssertEqual(TrackMatching.decideSubtitle(remembered: picked, preferred: "off", candidates: subs, currentID: nil), .select("s:6"))
    }

    func testPreferencesDefaultsAndPersistence() {
        let name = "reel.remember.defaults.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        XCTAssertTrue(prefs.rememberTracks)
        XCTAssertTrue(prefs.rememberWindow)
        XCTAssertEqual(prefs.preferredAudioLanguage, "")
        XCTAssertEqual(prefs.preferredSubtitleLanguage, "")
        prefs.preferredSubtitleLanguage = "off"
        prefs.savedWindowFrame = CGRect(x: 10, y: 20, width: 800, height: 450)
        let again = Preferences(defaults: defaults)
        XCTAssertEqual(again.preferredSubtitleLanguage, "off")
        XCTAssertEqual(again.savedWindowFrame, CGRect(x: 10, y: 20, width: 800, height: 450))
        defaults.removePersistentDomain(forName: name)
    }

    // MARK: Window frames

    private let main = CGRect(x: 0, y: 0, width: 1600, height: 900)
    private let second = CGRect(x: 1600, y: 0, width: 1200, height: 800)

    func testFrameOnVisibleScreenIsKept() {
        let frame = CGRect(x: 1700, y: 100, width: 800, height: 450)
        XCTAssertEqual(WindowFrameMemory.clamp(frame, screens: [main, second], main: main), frame)
    }

    func testFrameOnVanishedScreenCentersOnMain() {
        let frame = CGRect(x: 1700, y: 100, width: 800, height: 450)
        let result = WindowFrameMemory.clamp(frame, screens: [main], main: main)
        XCTAssertEqual(result.size, frame.size)
        XCTAssertEqual(result.midX, main.midX, accuracy: 0.5)
        XCTAssertEqual(result.midY, main.midY, accuracy: 0.5)
    }

    func testOversizeFrameIsShrunkAndMovedOnScreen() {
        let frame = CGRect(x: -300, y: -200, width: 4000, height: 3000)
        let result = WindowFrameMemory.clamp(frame, screens: [main], main: main)
        XCTAssertTrue(main.contains(result))
        XCTAssertEqual(result.width, main.width)
        XCTAssertEqual(result.height, main.height)
    }

    func testPartlyOffScreenFrameMovesBack() {
        let result = WindowFrameMemory.clamp(CGRect(x: 1400, y: 700, width: 800, height: 450), screens: [main], main: main)
        XCTAssertTrue(main.contains(result))
    }

    func testFitHeightKeepsWidthAndTopLeft() {
        let frame = CGRect(x: 100, y: 300, width: 800, height: 600)   // top edge at 900
        let result = WindowFrameMemory.fitHeight(frame, aspect: CGSize(width: 1920, height: 1080), chrome: 0, screen: main)
        XCTAssertEqual(result.width, 800)
        XCTAssertEqual(result.height, 450, accuracy: 0.001)
        XCTAssertEqual(result.minX, 100)
        XCTAssertEqual(result.maxY, 900, accuracy: 0.001)
    }

    func testFitHeightNeverExceedsScreen() {
        let frame = CGRect(x: 0, y: 0, width: 1500, height: 500)
        let result = WindowFrameMemory.fitHeight(frame, aspect: CGSize(width: 1000, height: 2000), chrome: 0, screen: main)
        XCTAssertTrue(main.contains(result))
        XCTAssertEqual(result.width / result.height, 0.5, accuracy: 0.01)
    }
}
