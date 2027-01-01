import AppKit
import Foundation
import UniformTypeIdentifiers

/// Whether the language spoken in the video has a speech model on this Mac.
enum SyncLanguageState: Equatable {
    case unknown
    case ready
    case missing
    /// The speech service did not answer in time: nothing is known about the model, and it is asked again.
    case notAnswering
}

/// A correction that is in force on the selected subtitle.
struct AppliedSubtitleSync: Equatable {
    /// Which subtitle it belongs to (`PlayerModel.activeSubtitleSyncKey`).
    var key: String
    /// The correction of the cues' times: a shift in seconds and a factor (cue time c shows at rate * c + offset, then the viewer's delay on top).
    var offset: Double
    var rate: Double
    var method: SyncMethod
    var snappedRatio: String?
    /// What the shift and the factor were before it, for Undo (the viewer's own delay is never touched by a sync).
    var previousShift: Double
    var previousRate: Double
    /// Set when an embedded track was copied into an extra track to carry the factor (the id among the window's subtitle files).
    var syncedTrackID: String?
    var embeddedID: String?
    /// Brought back from the memory of an earlier session: there is nothing to undo here.
    var isRemembered = false
    /// A code for the exact lines (and times) of the subtitle it was found for: another file under the same name is not this subtitle, and a
    /// translation of this subtitle carries the same code.
    var fingerprint: String?
    /// The correction this one replaced (a second sync on the same subtitle), so Undo goes back to it and not to nothing. Zero or one entry.
    var supersedes: [AppliedSubtitleSync] = []
}

/// What the window knows about lining the selected subtitle up with the sound.
@MainActor
struct SubtitleSyncState: Equatable {
    enum Phase: Equatable { case idle, listening, finished }

    var phase = Phase.idle
    /// Stretches of sound listened to so far and planned in all.
    var heard = 0
    var total = 0
    var result: SubtitleSyncResult?
    var applied: AppliedSubtitleSync?
    /// The finding or the failure, in words, for the sheet.
    var message: String?
    var wasUndone = false
    /// The sound track that was listened to, named only when the file has more than one (the sheet says which one it heard).
    var audioName: String?

    var isRunning: Bool { phase == .listening }

    /// "Syncing… 3 of 6": its own disabled menu line.
    var menuLine: String? { isRunning ? "Listening… \(min(heard + 1, max(total, 1))) of \(max(total, 1))" : nil }

    /// The statistics row: "+2.4 s · rate 1.0427 (25/23.976) · by words", or the progress while listening.
    var statisticsText: String? {
        if isRunning { return "listening on device · \(heard) of \(total) stretches" }
        guard let applied else { return nil }
        return PlayerModel.syncStatisticsText(offset: applied.offset, rate: applied.rate, ratio: applied.snappedRatio, method: applied.method)
    }
}

extension PlayerModel {
    // MARK: Time

    /// The time on a subtitle's own clock for a time on the video's clock.
    func subtitleClock(_ videoTime: Double) -> Double {
        let rate = subtitleRate > 0 ? subtitleRate : 1
        return (videoTime - subtitleShownDelay) / rate
    }

    /// Everything that is added to a cue's time after the factor: the correction's shift and the viewer's own delay.
    var subtitleShownDelay: Double { subtitleDelay + subtitleShift }

    static func syncStatisticsText(offset: Double, rate: Double, ratio: String?, method: SyncMethod) -> String {
        var parts = [delayText(offset, decimals: 1)]
        if abs(rate - 1) >= 0.0005 { parts.append("rate \(String(format: "%.4f", rate))" + (ratio.map { " (\($0))" } ?? "")) }
        parts.append(method == .words ? "by words" : "by speech timing")
        return parts.joined(separator: " · ")
    }

    // MARK: Which subtitle

    /// A name for the selected subtitle that survives reopening the file: a file's name, a track inside the video, a translation. Nil for none and
    /// for subtitles made from the sound (those are in sync by construction).
    var activeSubtitleSyncKey: String? {
        if let id = activeExternalSubtitleID {
            if id == GeneratedSubtitlesState.trackID { return nil }
            if id.hasPrefix("synced-") { return String(id.dropFirst(7)) }
            if id.hasPrefix(TranslatedSubtitlesState.idPrefix) { return "translated:" + id }
            if let file = externalSubtitles.first(where: { $0.id == id }) { return "file:" + file.url.lastPathComponent }
            return nil
        }
        if let id = selectedEmbeddedSubtitleID { return "track:" + id }
        return nil
    }

    // MARK: Menu state

    /// Why Sync Subtitles to Sound is not available, nil when it is. Every line is short (the Subtitles menu never widens for it).
    var syncSubtitlesUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        guard url?.isFileURL == true else { return SubtitleMenuReason.notAFile }
        if info?.audioStreams.isEmpty == true { return "This file has no sound" }
        if subtitleSync.isRunning { return SubtitleMenuReason.alreadySyncing }
        if generated.isRunning || translated.isRunning || translated.waiting != nil { return SubtitleMenuReason.waitForSubtitles }
        if let active = activeExternalSubtitleID {
            if active == GeneratedSubtitlesState.trackID { return SubtitleMenuReason.alreadyInSync }
        } else if let id = selectedEmbeddedSubtitleID {
            if let option = embeddedSubtitleTracks.first(where: { $0.id == id }), option.isBitmapSubtitle { return SubtitleMenuReason.pictures }
            guard let stream = selectedEmbeddedSubtitleStream else { return SubtitleMenuReason.unreadable }
            if stream.isBitmapSubtitle { return SubtitleMenuReason.pictures }
            if subtitleDelayUnavailableReason != nil { return SubtitleMenuReason.systemDrawn }
        } else {
            return subtitleTracks.isEmpty ? SubtitleMenuReason.noSubtitlesToSync : SubtitleMenuReason.chooseTrack
        }
        if syncLanguage == .missing { return SubtitleMenuReason.noSpeechModel }
        if syncLanguage == .notAnswering { return SpeechWording.notAnsweringShort }
        return nil
    }

    var canSaveSyncedSubtitles: Bool {
        guard let applied = subtitleSync.applied, applied.key == activeSubtitleSyncKey, !subtitleSync.isRunning else { return false }
        return abs(applied.offset) > 0.0005 || abs(applied.rate - 1) > 0.0005 || abs(subtitleDelay) > 0.0005
    }

    var subtitleSyncStatisticsText: String? { subtitleSync.statisticsText }

    /// A correction is in force on the selected subtitle, found just now or remembered, or on the subtitle this translation was made from.
    var canRemoveSubtitleSync: Bool {
        guard !subtitleSync.isRunning, let key = activeSubtitleSyncKey else { return false }
        return subtitleSync.applied?.key == key || inheritedSync(forKey: key) != nil
    }

    /// Subtitles ▸ Remove Subtitle Sync: the selected subtitle goes back to its own times and the file's memory forgets the correction, however
    /// long ago it was made. The viewer's own delay stays.
    func removeSubtitleSync() {
        guard canRemoveSubtitleSync else { return }
        let applied = subtitleSync.applied
        subtitleSync = SubtitleSyncState()
        rememberSync(nil)
        subtitleShift = 0
        subtitleRate = 1
        (engine as? HybridEngine)?.subtitleLookahead = max(0, -subtitleDelay)
        if let applied, let copy = applied.syncedTrackID {
            let wasActive = activeExternalSubtitleID == copy
            externalSubtitles.removeAll { $0.id == copy }
            if wasActive { setSubtitleTrack(applied.embeddedID, announce: false) }
        }
        refreshCues(at: displayTime)
        refreshTranscript()
        flash(symbol: "arrow.uturn.backward", text: "Subtitle sync removed", duration: 2)
    }

    // MARK: A synced copy and its source

    /// "ext:synced-track:s:2" is the copy made of the video's track "s:2"; any other id comes back as it is.
    nonisolated static func sourceOfSyncedCopy(_ id: String?) -> String? {
        let prefix = "ext:synced-track:"
        guard let id, id.hasPrefix(prefix) else { return id }
        return String(id.dropFirst(prefix.count))
    }

    /// A choice stored by an earlier version that names the copy itself (which no longer exists on reopening) is read as the track it came from.
    func resolvingSyncedCopy(_ choice: TrackChoice?) -> TrackChoice? {
        let prefix = "synced-track:"
        guard let choice, choice.kind == .external, let id = choice.id, id.hasPrefix(prefix) else { return choice }
        let source = String(id.dropFirst(prefix.count))
        let candidates = seriesCandidates(audio: false)
        guard candidates.contains(where: { $0.id == source }) else { return choice }
        return TrackMatching.choice(for: source, in: candidates)
    }

    // MARK: Reset

    func resetSubtitleSync() {
        syncTask?.cancel()
        syncTask = nil
        syncInterrupt?.cancel()
        syncInterrupt = nil
        syncToken += 1
        syncRunningKey = nil
        carriedTranslationAfterSync = nil
        subtitleSync = SubtitleSyncState()
        subtitleRate = 1
        subtitleShift = 0
        syncLanguage = .unknown
        showsSyncSheet = false
    }

    /// Whether the language of the sound has a model on this Mac, for the menu. Runs when a file opens.
    func refreshSyncLanguage(attempt: Int = 0) {
        let transcriber = speechTranscriber
        let language = selectedAudioStream?.language
        let generation = loadGeneration
        syncLanguageCheck += 1
        let check = syncLanguageCheck
        Task { @MainActor [weak self] in
            let lists = await transcriber.languageLists()
            guard let self, self.loadGeneration == generation, self.syncLanguageCheck == check else { return }
            guard let lists else {
                // No answer is not "no model": say so, and ask again a few times (the service is often just busy).
                self.syncLanguage = .notAnswering
                guard attempt < 3 else { return }
                try? await Task.sleep(for: .seconds(self.syncLanguageRetryDelay))
                guard self.loadGeneration == generation, self.syncLanguageCheck == check else { return }
                self.refreshSyncLanguage(attempt: attempt + 1)
                return
            }
            let supported = lists.supported, installed = lists.installed
            if let locale = SpeechLocalePicker.defaultLocale(trackLanguage: language, supported: supported, installed: installed) {
                self.syncLanguage = SpeechLocalePicker.isInstalled(locale, in: installed) ? .ready : .missing
            } else {
                self.syncLanguage = .missing
            }
        }
    }

    // MARK: Following the selection

    /// The selected subtitle changed (or was loaded): the factor belongs to one subtitle, so it comes back when that subtitle is selected and is 1 for
    /// any other; a run that was listening for another subtitle stops.
    func subtitleSelectionDidChange() {
        let key = activeSubtitleSyncKey
        if subtitleSync.isRunning, syncRunningKey != key { cancelSubtitleSync(announce: false) }
        if let applied = subtitleSync.applied, applied.key == key {
            // The video's own track is drawn from the stream as it plays and cannot be shown at a factor: its synced copy is shown instead.
            if let copy = applied.syncedTrackID, activeExternalSubtitleID == nil, externalSubtitles.contains(where: { $0.id == copy }) {
                setSubtitleTrack("ext:" + copy, announce: false)
                return
            }
            if subtitleRate != applied.rate { subtitleRate = applied.rate }
            if subtitleShift != applied.offset { subtitleShift = applied.offset }
            return
        }
        if let key, var remembered = rememberedForFile?.subtitleSync, remembered.subtitle == key {
            if let known = remembered.fingerprint, let now = currentSubtitleFingerprint(), known != now {
                // Another file under the same name (edited or replaced since): the correction was found for different lines.
                forgetStaleSync(remembered)
            } else {
                remembered = splitLegacySync(remembered)
                if activeExternalSubtitleID == nil, abs(remembered.rate - 1) > 0.0005 || abs(remembered.offset) > 0.0005 {
                    restoreEmbeddedSync(remembered, key: key)
                    return
                }
                subtitleRate = remembered.rate
                subtitleShift = remembered.offset
                subtitleSync.applied = AppliedSubtitleSync(key: key, offset: remembered.offset, rate: remembered.rate, method: .words, snappedRatio: Self.syncRatioName(remembered.rate),
                                                           previousShift: 0, previousRate: 1, isRemembered: true, fingerprint: remembered.fingerprint)
                return
            }
        }
        if let inherited = inheritedSync(forKey: key) {
            // A translation of the subtitle that was synced: same lines, same times, so the same correction.
            if subtitleRate != inherited.rate { subtitleRate = inherited.rate }
            if subtitleShift != inherited.offset { subtitleShift = inherited.offset }
            return
        }
        if subtitleRate != 1 { subtitleRate = 1 }
        if subtitleShift != 0 { subtitleShift = 0 }
        if subtitleSync.applied != nil { subtitleSync.applied = nil }
    }

    /// An entry from before the correction had a shift of its own (0.1.35, 0.1.36) has its offset inside the file's remembered delay: it moves out
    /// of the delay into the entry, and the entry says so, so this happens once.
    private func splitLegacySync(_ remembered: RememberedSync) -> RememberedSync {
        guard remembered.split != true else { return remembered }
        var moved = remembered
        moved.split = true
        subtitleDelay = Self.usableSubtitleDelay(subtitleDelay - remembered.offset)
        rememberSync(moved)
        rememberTiming(subtitle: true)
        return moved
    }

    /// The correction in force (or remembered) for the subtitle this translation was made from; nil when the selection is not a translation of a
    /// synced subtitle.
    private func inheritedSync(forKey key: String?) -> (rate: Double, offset: Double)? {
        guard let key, key.hasPrefix("translated:"), let track = translated.tracks.first(where: { "translated:" + $0.id == key }) else { return nil }
        if let applied = subtitleSync.applied, let code = applied.fingerprint, code == track.fingerprint { return (applied.rate, applied.offset) }
        if let remembered = rememberedForFile?.subtitleSync, let code = remembered.fingerprint, code == track.fingerprint {
            return (remembered.rate, remembered.split == true ? remembered.offset : 0)
        }
        return nil
    }

    /// The code of the lines of the selected subtitle file; nil for a track inside the video (it is the video's own, never swapped under a name).
    func currentSubtitleFingerprint() -> String? {
        guard let id = activeExternalSubtitleID, let file = externalSubtitles.first(where: { $0.id == id }) else { return nil }
        return fingerprint(ofSubtitleTrack: file.track)
    }

    func fingerprint(ofSubtitleTrack track: SubtitleTrack) -> String {
        Self.fingerprint(of: track.all.compactMap { c in c.text.map { SyncCue(start: c.start, end: c.end, text: $0) } })
    }

    /// The same lines read another way (another text encoding): the correction now belongs to what they read as.
    func carrySync(from old: String, to new: String) {
        guard old != new else { return }
        if subtitleSync.applied?.fingerprint == old { subtitleSync.applied?.fingerprint = new }
        if var remembered = rememberedForFile?.subtitleSync ?? url.flatMap({ preferences.rememberedTracks(for: $0)?.subtitleSync }), remembered.fingerprint == old {
            remembered.fingerprint = new
            rememberSync(remembered)
        }
    }

    nonisolated static func fingerprint(of cues: [SyncCue]) -> String {
        SubtitleTranslationPlan.fingerprint(of: cues.map { TranslatableCue(start: $0.start, end: $0.end, text: $0.text) })
    }

    /// Takes a correction out of the file's memory and out of the delay it left behind (the owner's own nudges stay).
    private func forgetStaleSync(_ remembered: RememberedSync) {
        if remembered.split != true { subtitleDelay = Self.usableSubtitleDelay(subtitleDelay - remembered.offset) }
        subtitleRate = 1
        subtitleShift = 0
        (engine as? HybridEngine)?.subtitleLookahead = max(0, -subtitleDelay)
        subtitleSync.applied = nil
        rememberSync(nil)
        rememberTiming(subtitle: true)
    }

    private static func syncRatioName(_ rate: Double) -> String? {
        let snap = SubtitleSync.snapped(rate)
        return snap.rate == rate ? snap.name : nil
    }

    /// A remembered factor on a track inside the video: the track is read whole and carried as an extra track that has the factor in its cue times
    /// (the video's own track is drawn from the stream as it plays).
    private func restoreEmbeddedSync(_ remembered: RememberedSync, key: String) {
        guard let url, let stream = selectedEmbeddedSubtitleStream, let embeddedID = selectedEmbeddedSubtitleID else { return }
        let generation = loadGeneration
        let title = embeddedSubtitleTracks.first { $0.id == embeddedID }?.title ?? stream.displayName
        let interrupt = newSubtitleRead("restore"), systemClock = engineKind == .native
        Task.detached(priority: .utility) {
            let cues = SubtitleFile.$systemClock.withValue(systemClock) { (try? SubtitleFile.loadEmbeddedForSync(of: url, streamIndex: stream.index, interrupt: interrupt)) ?? [] }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, self.activeSubtitleSyncKey == key, self.activeExternalSubtitleID == nil, !interrupt.isCancelled, !cues.isEmpty else { return }
                self.subtitleSync.applied = AppliedSubtitleSync(key: key, offset: remembered.offset, rate: remembered.rate, method: .words, snappedRatio: Self.syncRatioName(remembered.rate),
                                                                previousShift: 0, previousRate: 1, syncedTrackID: "synced-" + key, embeddedID: embeddedID, isRemembered: true)
                self.carryEmbedded(cues, key: key, title: title)
            }
        }
    }

    /// Puts a copy of an embedded track in the window's subtitle files and selects it.
    private func carryEmbedded(_ cues: [SubtitleCue], key: String, title: String) {
        let id = "synced-" + key
        externalSubtitles.removeAll { $0.id == id }
        let track = SubtitleTrack()
        track.add(cues)
        externalSubtitles.append(ExternalSubtitle(id: id, url: URL(string: "reel-synced:" + (key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "track"))!, track: track, title: title + " (synced)"))
        setSubtitleTrack("ext:" + id, announce: false)
    }

    // MARK: Starting and stopping

    /// A sound track's name for the sheet's sentences: long titles ("Director's commentary with ...") are cut so the sentence stays two lines.
    nonisolated static func shortSoundTrackName(_ name: String) -> String {
        name.count <= 36 ? name : String(name.prefix(35)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Listens to the sound in `locale` and lines the selected subtitle up with it; applies the finding at once when it is sure.
    func syncSubtitles(locale: Locale) {
        if let reason = syncSubtitlesUnavailableReason { flash(symbol: "waveform.badge.magnifyingglass", text: reason, duration: 2.5); return }
        guard let url, let key = activeSubtitleSyncKey else { return }
        syncToken += 1
        let token = syncToken
        syncRunningKey = key
        subtitleSync = SubtitleSyncState(phase: .listening, heard: 0, total: 0, result: nil, applied: subtitleSync.applied, message: nil)
        let audioIndex = selectedAudioStream?.index
        if (info?.audioStreams.count ?? 0) > 1 { subtitleSync.audioName = selectedAudioStream.map { Self.shortSoundTrackName($0.displayName) } }
        // What is on screen now is what is lined up with the sound: a cue stated at c shows at baseRate * c + baseShift + baseDelay, so a second
        // sync finds what is still off (nothing, when the first one was right) and the owner's own nudges count.
        let baseShift = subtitleShift, baseDelay = subtitleDelay, baseRate = subtitleRate > 0 ? subtitleRate : 1
        let transcriber = speechTranscriber
        enum Source { case cues([SyncCue]), embedded(Int, title: String, id: String) }
        let source: Source
        if let id = activeExternalSubtitleID, let file = externalSubtitles.first(where: { $0.id == id }) {
            source = .cues(file.track.all.compactMap { c in c.text.map { SyncCue(start: c.start, end: c.end, text: $0) } })
        } else if let stream = selectedEmbeddedSubtitleStream, let id = selectedEmbeddedSubtitleID {
            source = .embedded(stream.index, title: embeddedSubtitleTracks.first { $0.id == id }?.title ?? stream.displayName, id: id)
        } else {
            subtitleSync.phase = .idle
            return
        }
        let interrupt = IOInterruptToken()
        syncInterrupt = interrupt
        let deliver: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor in self?.syncProgress(done: done, total: total, token: token) }
        }
        let systemClock = engineKind == .native
        syncTask = Task.detached(priority: .utility) { [weak self] in
            do {
                if SpeechPermission.isDenied {
                    throw SpeechGenerationError(message: "Speech recognition is turned off for Reel. Allow it in System Settings ▸ Privacy & Security ▸ Speech Recognition, then try again.")
                }
                let loaded: (cues: [SyncCue], carried: [SubtitleCue]?, title: String, embeddedID: String?)
                switch source {
                case .cues(let list): loaded = (list, nil, "", nil)
                case .embedded(let index, let name, let id):
                    let read = try SubtitleFile.$systemClock.withValue(systemClock) { try SubtitleFile.loadEmbeddedForSync(of: url, streamIndex: index, interrupt: interrupt) }
                    loaded = (read.compactMap { c in c.text.map { SyncCue(start: c.start, end: c.end, text: $0) } }, read, name, id)
                }
                let cues = loaded.cues
                try Task.checkCancellation()
                guard !cues.isEmpty else { throw SpeechGenerationError(message: "This subtitle track has no text to line up.") }
                let fingerprint = Self.fingerprint(of: cues)
                let before = baseShift + baseDelay
                let shown = (before == 0 && baseRate == 1) ? cues : cues.map { SyncCue(start: baseRate * $0.start + before, end: baseRate * $0.end + before, text: $0.text) }
                let runner = SubtitleSyncRunner(transcriber: transcriber)
                let outcome = try await runner.run(.init(url: url, audioStreamIndex: audioIndex, locale: locale, cues: shown), onProgress: deliver)
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    self?.finishSync(outcome.result, key: key, token: token, carried: loaded.carried, title: loaded.title, embeddedID: loaded.embeddedID,
                                     base: (baseShift + baseDelay, baseRate), fingerprint: fingerprint)
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in self?.stoppedSync(token: token, error: nil) }
            } catch {
                await MainActor.run { [weak self] in self?.stoppedSync(token: token, error: Self.plainWords(for: error)) }
            }
        }
    }

    @MainActor
    private func syncProgress(done: Int, total: Int, token: Int) {
        guard token == syncToken, subtitleSync.isRunning else { return }
        subtitleSync.heard = done
        subtitleSync.total = total
    }

    private func finishSync(_ found: SubtitleSyncResult, key: String, token: Int, carried: [SubtitleCue]?, title: String, embeddedID: String?,
                            base: (shown: Double, rate: Double), fingerprint: String) {
        guard token == syncToken else { return }
        defer { syncTurnEnded() }
        syncTask = nil
        syncInterrupt = nil
        syncRunningKey = nil
        // The finding is about the cues as they were shown when listening began (the correction in force and the viewer's delay both in); the
        // correction to keep is for the cues as stated, with the viewer's delay left out of it (it stays what the viewer set).
        var result = found
        if found.verdict == .apply {
            result.rate = found.rate * base.rate
            result.offset = found.rate * base.shown + found.offset - subtitleDelay
            result.snappedRatio = Self.syncRatioName(result.rate)
            if !result.offset.isFinite || abs(result.offset) > Self.syncShiftSanityLimit { result.verdict = .refused(.tooLarge) }
        }
        subtitleSync.phase = .finished
        subtitleSync.result = found.verdict == .apply ? result : found
        subtitleSync.message = found.summary
        guard activeSubtitleSyncKey == key else { return }
        switch result.verdict {
        case .apply:
            applySync(result, key: key, carried: carried, title: title, embeddedID: embeddedID, fingerprint: fingerprint)
            flash(symbol: "waveform.badge.magnifyingglass", text: found.summary + " Fixed.", duration: 4)
        case .alreadyInSync:
            flash(symbol: "waveform.badge.magnifyingglass", text: found.summary, duration: 3)
        case .refused:
            subtitleSync.message = result.summary
            flash(symbol: "exclamationmark.triangle", text: result.summary + " Nothing was changed.", duration: 5)
        }
    }

    private func applySync(_ result: SubtitleSyncResult, key: String, carried: [SubtitleCue]?, title: String, embeddedID: String?, fingerprint: String) {
        let shift = Self.snapped(result.offset, step: 0.001)
        var applied = AppliedSubtitleSync(key: key, offset: shift, rate: result.rate, method: result.method, snappedRatio: result.snappedRatio,
                                          previousShift: subtitleShift, previousRate: subtitleRate, fingerprint: fingerprint)
        let earlier = subtitleSync.applied.flatMap { $0.key == key ? $0 : nil }
        if let earlier {
            // A second sync on the same subtitle: Undo goes back to the first one, and a copy the first one made still belongs to this one.
            applied.supersedes = [earlier]
            applied.embeddedID = earlier.embeddedID
            applied.syncedTrackID = earlier.syncedTrackID
        }
        if carried != nil, let embeddedID, abs(result.rate - 1) > 0.0005 || abs(shift) > 0.0005 {
            applied.embeddedID = embeddedID
            applied.syncedTrackID = "synced-" + key
        }
        subtitleSync.applied = applied
        subtitleSync.wasUndone = false
        subtitleShift = shift
        subtitleRate = result.rate
        if let carried, applied.syncedTrackID != nil, activeExternalSubtitleID != applied.syncedTrackID { carryEmbedded(carried, key: key, title: title) }
        refreshCues(at: displayTime)
        refreshTranscript()
        rememberSync(RememberedSync(subtitle: key, offset: shift, rate: result.rate, fingerprint: fingerprint, split: true))
    }

    /// A correction beyond this is nonsense whatever the search found (three hours).
    static let syncShiftSanityLimit = 10_800.0

    private func rememberSync(_ sync: RememberedSync?) {
        guard preferences.rememberTracks, let url else { return }
        preferences.updateRememberedTracks(for: url) { $0.subtitleSync = sync }
        rememberedForFile = preferences.rememberedTracks(for: url)
    }

    /// Keep: the correction stays (it is already in force and remembered); the sheet closes.
    func keepSubtitleSync() {
        showsSyncSheet = false
    }

    /// Undo: the shift and the factor go back to what they were, and the file's memory forgets the correction. The viewer's own delay stays as it is.
    func undoSubtitleSync() {
        guard let applied = subtitleSync.applied, !applied.isRemembered else { return }
        // Back to the correction this one replaced, when there was one; otherwise to no correction.
        let earlier = applied.supersedes.first
        subtitleSync.applied = earlier
        subtitleSync.wasUndone = true
        subtitleSync.message = "Undone. The subtitles are as they were."
        subtitleShift = applied.previousShift
        subtitleRate = applied.previousRate
        if earlier == nil, let id = applied.syncedTrackID {
            let wasActive = activeExternalSubtitleID == id
            externalSubtitles.removeAll { $0.id == id }
            if wasActive { setSubtitleTrack(applied.embeddedID, announce: false) }
        }
        // (An earlier correction that came from the file's memory is written back too: the new sync replaced it there.)
        rememberSync(earlier.map { RememberedSync(subtitle: $0.key, offset: $0.offset, rate: $0.rate, fingerprint: $0.fingerprint, split: true) })
        refreshCues(at: displayTime)
        refreshTranscript()
        flash(symbol: "arrow.uturn.backward", text: "Subtitle sync undone", duration: 2)
    }

    private func stoppedSync(token: Int, error: String?) {
        guard token == syncToken else { return }
        defer { syncTurnEnded() }
        syncTask = nil
        syncInterrupt = nil
        syncRunningKey = nil
        subtitleSync.phase = .idle
        subtitleSync.message = error
        if let error { flash(symbol: "exclamationmark.triangle", text: error, duration: 5) } else { flash(symbol: "waveform.badge.magnifyingglass", text: "Stopped. The subtitles were not changed", duration: 2.5) }
    }

    func cancelSubtitleSync(announce: Bool = true) {
        guard subtitleSync.isRunning else { return }
        syncTask?.cancel()
        syncInterrupt?.cancel()
        if announce {
            stoppedSync(token: syncToken, error: nil)
            syncToken += 1
        } else {
            syncTask = nil
            syncInterrupt = nil
            syncRunningKey = nil
            subtitleSync.phase = .idle
            syncToken += 1
            syncTurnEnded()
        }
    }

    /// The sync's turn in this window is over (it finished, failed, was stopped or was dropped): a translation carried from the last episode
    /// that was waiting for it starts now.
    private func syncTurnEnded() {
        guard let pending = carriedTranslationAfterSync else { return }
        carriedTranslationAfterSync = nil
        guard pending.generation == loadGeneration, !translated.isRunning, translationSourceResult.source != nil else { return }
        translateSubtitles(from: pending.source, to: pending.target)
    }

    // MARK: Saving

    /// Subtitles ▸ Save Synced Subtitles As…: the selected subtitle with the correction (and the delay) in its times, as .srt or .vtt.
    func saveSyncedSubtitlesAs() {
        guard canSaveSyncedSubtitles, let url, let name = Optional(url.fileStem) else { return }
        if let id = activeExternalSubtitleID, let file = externalSubtitles.first(where: { $0.id == id }) {
            presentSyncedSavePanel(name: name, cues: file.track.all.compactMap { c in c.text.map { GeneratedCue(start: c.start, end: c.end, text: $0) } })
        } else if let stream = selectedEmbeddedSubtitleStream {
            // A track inside the video (no factor to carry): read whole, then saved with the delay in its times.
            let generation = loadGeneration
            let interrupt = newSubtitleRead("save"), systemClock = engineKind == .native
            Task.detached(priority: .userInitiated) {
                let cues = SubtitleFile.$systemClock.withValue(systemClock) { (try? SubtitleFile.loadEmbedded(of: url, streamIndex: stream.index, interrupt: interrupt)) ?? [] }.compactMap { c in c.text.map { GeneratedCue(start: c.start, end: c.end, text: $0) } }
                await MainActor.run { [weak self] in
                    guard let self, self.loadGeneration == generation, !interrupt.isCancelled else { return }
                    if cues.isEmpty { self.flash(symbol: "exclamationmark.triangle", text: "This subtitle track could not be read", duration: 3) } else { self.presentSyncedSavePanel(name: name, cues: cues) }
                }
            }
        }
    }

    private func presentSyncedSavePanel(name: String, cues: [GeneratedCue]) {
        let delay = subtitleShownDelay, rate = subtitleRate
        let panel = NSSavePanel()
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = name + ".synced.srt"
        panel.message = "Choose where to save the synced subtitles. Use .srt or .vtt at the end of the name."
        isPresentingSheet = true
        let fixed = SubtitleSync.corrected(cues, offset: delay, rate: rate)
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                self?.isPresentingSheet = false
                guard response == .OK, let target = panel.url else { return }
                do { try Self.write(fixed, language: nil, to: target) } catch { self?.flash(symbol: "exclamationmark.triangle", text: "Could not save: \(error.localizedDescription)", duration: 4) }
            }
        }
    }
}
