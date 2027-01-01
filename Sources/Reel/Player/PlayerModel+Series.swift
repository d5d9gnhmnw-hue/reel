import Foundation

/// Series memory on the window's side (the matching and the store are in Services/SeriesMemory.swift): what is read as a file opens, what is
/// written when the viewer makes a choice, and the one message that says something was carried.
enum SeriesCarry {
    /// The last episode's value for `field`, when this file has no value of its own and the viewer did not deliberately set it back to the default here.
    static func value<T>(own: T?, field: String, remembered: RememberedTracks?, series: T?) -> T? {
        guard own == nil, remembered?.resetFields?.contains(field) != true else { return nil }
        return series
    }
}

extension RememberedTracks {
    /// Notes (or forgets) that the viewer set `field` back to its default on this file.
    mutating func setReset(_ field: String, _ isDefault: Bool) {
        var fields = resetFields ?? []
        if isDefault { if !fields.contains(field) { fields.append(field) } } else { fields.removeAll { $0 == field } }
        resetFields = fields.isEmpty ? nil : fields
    }
}

extension PlayerModel {
    /// Both switches: the memory builds on per-video remembering, which has its own.
    var seriesActive: Bool { preferences.carrySeriesChoices && preferences.rememberTracks }

    /// Reads what the previous episode from this folder left, as a file opens (nothing for a stream, or with the switch off).
    func loadSeriesCarry(for url: URL) {
        seriesCarried = SeriesMatching.Carried()
        seriesAnnounced = false
        let asNext = openedAsNext
        openedAsNext = false
        guard seriesActive, let entry = preferences.seriesChoices(for: url) else { seriesCarry = nil; return }
        seriesCarry = Self.carriedChoices(entry, for: url, asNext: asNext)
    }

    /// The rule for what an unrelated file takes: everything when the file is the next or previous one of a playlist (or of its folder), or has
    /// the same series name as the file the choices were made on (both with an episode or part number); otherwise only the audio and subtitle
    /// language choices. A film and its extras share a folder, not timing or picture size.
    static func carriedChoices(_ entry: SeriesChoices, for url: URL, asNext: Bool) -> SeriesChoices {
        // (The key of a title stands for one show, not for a folder that may hold several.)
        if asNext || url.isSourceItem { return entry }
        if let wanted = entry.series, wanted == SeriesFolderKey.seriesCode(for: url) { return entry }
        return entry.languageLevelOnly
    }

    /// The playback speed of the last episode, only when Settings says to carry it.
    func loadSeriesSpeed() {
        guard preferences.carrySeriesSpeed, let wanted = seriesCarry?.rate, wanted.isFinite else { return }
        let value = Float(min(max(wanted, 0.25), 4))
        guard value != rate else { return }
        applyingSeriesRate = true
        rate = value
        applyingSeriesRate = false
        seriesCarried.settings = true
    }

    /// Writes one change to the folder's entry (a file or its folder that is not a local file has none).
    func recordSeries(_ change: (inout SeriesChoices) -> Void) {
        guard seriesActive, let url, url.isFileURL || url.isSourceItem else { return }
        preferences.updateSeriesChoices(for: url, change)
    }

    func recordSeriesSpeed() {
        guard preferences.carrySeriesSpeed else { return }
        let value = Double(rate)
        recordSeries { $0.rate = value }
    }

    /// A pick made by the viewer (menu, key): the audio track by language, layout and kind, the subtitle as off, a file, or language/forced/SDH.
    func recordSeriesPick(audio: Bool, id: String?) {
        guard seriesActive else { return }
        if audio {
            guard let id, let track = seriesCandidates(audio: true).first(where: { $0.id == id }) else { return }
            let choice = SeriesMatching.audioChoice(from: track)
            recordSeries { $0.audio = choice }
        } else {
            let choice: SeriesSubtitleChoice
            if id == GeneratedSubtitlesState.trackMenuID {
                choice = SeriesSubtitleChoice(kind: .generated, language: nil, isForced: false, isHearingImpaired: false)
            } else if let id, id.hasPrefix("ext:" + TranslatedSubtitlesState.idPrefix), let track = translated.tracks.first(where: { $0.menuID == id }) {
                choice = SeriesSubtitleChoice(kind: .translated, language: LanguageCodes.normalize(track.source), isForced: track.sourceForced, isHearingImpaired: track.sourceHearingImpaired,
                                              target: track.target, sourceKind: track.sourceKind)
            } else if let id, id.hasPrefix("ext:") {
                // What the file's name says it is, so the next episode can show its own file of that kind.
                let file = externalSubtitles.first { $0.id == String(id.dropFirst(4)) }
                let named = file.flatMap { file in url.map { SubtitleSidecars.nameInfo(of: file.url, video: $0) } }
                // One of several languages of a VobSub index says which in its stream, not in its name.
                let inside = file.flatMap { $0.url.pathExtension.lowercased() == "idx" ? sidecarLanguages[$0.id] : nil }
                choice = SeriesSubtitleChoice(kind: .external, language: inside ?? named?.language, isForced: named?.forced ?? false, isHearingImpaired: named?.hearingImpaired ?? false,
                                              title: file.flatMap { file in url.flatMap { SubtitleSidecars.tag(of: file.url, video: $0) } })
            } else if let id, let track = seriesCandidates(audio: false).first(where: { $0.id == id }) {
                choice = SeriesMatching.subtitleChoice(from: track)
            } else if id == nil {
                choice = .off
            } else { return }
            recordSeries { $0.subtitle = choice }
        }
    }

    /// Says, once per file, what the previous episode's choices gave this one.
    func announceSeriesCarry() {
        guard !seriesAnnounced else { return }
        seriesAnnounced = true
        guard let text = seriesCarried.message else { return }
        flash(symbol: "arrow.turn.down.right", text: text, duration: 3.5)
    }
}
