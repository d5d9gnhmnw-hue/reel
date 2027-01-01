import AppKit
import Foundation
import UniformTypeIdentifiers

/// What the window knows about subtitles translated on this Mac.
struct TranslatedSubtitlesState: Equatable {
    /// One finished or growing translated track.
    struct Track: Equatable, Identifiable {
        /// Also the id among the window's subtitle files ("translated-<fingerprint>-<target>").
        var id: String
        var source: String
        var target: String
        /// "track", "external" or "generated": what the source was, for the series memory.
        var sourceKind: String
        var sourceForced = false
        var sourceHearingImpaired = false
        var fingerprint: String
        /// For a track made from a subtitle file: a code for the file's name, so an edited file is told from its old translation.
        var sourceName: String?
        var cues: [GeneratedCue] = []
        var isComplete = false

        var title: String { TranslationLanguages.trackTitle(target: target, source: source) }
        var menuID: String { "ext:" + id }
    }

    static let idPrefix = "translated-"

    var tracks: [Track] = []
    /// Saved translations of a source that has changed since (an edited subtitle file, other generated subtitles): kept out of the menu.
    var held: [Track] = []
    var isRunning = false
    var progress: SubtitleTranslationRunner.Progress?
    var runningTrackID: String?
    var runningPair: (source: String, target: String)?
    /// A translation asked for while the source track was still being generated; it starts when the subtitles are ready.
    var waiting: (source: String, target: String)?
    var lastError: String?
    var version = 0

    static func == (a: Self, b: Self) -> Bool {
        a.tracks == b.tracks && a.held == b.held && a.isRunning == b.isRunning && a.progress == b.progress && a.runningTrackID == b.runningTrackID
            && a.runningPair?.source == b.runningPair?.source && a.runningPair?.target == b.runningPair?.target
            && a.waiting?.source == b.waiting?.source && a.waiting?.target == b.waiting?.target && a.lastError == b.lastError && a.version == b.version
    }

    /// "Translating… 42%": its own disabled menu line.
    var menuLine: String? {
        if isRunning {
            let percent = Int(((progress?.fraction ?? 0) * 100).rounded(.down))
            return "Translating… \(min(99, max(0, percent)))%"
        }
        if waiting != nil { return SubtitleMenuReason.waiting }
        return nil
    }

    /// The statistics row: "translating on device · English to German · 3.1 lines/s".
    var statisticsText: String? {
        guard isRunning, let pair = runningPair else { return nil }
        let names = "\(TranslationLanguages.name(pair.source)) to \(TranslationLanguages.name(pair.target))"
        guard let progress, progress.speed > 0 else { return "translating on device · \(names) · starting" }
        return "translating on device · \(names) · \(String(format: "%.1f", progress.speed)) sentences/s"
    }
}

/// The short lines under the Subtitles menu's Generate and Translate items that say why one is off (and the waiting line of a chained
/// translation). They are menu text: short enough that none makes the menu wider than its own items.
enum SubtitleMenuReason {
    static let alreadyTranslation = "Choose the original track to translate"
    static let pictures = "Picture subtitles cannot be translated"
    static let unreadable = "This subtitle track cannot be read"
    static let noSubtitles = "No subtitles to translate"
    static let chooseTrack = "Choose a subtitle track to translate"
    static let waiting = "Translating… waiting for subtitles"
    static let notAFile = "Works only for files on this Mac"
    static let alreadySyncing = "Already syncing"
    /// Sync, Generate and Translate each pick the subtitle in use as they go, so only one of them runs in a window at a time.
    static let waitForSubtitles = "Wait for subtitles to finish"
    static let waitForSync = "Wait for syncing to finish"
    static let alreadyInSync = "Generated subtitles are in sync"
    static let noSubtitlesToSync = "No subtitles to sync"
    static let systemDrawn = "System draws this track"
    static let noSpeechModel = "No speech model for this language"
    static var all: [String] { [alreadyTranslation, pictures, unreadable, noSubtitles, chooseTrack, waiting, notAFile, "Open a video first", "Already translating", "Already generating", "This file has no sound",
                                alreadySyncing, alreadyInSync, noSubtitlesToSync, systemDrawn, noSpeechModel, waitForSubtitles, waitForSync, SpeechWording.notAnsweringShort] }
}

/// The track Translate Subtitles starts from.
struct TranslationSource: Equatable {
    enum Kind: Equatable {
        case embedded(streamIndex: Int)
        case external(id: String)
        /// The generated track, finished or still being made.
        case generated
        /// There are no subtitles at all: they are generated first, then translated.
        case generateFirst
    }
    var kind: Kind
    var title: String
    var language: String?
    var isForced = false
    var isHearingImpaired = false

    var kindName: String {
        switch kind {
        case .embedded: "track"
        case .external: "external"
        case .generated, .generateFirst: "generated"
        }
    }
}

extension PlayerModel {
    // MARK: What can be translated

    /// The stream of the selected embedded subtitle track (nil when none is selected or the list does not line up).
    var selectedEmbeddedSubtitleStream: StreamInfo? {
        selectedEmbeddedSubtitleID.flatMap { embeddedSubtitleStream(forTrackID: $0) }   // both engines' ids (PlayerModel+SecondSubtitle.swift)
    }

    /// The source and, when there is none, the reason.
    var translationSourceResult: (source: TranslationSource?, reason: String?) {
        guard hasMedia else { return (nil, "Open a video first") }
        if let active = activeExternalSubtitleID {
            if active.hasPrefix(TranslatedSubtitlesState.idPrefix) { return (nil, SubtitleMenuReason.alreadyTranslation) }
            if active == GeneratedSubtitlesState.trackID {
                return (TranslationSource(kind: .generated, title: generated.trackTitle, language: generated.language), nil)
            }
            if let ext = externalSubtitles.first(where: { $0.id == active }) { return (TranslationSource(kind: .external(id: active), title: ext.name, language: nil), nil) }
        }
        if let id = selectedEmbeddedSubtitleID {
            if let option = embeddedSubtitleTracks.first(where: { $0.id == id }), option.isBitmapSubtitle {
                return (nil, SubtitleMenuReason.pictures)
            }
            guard let stream = selectedEmbeddedSubtitleStream else { return (nil, SubtitleMenuReason.unreadable) }
            if stream.isBitmapSubtitle { return (nil, SubtitleMenuReason.pictures) }
            let title = embeddedSubtitleTracks.first { $0.id == id }?.title ?? stream.displayName
            return (TranslationSource(kind: .embedded(streamIndex: stream.index), title: title, language: stream.language, isForced: stream.isForced, isHearingImpaired: stream.isHearingImpaired), nil)
        }
        if subtitleTracks.isEmpty {
            if generated.isRunning { return (TranslationSource(kind: .generated, title: generated.trackTitle, language: generated.language), nil) }
            if generateSubtitlesUnavailableReason == nil {
                return (TranslationSource(kind: .generateFirst, title: "Generated subtitles", language: LanguageCodes.normalize(selectedAudioStream?.language)), nil)
            }
            return (nil, SubtitleMenuReason.noSubtitles)
        }
        return (nil, SubtitleMenuReason.chooseTrack)
    }

    /// Why Translate Subtitles is not available, nil when it is.
    var translateSubtitlesUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        if translated.isRunning { return "Already translating" }
        if subtitleSync.isRunning { return SubtitleMenuReason.waitForSync }
        return translationSourceResult.reason
    }

    var translatedTrackSelected: TranslatedSubtitlesState.Track? {
        guard let active = activeExternalSubtitleID else { return nil }
        return translated.tracks.first { $0.id == active }
    }

    var canSaveTranslatedSubtitles: Bool { translatedTrackSelected.map { !$0.cues.isEmpty && !(translated.isRunning && translated.runningTrackID == $0.id) } ?? false }
    var canRemoveTranslatedSubtitles: Bool { canSaveTranslatedSubtitles }
    var subtitleTranslationStatisticsText: String? { translated.statisticsText }

    // MARK: Reset and saved copies

    func resetTranslatedSubtitles() {
        translationTask?.cancel()
        translationTask = nil
        translationToken += 1
        translationInterrupt?.cancel()
        translationInterrupt = nil
        translated = TranslatedSubtitlesState()
        translationChainPicks = nil
        showsTranslateSheet = false
    }

    /// Offers the translations saved earlier for this video at once.
    func loadSavedTranslatedSubtitles() {
        guard let url, url.isFileURL else { return }
        let generation = loadGeneration
        let store = generatedStore
        Task.detached(priority: .utility) {
            DiscTitleKeys.moveOldTranslations(of: url, in: store)
            guard let fileKey = GeneratedSubtitleStore.key(for: url) else { return }
            var found: [TranslatedSubtitlesState.Track] = []
            for key in store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey)) {
                guard let text = store.loadText(key: key), let header = TranslatedSubtitleKeys.header(inVTT: text), let entry = GeneratedSubtitleStore.parse(text), !entry.cues.isEmpty else { continue }
                found.append(TranslatedSubtitlesState.Track(id: TranslatedSubtitlesState.idPrefix + header.fingerprint + "-" + header.target, source: header.source, target: header.target,
                                                            sourceKind: header.sourceKind, fingerprint: header.fingerprint, sourceName: header.sourceName, cues: entry.cues, isComplete: true))
            }
            guard !found.isEmpty else { return }
            await MainActor.run { [weak self, found] in
                guard let self, self.loadGeneration == generation else { return }
                for track in found where !self.translated.tracks.contains(where: { $0.id == track.id }) && !self.translated.held.contains(where: { $0.id == track.id }) {
                    self.translated.held.append(track)
                }
                self.reconcileSavedTranslations()
            }
        }
    }

    /// Whether the source a saved translation was made from is still what is in this window. A translation of a subtitle file is told from
    /// the file's current text (when that file is loaded) and a translation of generated subtitles from the generated list; a track inside the
    /// video cannot change without the video changing, and a source that is not loaded cannot be judged, so those stay offered.
    private func isCurrentTranslation(_ track: TranslatedSubtitlesState.Track) -> Bool {
        switch track.sourceKind {
        case "external":
            guard let code = track.sourceName else { return true }
            let loaded = externalSubtitles.filter {
                !$0.id.hasPrefix(TranslatedSubtitlesState.idPrefix) && $0.id != GeneratedSubtitlesState.trackID && TranslatedSubtitleKeys.nameCode($0.url.lastPathComponent) == code
            }
            if loaded.isEmpty { return true }
            return loaded.contains { file in
                SubtitleTranslationPlan.fingerprint(of: file.track.all.compactMap { c in c.text.map { TranslatableCue(start: c.start, end: c.end, text: $0) } }) == track.fingerprint
            }
        case "generated":
            guard generated.hasTrack, !generated.isRunning else { return true }
            return SubtitleTranslationPlan.fingerprint(of: generated.cues.map { TranslatableCue(start: $0.start, end: $0.end, text: $0.text) }) == track.fingerprint
        default:
            return true
        }
    }

    /// Puts saved translations whose source still matches in the menu and takes out the ones whose source has changed (called whenever a
    /// subtitle file or the generated subtitles arrive).
    func reconcileSavedTranslations() {
        var promoted = false
        for track in translated.held where isCurrentTranslation(track) {
            translated.held.removeAll { $0.id == track.id }
            guard !translated.tracks.contains(where: { $0.id == track.id }) else { continue }
            translated.tracks.append(track)
            adoptTranslated(track)
            promoted = true
        }
        for track in translated.tracks where track.isComplete && track.id != translated.runningTrackID && track.id != activeExternalSubtitleID && !isCurrentTranslation(track) {
            translated.tracks.removeAll { $0.id == track.id }
            externalSubtitles.removeAll { $0.id == track.id }
            translated.held.append(track)
        }
        if promoted { activateSavedTranslatedIfWanted() }
    }

    /// The saved track arrived after the track choices were applied: take it when this file's own choice was a translation.
    private func activateSavedTranslatedIfWanted() {
        guard !userPickedSubtitle, activeExternalSubtitleID == nil, let own = rememberedForFile?.subtitle, own.kind == .external, let id = own.id,
              translated.tracks.contains(where: { $0.id == id }) else { return }
        setSubtitleTrack("ext:" + id, announce: false)
    }

    /// Puts a translated track in the window's subtitle list, replacing its earlier version in place.
    private func adoptTranslated(_ track: TranslatedSubtitlesState.Track) {
        let converted = track.cues.map { SubtitleCue(start: $0.start, end: $0.end, text: $0.text) }
        if let index = externalSubtitles.firstIndex(where: { $0.id == track.id }) {
            externalSubtitles[index].track.removeAll()
            externalSubtitles[index].track.add(converted)
            if externalSubtitles[index].title != track.title { externalSubtitles[index].title = track.title }
        } else {
            let subtitleTrack = SubtitleTrack()
            subtitleTrack.add(converted)
            externalSubtitles.append(ExternalSubtitle(id: track.id, url: URL(string: "reel-translated:\(track.id)")!, track: subtitleTrack, title: track.title))
        }
        refreshCues(at: displayTime)
    }

    // MARK: Starting and stopping

    /// Translates the selected track from `source` language to `target` language.
    func translateSubtitles(from sourceLanguage: String, to target: String) {
        if subtitleSync.isRunning { flash(symbol: "character.bubble", text: SubtitleMenuReason.waitForSync, duration: 2.5); return }
        let found = translationSourceResult
        guard let source = found.source, translated.isRunning == false else {
            flash(symbol: "character.bubble", text: translated.isRunning ? "Already translating" : (found.reason ?? "Nothing to translate"), duration: 2.5)
            return
        }
        switch source.kind {
        case .generateFirst:
            translateAfterGenerating(from: sourceLanguage, to: target)
        case .generated where generated.isRunning:
            translationChainPicks = subtitlePickCount
            translated.waiting = (sourceLanguage, target)
            flash(symbol: "character.bubble", text: "Translation starts when the subtitles are ready", duration: 3)
        default:
            beginTranslation(of: source, from: sourceLanguage, to: target)
        }
    }

    /// No subtitles at all: make them from the sound, and start translating as soon as they are done.
    private func translateAfterGenerating(from sourceLanguage: String, to target: String) {
        let transcriber = speechTranscriber
        let generation = loadGeneration
        // The turn is held from this moment, through the lookup of the speech languages, the listening and the translating (nothing else of
        // Sync, Generate or Translate can start in between). Cancel Translating in the meantime drops the request.
        translationChainPicks = subtitlePickCount
        translated.waiting = (sourceLanguage, target)
        Task { @MainActor [weak self] in
            let lists = await transcriber.languageLists()
            // Another file opened (or the request was cancelled) while the languages were looked up: this request is dead.
            guard let self, self.loadGeneration == generation, self.translated.waiting != nil else { return }
            guard let lists else {
                self.translated.waiting = nil
                self.translationChainPicks = nil
                self.flash(symbol: "exclamationmark.triangle", text: SpeechWording.notAnswering, duration: 5)
                return
            }
            let supported = lists.supported, installed = lists.installed
            guard let locale = SpeechLocalePicker.defaultLocale(trackLanguage: sourceLanguage, supported: supported, installed: installed),
                  SpeechLocalePicker.isInstalled(locale, in: installed) else {
                self.translated.waiting = nil
                self.translationChainPicks = nil
                self.flash(symbol: "exclamationmark.triangle", text: "The speech language model is not on this Mac yet. Use Generate Subtitles to download it first", duration: 5)
                return
            }
            self.generateSubtitles(locale: locale)
            if !self.generated.isRunning {
                // Generating did not start (it said why): there is nothing to wait for.
                self.translated.waiting = nil
                self.translationChainPicks = nil
            }
        }
    }

    /// Called when a generation ends: starts the translation that was waiting for it.
    func generationFinishedForTranslation(success: Bool) {
        guard let waiting = translated.waiting else { return }
        translated.waiting = nil
        guard success, generated.hasTrack else { translationChainPicks = nil; return }
        let source = TranslationSource(kind: .generated, title: generated.trackTitle, language: generated.language)
        beginTranslation(of: source, from: waiting.source, to: waiting.target)
    }

    private func beginTranslation(of source: TranslationSource, from sourceLanguage: String, to target: String) {
        guard let url else { return }
        translationToken += 1
        let token = translationToken
        translated.isRunning = true
        translated.progress = nil
        translated.lastError = nil
        translated.version = 0
        translated.runningPair = (sourceLanguage, target)
        translated.runningTrackID = nil
        // Picks the owner made while the subtitles were still being generated (a chained translation) count too: they stay.
        translationPicksAtStart = translationChainPicks ?? subtitlePickCount
        translationChainPicks = nil
        let sourceName: String? = {
            guard case .external(let id) = source.kind, let file = externalSubtitles.first(where: { $0.id == id }) else { return nil }
            return TranslatedSubtitleKeys.nameCode(file.url.lastPathComponent)
        }()
        let playhead = currentTime
        let store = generatedStore
        let knownKey = generated.savedListKey
        let translator = subtitleTranslator
        let interrupt = IOInterruptToken()
        translationInterrupt = interrupt
        // The cues of a source already in the window are taken here; an embedded track is read on a reader of its own.
        var inWindow: [GeneratedCue]?
        switch source.kind {
        case .external(let id):
            inWindow = externalSubtitles.first { $0.id == id }.map { $0.track.all.compactMap { c in c.text.map { GeneratedCue(start: c.start, end: c.end, text: $0) } } }
        case .generated:
            inWindow = generated.cues
        default:
            break
        }
        flash(symbol: "character.bubble", text: "Translating subtitles on this Mac…", duration: 2)
        let deliver: @Sendable (SubtitleTranslationRunner.Event, String) -> Void = { [weak self] event, id in
            Task { @MainActor in self?.applyTranslation(event, trackID: id, token: token) }
        }
        let systemClock = engineKind == .native
        translationTask = Task.detached(priority: .utility) { [weak self] in
            do {
                var cues = inWindow
                // Lines of a track that could not be read whole are translated and shown, and never saved as the translation.
                var isCut = false
                if cues == nil, case .embedded(let index) = source.kind {
                    let read: [SubtitleCue]
                    do { read = try SubtitleFile.$systemClock.withValue(systemClock) { try SubtitleFile.loadEmbedded(of: url, streamIndex: index, interrupt: interrupt) } }
                    catch let part as PartialSubtitleTrack { read = part.cues; isCut = true }
                    cues = read.compactMap { c in c.text.map { GeneratedCue(start: c.start, end: c.end, text: $0) } }
                }
                try Task.checkCancellation()
                guard let cues, !cues.isEmpty else { throw SubtitleTranslationError(message: "This subtitle track has no text to translate.") }
                let fingerprint = SubtitleTranslationPlan.fingerprint(of: cues.map { TranslatableCue(start: $0.start, end: $0.end, text: $0.text) })
                let trackID = TranslatedSubtitlesState.idPrefix + fingerprint + "-" + target
                let track = TranslatedSubtitlesState.Track(id: trackID, source: sourceLanguage, target: target, sourceKind: source.kindName, sourceForced: source.isForced,
                                                           sourceHearingImpaired: source.isHearingImpaired, fingerprint: fingerprint, sourceName: sourceName)
                await MainActor.run { [weak self] in self?.translationStarted(track: track, token: token) }
                let runner = SubtitleTranslationRunner(translator: translator)
                let outcome = try await runner.run(cues: cues, from: sourceLanguage, to: target, playhead: playhead) { deliver($0, trackID) }
                try Task.checkCancellation()   // a Cancel that lands as the last batch returns must not leave a saved copy behind
                let cut = isCut
                let saveError: String? = {
                    if cut { return nil }
                    guard let fileKey = GeneratedSubtitleStore.key(for: url) ?? knownKey else { return url.isFileURL ? Self.driveNotConnected : nil }
                    let header = TranslatedSubtitleKeys.Header(target: target, source: sourceLanguage, fingerprint: fingerprint, sourceKind: source.kindName, sourceName: sourceName)
                    do { try store.saveText(TranslatedSubtitleKeys.webVTT(outcome.cues, header: header), key: TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: fingerprint, target: target)); return nil } catch { return error.localizedDescription }
                }()
                await MainActor.run { [weak self] in self?.finishTranslating(outcome, trackID: trackID, token: token, saveError: saveError, isCut: cut) }
            } catch is CancellationError {
                await MainActor.run { [weak self] in self?.stoppedTranslating(token: token, error: nil) }
            } catch {
                await MainActor.run { [weak self] in self?.stoppedTranslating(token: token, error: Self.translationWords(for: error)) }
            }
        }
    }

    @MainActor
    private func translationStarted(track: TranslatedSubtitlesState.Track, token: Int) {
        guard token == translationToken, translated.isRunning else { return }
        translated.runningTrackID = track.id
        // A track with the same source and target already saved is replaced as the new cues arrive; a finished one is brought back if the run stops.
        if let index = translated.tracks.firstIndex(where: { $0.id == track.id }) {
            translationPrevious = translated.tracks[index].isComplete ? translated.tracks[index] : nil
            translated.tracks[index].isComplete = false
        } else {
            translationPrevious = nil
            translated.tracks.append(track)
        }
    }

    @MainActor
    private func applyTranslation(_ event: SubtitleTranslationRunner.Event, trackID: String, token: Int) {
        guard token == translationToken, translated.isRunning, let index = translated.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        switch event {
        case .progress(let progress):
            translated.progress = progress
        case .cues(let cues, let version):
            guard version > translated.version else { return }
            translated.version = version
            let first = translated.tracks[index].cues.isEmpty
            translated.tracks[index].cues = cues
            adoptTranslated(translated.tracks[index])
            if first, !cues.isEmpty, subtitlePickCount == translationPicksAtStart, translationPrevious == nil {
                selectSubtitleTrack(translated.tracks[index].menuID)
            }
        }
    }

    private func finishTranslating(_ outcome: SubtitleTranslationRunner.Outcome, trackID: String, token: Int, saveError: String?, isCut: Bool) {
        guard token == translationToken else { return }
        translated.isRunning = false
        translated.progress = outcome.progress
        translationPrevious = nil
        translationTask = nil
        guard let index = translated.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        translated.tracks[index].cues = outcome.cues
        translated.tracks[index].isComplete = !isCut
        adoptTranslated(translated.tracks[index])
        if subtitlePickCount == translationPicksAtStart, activeExternalSubtitleID != trackID { selectSubtitleTrack(translated.tracks[index].menuID) }
        let name = TranslationLanguages.name(outcome.target)
        if isCut {
            flash(symbol: "exclamationmark.triangle", text: "Part of the subtitle track could not be read. Only the rest was translated, and it is not saved.", duration: 6)
        } else if let saveError {
            flash(symbol: "exclamationmark.triangle", text: "The translation is ready but could not be saved: \(saveError)", duration: 4)
        } else if outcome.untranslated > 0 {
            flash(symbol: "character.bubble", text: "Translated into \(name). \(outcome.untranslated) lines could not be translated and stay as they were", duration: 4)
        } else {
            flash(symbol: "character.bubble", text: "Subtitles translated into \(name) (\(outcome.cues.count) lines)", duration: 2.5)
        }
    }

    private func stoppedTranslating(token: Int, error: String?) {
        guard token == translationToken else { return }
        translated.isRunning = false
        translated.lastError = error
        translationTask = nil
        if let previous = translationPrevious, let index = translated.tracks.firstIndex(where: { $0.id == previous.id }) {
            // A finished translation of the same track is back; the saved copy was never touched.
            translated.tracks[index] = previous
            adoptTranslated(previous)
            translationPrevious = nil
            flash(symbol: error == nil ? "character.bubble" : "exclamationmark.triangle", text: error ?? "Stopped. The earlier translation is back", duration: error == nil ? 2.5 : 5)
            return
        }
        if let error {
            flash(symbol: "exclamationmark.triangle", text: error, duration: 5)
        } else if translated.tracks.contains(where: { $0.id == translated.runningTrackID && !$0.cues.isEmpty }) {
            flash(symbol: "character.bubble", text: "Stopped. The lines translated so far stay until you open another video", duration: 3)
        } else {
            flash(symbol: "character.bubble", text: "Stopped translating subtitles", duration: 2)
        }
    }

    func cancelTranslatingSubtitles(announce: Bool = true) {
        translated.waiting = nil
        translationChainPicks = nil
        guard translated.isRunning else { return }
        translationTask?.cancel()
        translationInterrupt?.cancel()
        if announce {
            translated.isRunning = false
            stoppedTranslating(token: translationToken, error: nil)
            translationToken += 1
        } else {
            translated.isRunning = false
            translationToken += 1
        }
    }

    nonisolated static func translationWords(for error: Error) -> String {
        if let known = error as? SubtitleTranslationError { return known.message }
        if let plain = error as? PlainFailure { return plain.message }
        if let ffmpeg = error as? FFmpegError { return "The subtitle track could not be read (\(ffmpeg.context))." }
        let text = error.localizedDescription
        return text.isEmpty ? "Subtitles could not be translated." : "Subtitles could not be translated: \(text)"
    }

    // MARK: Saving and removing

    func saveTranslatedSubtitlesAs() {
        guard canSaveTranslatedSubtitles, let track = translatedTrackSelected, let name = url?.fileStem else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = name + "." + track.target + ".srt"
        panel.message = "Choose where to save the translated subtitles. Use .srt or .vtt at the end of the name."
        isPresentingSheet = true
        let cues = track.cues, language = track.target
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                self?.isPresentingSheet = false
                guard response == .OK, let target = panel.url else { return }
                do { try Self.write(cues, language: language, to: target) } catch { self?.flash(symbol: "exclamationmark.triangle", text: "Could not save: \(error.localizedDescription)", duration: 4) }
            }
        }
    }

    func removeTranslatedSubtitles() {
        guard canRemoveTranslatedSubtitles, let track = translatedTrackSelected else { return }
        setSubtitleTrack(nil, announce: false)
        externalSubtitles.removeAll { $0.id == track.id }
        translated.tracks.removeAll { $0.id == track.id }
        refreshCues(at: displayTime)
        if let url, url.isFileURL {
            let store = generatedStore
            Task.detached(priority: .utility) {
                guard let fileKey = GeneratedSubtitleStore.key(for: url) else { return }
                store.remove(key: TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: track.fingerprint, target: track.target))
            }
        }
        flash(symbol: "character.bubble", text: "Translated subtitles removed", duration: 2)
    }
}

extension PlayerModel {
    /// The next episode's carried choice was "translated to X" and Settings asks for it again: translate this episode's equivalent track the same
    /// way, only when the language pair is already on this Mac (nothing is downloaded, nothing is asked).
    func startCarriedTranslation(source: String?, target: String) {
        let translator = subtitleTranslator
        let token = loadGeneration
        Task { @MainActor [weak self] in
            let supported = await translator.supportedLanguages()
            guard let self, self.loadGeneration == token else { return }
            let language = TranslationLanguages.match(source, in: supported) 
            guard let language, let targetID = TranslationLanguages.match(target, in: supported), !TranslationLanguages.sameLanguage(language, targetID) else { return }
            guard await translator.status(from: language, to: targetID) == .installed, self.loadGeneration == token, !self.translated.isRunning else { return }
            guard self.translationSourceResult.source != nil else { return }
            // A sync in this window has the turn: this starts when it ends (a message that says "wait" and then forgets the request would be a lie).
            if self.subtitleSync.isRunning { self.carriedTranslationAfterSync = (language, targetID, token); return }
            self.translateSubtitles(from: language, to: targetID)
        }
    }
}
