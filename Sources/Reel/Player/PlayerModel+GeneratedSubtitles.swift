import AppKit
import Foundation
import UniformTypeIdentifiers

/// What the window knows about subtitles made on this Mac from the sound.
struct GeneratedSubtitlesState: Equatable {
    /// The id of the track among the window's subtitle files, and the id the menu and the choice memory use for it.
    static let trackID = "generated"
    static let trackMenuID = "ext:generated"

    var cues: [GeneratedCue] = []
    /// The language the transcriber used ("en-US"), when known.
    var language: String?
    var isRunning = false
    var progress: SubtitleGenerator.Progress?
    /// Everything was transcribed (or the track was read from the saved copy).
    var isComplete = false
    /// The text of the last failure, kept for the sheet and tests.
    var lastError: String?
    /// The version of the newest cue list applied (events can arrive out of order).
    var version = 0
    /// The code under which this film's lists are saved, as worked out when it opened: for a run that ends while the drive is away.
    var savedListKey: String?

    var hasTrack: Bool { !cues.isEmpty }
    var trackTitle: String { SpeechLocalePicker.trackTitle(language: language) }

    /// "Generating… 42%": its own disabled menu line.
    var menuLine: String? {
        guard isRunning else { return nil }
        let percent = Int(((progress?.fraction ?? 0) * 100).rounded(.down))
        return "Generating… \(min(99, max(0, percent)))%"
    }

    /// The statistics row: "generating on device · 3.2× real time".
    var statisticsText: String? {
        guard isRunning else { return nil }
        guard let progress, progress.speed > 0 else { return "generating on device · starting" }
        return "generating on device · \(String(format: "%.1f", progress.speed))× real time"
    }
}

extension PlayerModel {
    // MARK: Menu state

    /// Why Generate Subtitles is not available, nil when it is.
    var generateSubtitlesUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        guard url?.isFileURL == true else { return SubtitleMenuReason.notAFile }
        if info?.audioStreams.isEmpty == true { return "This file has no sound" }
        if generated.isRunning { return "Already generating" }
        if subtitleSync.isRunning { return SubtitleMenuReason.waitForSync }
        return nil
    }

    var canSaveGeneratedSubtitles: Bool { generated.hasTrack && !generated.isRunning }
    var canRemoveGeneratedSubtitles: Bool { generated.hasTrack && !generated.isRunning }
    var subtitleGenerationStatisticsText: String? { generated.statisticsText }

    // MARK: Reset and saved copies

    /// A new file opened: whatever belonged to the old one is gone.
    func resetGeneratedSubtitles() {
        generationTask?.cancel()
        generationTask = nil
        generationToken += 1
        generated = GeneratedSubtitlesState()
        generationPrevious = nil
        showsGenerateSheet = false
    }

    /// Looks for the copy saved earlier for this file and offers it at once (no new transcription).
    func loadSavedGeneratedSubtitles() {
        guard let url, url.isFileURL else { return }
        let generation = loadGeneration
        let store = generatedStore
        Task.detached(priority: .utility) {
            DiscTitleKeys.moveOldSubtitles(of: url, in: store)
            let fileKey = GeneratedSubtitleStore.key(for: url)
            await MainActor.run { [weak self] in
                if let self, self.loadGeneration == generation { self.generated.savedListKey = fileKey }
            }
            guard let key = fileKey, let entry = store.load(key: key), !entry.cues.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, !self.generated.isRunning, !self.generated.hasTrack else { return }
                self.adopt(entry.cues, language: entry.language)
                self.generated.isComplete = true
                self.reconcileSavedTranslations()
                self.activateSavedGeneratedIfWanted()
            }
        }
    }

    /// The saved track arrived after the track choices were applied: take it when this file's own memory, or the last episode's, asked for it.
    private func activateSavedGeneratedIfWanted() {
        guard !userPickedSubtitle, activeExternalSubtitleID == nil else { return }
        if let own = rememberedForFile?.subtitle {
            if own.kind == .external, own.id == GeneratedSubtitlesState.trackID { setSubtitleTrack(GeneratedSubtitlesState.trackMenuID, announce: false) }
        } else if seriesCarry?.subtitle?.kind == .generated {
            subtitleChosenByPreference = true
            setSubtitleTrack(GeneratedSubtitlesState.trackMenuID, announce: false)
            seriesCarried.subtitle = "generated subtitles"
            announceSeriesCarry()
        }
    }

    /// Puts `cues` in the window's subtitle list as "Generated (English)", replacing the previous generated list in place.
    private func adopt(_ cues: [GeneratedCue], language: String?) {
        generated.cues = cues
        if let language { generated.language = language }
        let converted = cues.map { SubtitleCue(start: $0.start, end: $0.end, text: $0.text) }
        if let existing = externalSubtitles.first(where: { $0.id == GeneratedSubtitlesState.trackID }) {
            existing.track.removeAll()
            existing.track.add(converted)
            if let index = externalSubtitles.firstIndex(where: { $0.id == GeneratedSubtitlesState.trackID }), externalSubtitles[index].title != generated.trackTitle {
                externalSubtitles[index].title = generated.trackTitle
            }
        } else {
            let track = SubtitleTrack()
            track.add(converted)
            externalSubtitles.append(ExternalSubtitle(id: GeneratedSubtitlesState.trackID, url: URL(string: "reel-generated:subtitles")!, track: track, title: generated.trackTitle))
        }
        refreshCues(at: displayTime)
    }

    // MARK: Starting and stopping

    /// Starts transcribing the selected audio track in `locale`. The window keeps playing; cues appear as they are made.
    func generateSubtitles(locale: Locale) {
        if let reason = generateSubtitlesUnavailableReason { flash(symbol: "captions.bubble", text: reason, duration: 2.5); return }
        guard let url else { return }
        let request = SubtitleGenerator.Request(url: url, audioStreamIndex: selectedAudioStream?.index, locale: locale, startPosition: currentTime)
        generationToken += 1
        let token = generationToken
        // A complete list already in the window comes back if this run does not finish (the saved copy is only replaced by a finished run).
        generationPrevious = generated.hasTrack && generated.isComplete ? (generated.cues, generated.language) : nil
        generationPicksAtStart = subtitlePickCount
        let store = generatedStore
        let transcriber = speechTranscriber
        let knownKey = generated.savedListKey
        let language = locale.identifier(.bcp47)
        generated.isRunning = true
        generated.isComplete = false
        generated.lastError = nil
        generated.progress = nil
        generated.language = language
        generated.version = 0
        flash(symbol: "captions.bubble", text: "Generating subtitles on this Mac…", duration: 2)

        let deliver: @Sendable (SubtitleGenerator.Event) -> Void = { [weak self] event in
            Task { @MainActor in self?.apply(event, token: token) }
        }
        generationTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await Self.checkPermission()
                let generator = SubtitleGenerator(transcriber: transcriber)
                let outcome = try await generator.run(request, onEvent: deliver)
                let saveError = Self.save(outcome.cues, language: language, of: url, in: store, knownKey: knownKey)
                await MainActor.run { [weak self] in self?.finishGenerating(outcome, token: token, saveError: saveError) }
            } catch is CancellationError {
                await MainActor.run { [weak self] in self?.stoppedGenerating(token: token, error: nil) }
            } catch {
                await MainActor.run { [weak self] in self?.stoppedGenerating(token: token, error: Self.plainWords(for: error)) }
            }
        }
    }

    /// The saved copy of a finished run; the text of the problem when it could not be written.
    private nonisolated static func save(_ cues: [GeneratedCue], language: String, of url: URL, in store: GeneratedSubtitleStore, knownKey: String?) -> String? {
        // The code of the file as it is now comes first (a file that still grows has another by then). With the drive away, the code from the
        // opening only takes a first list: an earlier one is not replaced by a run whose file cannot be looked at anymore.
        guard let key = GeneratedSubtitleStore.key(for: url) ?? knownKey.flatMap({ store.load(key: $0) == nil ? $0 : nil }) else { return url.isFileURL ? Self.driveNotConnected : nil }
        do { try store.save(cues, language: language, key: key); return nil } catch { return error.localizedDescription }
    }

    nonisolated static let driveNotConnected = "This file is no longer where it was, or its drive is not connected."

    @MainActor
    private func apply(_ event: SubtitleGenerator.Event, token: Int) {
        guard token == generationToken, generated.isRunning else { return }
        switch event {
        case .progress(let progress):
            generated.progress = progress
        case .cues(let cues, let version):
            guard version > generated.version else { return }
            generated.version = version
            let first = !generated.hasTrack
            adopt(cues, language: nil)
            // The first cues: the track is there to choose, and the viewer asked for it, so it is chosen.
            // A choice the viewer made after pressing Generate (Off, another track) stays; the new track waits in the menu.
            if first, !cues.isEmpty, subtitlePickCount == generationPicksAtStart {
                selectSubtitleTrack(GeneratedSubtitlesState.trackMenuID)
            }
        }
    }

    private func finishGenerating(_ outcome: SubtitleGenerator.Outcome, token: Int, saveError: String?) {
        guard token == generationToken else { return }
        generated.isRunning = false
        generated.isComplete = true
        generated.progress = outcome.progress
        generationPrevious = nil
        if !outcome.cues.isEmpty { adopt(outcome.cues, language: nil) }
        if outcome.cues.isEmpty {
            flash(symbol: "captions.bubble", text: translated.waiting == nil ? "No speech was found in this audio track" : "No speech was found in this audio track, so there is nothing to translate", duration: 3)
        } else if let short = outcome.endsEarlyMessage {
            flash(symbol: "exclamationmark.triangle", text: "\(short) Subtitles are ready for what could be heard (\(outcome.cues.count) lines)", duration: 6)
        } else if let saveError {
            flash(symbol: "exclamationmark.triangle", text: "Subtitles are ready but could not be saved: \(saveError)", duration: 4)
        } else {
            flash(symbol: "captions.bubble", text: "Subtitles are ready (\(outcome.cues.count) lines)", duration: 2.5)
        }
        generationTask = nil
        generationFinishedForTranslation(success: !outcome.cues.isEmpty)
    }

    private func stoppedGenerating(token: Int, error: String?) {
        guard token == generationToken else { return }
        generated.isRunning = false
        generated.lastError = error
        generationTask = nil
        generationFinishedForTranslation(success: false)
        if let previous = generationPrevious {
            // The run did not finish: the complete list that was there before comes back.
            generationPrevious = nil
            adopt(previous.cues, language: previous.language)
            generated.language = previous.language
            generated.isComplete = true
            flash(symbol: error == nil ? "captions.bubble" : "exclamationmark.triangle", text: error ?? "Stopped. The earlier subtitles are back", duration: error == nil ? 2.5 : 5)
            return
        }
        if let error {
            flash(symbol: "exclamationmark.triangle", text: error, duration: 5)
        } else if generated.hasTrack {
            flash(symbol: "captions.bubble", text: "Stopped. The subtitles made so far stay until you open another video", duration: 3)
        } else {
            flash(symbol: "captions.bubble", text: "Stopped generating subtitles", duration: 2)
        }
    }

    func cancelGeneratingSubtitles(announce: Bool = true) {
        guard generated.isRunning else { return }
        generationTask?.cancel()
        if announce {
            // The task answers with `stoppedGenerating`; until it does the menu already says so.
            generated.isRunning = false
            stoppedGenerating(token: generationToken, error: nil)
            generationToken += 1
        } else {
            generated.isRunning = false
            generationToken += 1
        }
    }

    /// Speech recognition switched off for the app in System Settings.
    private nonisolated static func checkPermission() async throws {
        if SpeechPermission.isDenied {
            throw SpeechGenerationError(message: "Speech recognition is turned off for Reel. Allow it in System Settings ▸ Privacy & Security ▸ Speech Recognition, then try again.")
        }
    }

    /// A failure in a sentence a person can act on.
    nonisolated static func plainWords(for error: Error) -> String {
        if let known = error as? SpeechGenerationError { return known.message }
        if ResilienceWording.isDriveGone(error) { return ResilienceWording.driveGone }
        if let plain = error as? PlainFailure { return plain.message }
        if let ffmpeg = error as? FFmpegError { return "The sound of this file could not be read (\(ffmpeg.context))." }
        let text = error.localizedDescription
        return text.isEmpty ? "Subtitles could not be generated." : "Subtitles could not be generated: \(text)"
    }

    // MARK: Saving and removing

    /// Subtitles ▸ Save Generated Subtitles As…: writes .srt or .vtt where the viewer picks (the name's ending decides).
    func saveGeneratedSubtitlesAs() {
        guard canSaveGeneratedSubtitles, let name = url?.fileStem else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = ["vtt", "srt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = name + ".vtt"
        panel.message = "Choose where to save the subtitles. Use .srt or .vtt at the end of the name."
        isPresentingSheet = true
        let cues = generated.cues, language = generated.language
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                self?.isPresentingSheet = false
                guard response == .OK, let target = panel.url else { return }
                do { try Self.write(cues, language: language, to: target) } catch { self?.flash(symbol: "exclamationmark.triangle", text: "Could not save: \(error.localizedDescription)", duration: 4) }
            }
        }
    }

    /// Writes cues as SubRip when the name ends in .srt and as WebVTT otherwise.
    nonisolated static func write(_ cues: [GeneratedCue], language: String?, to url: URL) throws {
        let text = url.pathExtension.lowercased() == "srt" ? SubtitleExport.srt(cues) : SubtitleExport.webVTT(cues, language: language)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    /// Subtitles ▸ Remove Generated Subtitles: the track leaves this window and the saved copy is deleted.
    func removeGeneratedSubtitles() {
        guard canRemoveGeneratedSubtitles else { return }
        if activeExternalSubtitleID == GeneratedSubtitlesState.trackID { setSubtitleTrack(nil, announce: false) }
        externalSubtitles.removeAll { $0.id == GeneratedSubtitlesState.trackID }
        let savedListKey = generated.savedListKey
        generated = GeneratedSubtitlesState()
        generated.savedListKey = savedListKey
        refreshCues(at: displayTime)
        if let url, url.isFileURL {
            let store = generatedStore
            Task.detached(priority: .utility) {
                if let key = GeneratedSubtitleStore.key(for: url) { store.remove(key: key) }
            }
        }
        flash(symbol: "captions.bubble", text: "Generated subtitles removed", duration: 2)
    }
}
