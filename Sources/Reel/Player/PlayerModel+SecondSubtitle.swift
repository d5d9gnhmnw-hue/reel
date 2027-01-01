import Foundation

/// What the window knows about the second subtitle track.
struct SecondSubtitleState {
    /// The track in the Subtitles menu's own ids ("ext:<file>", "s:3", "l1"); nil while it is off.
    var menuID: String?
    var title: String?
    /// The cues being shown. For a subtitle file or a track made on this Mac this is the very track the main picker uses; for a track inside the
    /// video it is read on a reader of its own (both engines draw it themselves, whatever the main track does).
    var track: SubtitleTrack?
    var isLoading = false
    /// Counts selections, so a slow read of an earlier pick is dropped.
    var token = 0
    /// The viewer chose the track (or turned it off) in this window: remembered and series choices no longer apply.
    var picked = false
    /// A remembered or carried choice has been looked at for this file.
    var restoreResolved = false
    /// Files a restored choice asked to be loaded (so a file that fails to load is not asked for again).
    var requestedFiles = Set<String>()
    /// Stops the whole-file read behind a track inside the video, once nobody waits for it.
    var interrupt: IOInterruptToken?
    /// The track inside the film that was on when the engine changed: the new one lists it under another name and counts the time from another moment.
    var carried: TrackChoice?
}

/// Why a track cannot be the second one (menu lines under the item; short).
enum SecondSubtitleReason {
    static let pictures = "Picture subtitles cannot be the second track"
    static let unreadable = "This track cannot be read"
    static let isMain = "Already the main track"
    static let noTracks = "No subtitle tracks"
    static let noOtherTracks = "Needs a second text track"
}

extension PlayerModel {
    // MARK: Which tracks can be second

    /// The stream behind a track id of the embedded list. The extended engine lists "s:<stream>". The native engine lists AVFoundation's options
    /// as "l:<position>": every text track of an MP4 appears twice (the track and a synthesized "Forced" variant), so the options are lined up with
    /// the streams after the variants are set aside; when that does not line up either, a language that only one stream has decides.
    func embeddedSubtitleStream(forTrackID id: String) -> StreamInfo? {
        guard let streams = info?.subtitleStreams else { return nil }
        if id.hasPrefix("s:"), let index = Int(id.dropFirst(2)) { return streams.first { $0.index == index } }
        guard id.hasPrefix("l"), let option = embeddedSubtitleTracks.first(where: { $0.id == id }), !option.isMachineMade else { return nil }
        let tracks = embeddedSubtitleTracks.filter { !$0.isMachineMade }
        if streams.count == tracks.count, let position = tracks.firstIndex(of: option) { return streams[position] }
        let sameKind = tracks.filter { $0.isForced == option.isForced }
        let streamsOfKind = streams.filter { $0.isForced == option.isForced }
        if sameKind.count == streamsOfKind.count, let position = sameKind.firstIndex(of: option) { return streamsOfKind[position] }
        // A synthesized "Forced" variant of a full track has no stream of its own to read.
        if option.isForced, streamsOfKind.isEmpty { return nil }
        let sameLanguage = streams.filter { LanguageCodes.normalize($0.language) != nil && LanguageCodes.normalize($0.language) == option.language }
        return sameLanguage.count == 1 ? sameLanguage[0] : nil
    }

    /// Why `id` (a Subtitles menu id) cannot be the second track, nil when it can.
    func secondSubtitleUnavailableReason(for id: String) -> String? {
        if id == selectedSubtitleTrackID { return SecondSubtitleReason.isMain }
        if id.hasPrefix("ext:") {
            let fileID = String(id.dropFirst(4))
            guard let external = externalSubtitles.first(where: { $0.id == fileID }) else { return SecondSubtitleReason.unreadable }
            // (A picture file beside the video is listed before it is read: its name says what it is.)
            if external.pendingStream != nil || external.track.all.contains(where: \.isBitmap) { return SecondSubtitleReason.pictures }
            return nil
        }
        // Closed captions (CC1, CC3) come out of the picture data through the first track's own reader; a stream this build cannot decode (Teletext) has no text.
        if id.hasPrefix("cc:") { return "Closed captions can only be the main track" }
        if let reason = embeddedSubtitleTracks.first(where: { $0.id == id })?.disabledReason { return reason }
        if embeddedSubtitleTracks.first(where: { $0.id == id })?.isBitmapSubtitle == true { return SecondSubtitleReason.pictures }
        guard let stream = embeddedSubtitleStream(forTrackID: id) else { return SecondSubtitleReason.unreadable }
        if stream.isBitmapSubtitle { return SecondSubtitleReason.pictures }
        guard url?.isFileURL == true else { return "Works only for files on this Mac" }
        return nil
    }

    /// Why the Second Subtitle Track menu is off, nil when it is usable.
    var secondSubtitleMenuDisabledReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        if subtitleTracks.isEmpty { return SecondSubtitleReason.noTracks }
        if subtitleTracks.count == 1, selectedSubtitleTrackID == subtitleTracks[0].id, second.menuID == nil { return SecondSubtitleReason.noOtherTracks }
        return nil
    }

    // MARK: Choosing

    /// Subtitles ▸ Second Subtitle Track ▸ (a track, or Off).
    func selectSecondSubtitleTrack(_ id: String?) {
        second.picked = true
        applySecondSubtitle(id, announce: true)
        rememberSecondPick(id)
    }

    /// Shows `id` as the second track (nil turns it off). Nothing is remembered here.
    func applySecondSubtitle(_ id: String?, announce: Bool) {
        second.token += 1
        second.interrupt?.cancel()
        second.interrupt = nil
        let token = second.token
        guard let id else {
            let was = second.menuID != nil
            second.menuID = nil; second.title = nil; second.track = nil; second.isLoading = false
            refreshSecondCues(at: displayTime)
            if announce, was { flash(symbol: "captions.bubble", text: "Second subtitles off") }
            return
        }
        if let reason = secondSubtitleUnavailableReason(for: id) {
            if announce { flash(symbol: "captions.bubble", text: reason) }
            return
        }
        let title = subtitleTracks.first { $0.id == id }?.title ?? id
        if id.hasPrefix("ext:") {
            guard let external = externalSubtitles.first(where: { $0.id == String(id.dropFirst(4)) }) else { return }
            second.menuID = id; second.title = title; second.track = external.track; second.isLoading = false
            finishSelectingSecond(title: title, announce: announce)
            return
        }
        guard let stream = embeddedSubtitleStream(forTrackID: id), let url else { return }
        second.menuID = id; second.title = title; second.track = nil; second.isLoading = true
        refreshSecondCues(at: displayTime)
        let generation = loadGeneration
        let interrupt = IOInterruptToken()
        second.interrupt = interrupt
        let load = Self.loadSecondCues, systemClock = engineKind == .native
        // Another file, a closed window or a closed video all end the wait without passing through here: looked for while the read runs.
        Task { [weak self] in
            while let self, self.loadGeneration == generation, self.second.token == token {
                if !self.second.isLoading { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
            interrupt.cancel()
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try SubtitleFile.$systemClock.withValue(systemClock) { try load(url, stream.index, interrupt) } }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, self.second.token == token else { return }
                self.second.isLoading = false
                switch result {
                case .success(let cues):
                    let track = SubtitleTrack()
                    track.add(cues)
                    self.second.track = track
                    self.finishSelectingSecond(title: title, announce: announce)
                case .failure(let error as PartialSubtitleTrack):
                    let track = SubtitleTrack()
                    track.add(error.cues)
                    self.second.track = track
                    self.refreshSecondCues(at: self.displayTime)
                    self.flash(symbol: "exclamationmark.triangle", text: "Part of the second subtitles could not be read. The rest is shown.", duration: 5)
                case .failure(let error):
                    self.second.menuID = nil; self.second.title = nil
                    self.flash(symbol: "exclamationmark.triangle", text: error.localizedDescription)
                }
            }
        }
    }

    /// The read of one subtitle track out of the video (replaced in tests).
    nonisolated(unsafe) static var loadSecondCues: @Sendable (URL, Int, IOInterruptToken) throws -> [SubtitleCue] = {
        try SubtitleFile.loadEmbedded(of: $0, streamIndex: $1, interrupt: $2)
    }

    private func finishSelectingSecond(title: String, announce: Bool) {
        refreshSecondCues(at: displayTime)
        if announce { flash(symbol: "captions.bubble", text: "Second subtitles: " + title) }
    }

    func resetSecondSubtitle() {
        second.interrupt?.cancel()
        second = SecondSubtitleState()
        secondCues = []
    }

    // MARK: Drawing

    /// The second track's lines at `time`. It follows the viewer's own delay (Subtitles Earlier / Later) like the main one; the correction that
    /// Sync Subtitles to Sound found belongs to the main track only.
    func refreshSecondCues(at time: Double) {
        guard let id = second.menuID else { if !secondCues.isEmpty { secondCues = [] }; return }
        // The track picked as the main one cannot also be the second.
        if id == selectedSubtitleTrackID {
            second.menuID = nil; second.title = nil; second.track = nil
            secondCues = []
            return
        }
        let cues = second.track?.cues(at: time - subtitleDelay) ?? []
        if cues != secondCues { secondCues = cues }
    }

    /// Text for the statistics row ("Second: English · top").
    var secondSubtitleStatisticsText: String? {
        guard let title = second.title else { return nil }
        if second.isLoading { return "\(title) · reading" }
        return "\(title) · " + (SecondSubtitleSettings.shared.position == .top ? "top" : "above main")
    }

    // MARK: Remembering

    private func rememberSecondPick(_ id: String?) {
        let id = Self.sourceOfSyncedCopy(id)
        let choice = secondChoice(for: id)
        if preferences.rememberTracks, let url {
            preferences.updateRememberedTracks(for: url) { $0.secondSubtitle = choice }
            rememberedForFile = preferences.rememberedTracks(for: url)
        }
        guard seriesActive else { return }
        let series: SeriesSubtitleChoice
        if let id, id.hasPrefix("ext:") {
            let fileID = String(id.dropFirst(4))
            if let track = translated.tracks.first(where: { $0.id == fileID }) {
                series = SeriesSubtitleChoice(kind: .translated, language: LanguageCodes.normalize(track.source), isForced: track.sourceForced, isHearingImpaired: track.sourceHearingImpaired,
                                              target: track.target, sourceKind: track.sourceKind)
            } else if fileID == GeneratedSubtitlesState.trackID {
                series = SeriesSubtitleChoice(kind: .generated, language: nil, isForced: false, isHearingImpaired: false)
            } else {
                series = SeriesSubtitleChoice(kind: .external, language: nil, isForced: false, isHearingImpaired: false)
            }
        } else if let id, let candidate = seriesCandidates(audio: false).first(where: { $0.id == id }) {
            series = SeriesMatching.subtitleChoice(from: candidate)
        } else if id == nil {
            series = .off
        } else { return }
        recordSeries { $0.secondSubtitle = series }
    }

    private func secondChoice(for id: String?) -> TrackChoice {
        guard let id else { return TrackChoice(kind: .off) }
        if id.hasPrefix("ext:") {
            let fileID = String(id.dropFirst(4))
            return TrackChoice(kind: .external, id: fileID, title: externalSubtitles.first { $0.id == fileID }?.name)
        }
        return TrackMatching.choice(for: id, in: seriesCandidates(audio: false))
    }

    /// Brings back what this file remembers (or, failing that, what the last episode used) once the tracks are known. Called whenever the list of
    /// tracks or subtitle files may have changed; does nothing after the viewer has picked, or once a choice has been looked at.
    func secondSubtitleSourcesChanged() {
        if let carried = second.carried, hasMedia, status == .ready, !embeddedSubtitleTracks.isEmpty {
            second.carried = nil
            if let found = TrackMatching.match(carried, in: seriesCandidates(audio: false)), found.id != selectedSubtitleTrackID { applySecondSubtitle(found.id, announce: false) }
        }
        guard hasMedia, !second.picked, !second.restoreResolved else { return }
        // The main subtitle's own restore runs first, so the two never fight over a track.
        if let own = rememberedForFile?.secondSubtitle {
            if restoreRemembered(own) { second.restoreResolved = true }
            return
        }
        // Nothing remembered for this file and nothing carried: nothing to bring back (a later arrival of tracks changes nothing).
        guard seriesActive, let carried = seriesCarry?.secondSubtitle else { if status == .ready { second.restoreResolved = true }; return }
        switch carried.kind {
        case .off:
            second.restoreResolved = true
        case .external, .generated, .translated:
            second.restoreResolved = true   // each episode has its own files; nothing to match by language
        case .track:
            guard !embeddedSubtitleTracks.isEmpty else { return }
            second.restoreResolved = true
            if case .select(let candidate) = SeriesMatching.subtitle(carried, in: seriesCandidates(audio: false)), candidate.id != selectedSubtitleTrackID {
                applySecondSubtitle(candidate.id, announce: false)
            }
        }
    }

    /// True when the choice is settled (shown, or cannot be); false to try again when more tracks have arrived.
    private func restoreRemembered(_ remembered: TrackChoice) -> Bool {
        let choice = resolvingSyncedCopy(remembered) ?? remembered
        switch choice.kind {
        case .off:
            return true
        case .external:
            guard let id = choice.id else { return true }
            if id == GeneratedSubtitlesState.trackID {
                guard generated.hasTrack, externalSubtitles.contains(where: { $0.id == id }) else { return false }
                applySecondSubtitle("ext:" + id, announce: false)
                return true
            }
            if id.hasPrefix(TranslatedSubtitlesState.idPrefix) {
                guard translated.tracks.contains(where: { $0.id == id }), externalSubtitles.contains(where: { $0.id == id }) else { return false }
                applySecondSubtitle("ext:" + id, announce: false)
                return true
            }
            if externalSubtitles.contains(where: { $0.id == id }) { applySecondSubtitle("ext:" + id, announce: false); return true }
            guard let fileURL = URL(string: id), fileURL.isFileURL else { return true }
            // Asked for and not here yet (a sleeping drive), while the tracks of the film changed once more: it is still to come.
            guard !second.requestedFiles.contains(id) else { return false }
            second.requestedFiles.insert(id)
            // The track arrives later and `secondSubtitleSourcesChanged` is called again. A drive that owes its answer is not read from until it gives it.
            let look = subtitleFileAnswer(fileURL)
            if look.now() == nil { restoreSubtitle(fileURL, when: look, activate: false) }
            else { loadSubtitleFile(fileURL, activate: false, source: .restored) }
            return false
        case .track:
            guard !embeddedSubtitleTracks.isEmpty else { return false }
            if let found = TrackMatching.match(choice, in: seriesCandidates(audio: false)), found.id != selectedSubtitleTrackID {
                applySecondSubtitle(found.id, announce: false)
            }
            return true
        }
    }
}
