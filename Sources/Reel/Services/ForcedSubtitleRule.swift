import Foundation
import MediaAccessibility

/// The forced-subtitle rule: when the sound of a video is in the viewer's language and the file has a forced subtitle track in that language
/// (the one that only translates foreign speech and on-screen signs), that track is shown without asking. A track counts as forced when the
/// file flags it (disposition, the system's "only forced" characteristic, DVD forced streams) or its name says so ("Forced", "Forzado", …).
///
/// It sits below what the viewer chose for this very video (remembered picks, the last episode's choices) and above the language preference,
/// and Settings ▸ Subtitles has a switch for it (on by default). Which language counts as "the viewer's": the preferred subtitle language when one
/// is set, else the preferred audio language, else the Mac's language.
enum ForcedSubtitleRule {
    struct Pick: Equatable {
        var trackID: String
        var language: String
        var why: String
    }

    /// Words in a track's name that mark it as forced, in a few languages.
    static let nameMarkers = ["forced", "forcé", "forces", "forzado", "forzati", "erzwungen", "gedwongen", "tvingad", "pakotettu", "wymuszone", "forçado", "принудительные"]

    static func looksForced(_ c: TrackCandidate) -> Bool {
        if c.isForced { return true }
        // Whole words (or words that begin with one, like "forcés"): "Reinforced" and "Enforced" are not forced tracks.
        let words = c.title.lowercased().split { !$0.isLetter }
        return words.contains { word in nameMarkers.contains { word.hasPrefix($0) } }
    }

    /// The language the rule compares the sound with.
    static func targetLanguage(preferredSubtitle: String, preferredAudio: String, system: String?) -> String? {
        if preferredSubtitle == "off" { return nil }   // the viewer wants no subtitles at all
        if preferredSubtitle != "", let l = TrackMatching.normalizeLanguage(preferredSubtitle) { return l }
        if preferredAudio != "", let l = TrackMatching.normalizeLanguage(preferredAudio) { return l }
        return TrackMatching.normalizeLanguage(system)
    }

    static var systemLanguage: String? { Locale.current.language.languageCode?.identifier }

    /// System Settings ▸ Accessibility ▸ Captions asks for captions at all times. (A test puts its own answer here: the Mac's setting is not to be changed.)
    @MainActor static var captionsAlwaysOn: () -> Bool = { MACaptionAppearanceGetDisplayType(.user) == .alwaysOn }

    /// The forced track to show, nil when the rule does not apply (switch off, sound not in the viewer's language or of unknown language,
    /// no forced track in that language).
    static func pick(switchOn: Bool, audioLanguage: String?, preferredSubtitle: String, preferredAudio: String, system: String? = systemLanguage,
                     candidates: [TrackCandidate]) -> Pick? {
        guard switchOn, let audio = TrackMatching.normalizeLanguage(audioLanguage),
              let target = targetLanguage(preferredSubtitle: preferredSubtitle, preferredAudio: preferredAudio, system: system), audio == target else { return nil }
        let forced = candidates.filter { looksForced($0) && TrackMatching.normalizeLanguage($0.language) == target }
        // A forced track for the hard of hearing is a different thing; the plain one first.
        guard let found = forced.first(where: { !$0.isHearingImpaired }) ?? forced.first else { return nil }
        let name = Locale(identifier: "en").localizedString(forLanguageCode: target) ?? target
        return Pick(trackID: found.id, language: target, why: "Forced subtitles: the sound is in \(name) (Settings ▸ Subtitles)")
    }
}
