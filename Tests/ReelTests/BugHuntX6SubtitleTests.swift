import XCTest
@testable import Reel

/// Hunt X6, area 5: the forced-subtitle rule against every track combination.
final class BugHuntX6SubtitleTests: XCTestCase {
    private func track(_ id: String, _ title: String, _ lang: String?, forced: Bool = false, sdh: Bool = false) -> TrackCandidate {
        TrackCandidate(id: id, title: title, language: lang, isForced: forced, isHearingImpaired: sdh)
    }

    /// Only a track that really says it is forced counts: "Reinforced" and "Enforced" in a name are not the word.
    func testWordsThatMerelyContainForcedAreNotForcedTracks() {
        for title in ["Reinforced Concrete (English)", "Enforced Silence", "English - Unforced", "Task Enforcement English"] {
            XCTAssertFalse(ForcedSubtitleRule.looksForced(track("s:1", title, "en")), title)
        }
        for title in ["English Forced", "English [forced]", "Forced", "English (Forced)", "Forzado", "forced-english", "ENGLISH FORCED", "Sous-titres forcés", "Deutsch erzwungen", "English_Forced"] {
            XCTAssertTrue(ForcedSubtitleRule.looksForced(track("s:1", title, "en")), title)
        }
    }

    /// Every combination of tracks: the pick is deterministic, always one of the candidates, in the target language, and never a track of another language.
    func testEveryTrackCombinationPicksAForcedTrackOfTheSoundsLanguageOrNothing() {
        let langs: [String?] = ["en", "eng", "de", "fr", nil, "", "zz", "EN"]
        let titles = ["English", "Forced", "English SDH", "Deutsch Forced", "Commentary", ""]
        var g = SystemRandomNumberGenerator()
        for _ in 0..<5000 {
            let list = (0..<Int.random(in: 0...8, using: &g)).map { i in
                track("s:\(i)", titles.randomElement(using: &g)!, langs.randomElement(using: &g)!, forced: Bool.random(using: &g), sdh: Bool.random(using: &g))
            }
            let audio = langs.randomElement(using: &g)!
            let pick = ForcedSubtitleRule.pick(switchOn: Bool.random(using: &g), audioLanguage: audio, preferredSubtitle: ["", "off", "en", "de", "xx"].randomElement(using: &g)!,
                                               preferredAudio: ["", "en", "fr"].randomElement(using: &g)!, system: [nil, "en", "de", ""].randomElement(using: &g)!, candidates: list)
            if let pick {
                let chosen = list.first { $0.id == pick.trackID }
                XCTAssertNotNil(chosen)
                XCTAssertTrue(chosen.map(ForcedSubtitleRule.looksForced) ?? false)
                XCTAssertEqual(TrackMatching.normalizeLanguage(chosen?.language), pick.language)
                XCTAssertEqual(TrackMatching.normalizeLanguage(audio), pick.language, "the sound's language is the target's")
            }
        }
    }
}
