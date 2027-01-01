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

    /// The system player has put on a full text track of an MP4 by itself (ffmpeg marks the first one as switched on, wanted or not) over sound in the viewer's
    /// own language: nobody asked for it, and nothing in Settings does.
    var showsNeedlessTrack: Bool {
        guard needsNoTrack, let id = selectedEmbeddedSubtitleID, let shown = seriesCandidates(audio: false).first(where: { $0.id == id }) else { return false }
        return !ForcedSubtitleRule.looksForced(shown)
    }

    /// The system player's film has sound in the viewer's own language, and nothing asks for subtitles: not Settings, and not the Mac's own setting for captions
    /// ("always on"), under which what the system player puts on is wanted.
    var needsNoTrack: Bool {
        guard engineKind == .native, preferences.forcedSubtitleRule, preferences.preferredSubtitleLanguage.isEmpty, !ForcedSubtitleRule.captionsAlwaysOn(),
              let sound = TrackMatching.normalizeLanguage(seriesCandidates(audio: true).first(where: { $0.id == selectedAudioTrackID })?.language) else { return false }
        return sound == ForcedSubtitleRule.targetLanguage(preferredSubtitle: "", preferredAudio: preferences.preferredAudioLanguage, system: ForcedSubtitleRule.systemLanguage)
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
