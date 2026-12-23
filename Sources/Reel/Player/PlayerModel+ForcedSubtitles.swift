import Foundation

/// Why the subtitle track that is showing got there on its own: the Subtitles menu prints this line under the track list.
struct SubtitleWhy: Equatable {
    var trackID: String
    var text: String
}

extension PlayerModel {
    /// The forced track the rule picks for this file now (nil when the rule does not apply). The audio track is the one selected at this moment.
    func forcedSubtitlePick() -> ForcedSubtitleRule.Pick? {
        let audio = seriesCandidates(audio: true).first { $0.id == selectedAudioTrackID }
        return ForcedSubtitleRule.pick(switchOn: preferences.forcedSubtitleRule, audioLanguage: audio?.language,
                                       preferredSubtitle: preferences.preferredSubtitleLanguage, preferredAudio: preferences.preferredAudioLanguage,
                                       candidates: seriesCandidates(audio: false))
    }

    /// Records why `id` was chosen without a pick from the viewer.
    func noteSubtitleWhy(_ id: String, forced: ForcedSubtitleRule.Pick?) {
        if let forced, forced.trackID == id { subtitleWhy = SubtitleWhy(trackID: id, text: forced.why); return }
        if rememberedForFile?.subtitle != nil { subtitleWhy = SubtitleWhy(trackID: id, text: "Chosen for this video earlier"); return }
        let wanted = preferences.preferredSubtitleLanguage
        if wanted != "", wanted != "off" {
            let name = Locale(identifier: "en").localizedString(forLanguageCode: wanted) ?? wanted
            subtitleWhy = SubtitleWhy(trackID: id, text: "Your preferred subtitle language: \(name)")
        }
    }

    /// The line the Subtitles menu shows, only while that very track is still the one showing.
    var subtitleWhyLine: String? {
        guard let why = subtitleWhy, why.trackID == selectedEmbeddedSubtitleID else { return nil }
        return why.text
    }
}
