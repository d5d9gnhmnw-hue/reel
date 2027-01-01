import Foundation

/// Subtitles ▸ Text Encoding: which encoding the active subtitle file is read in, and changing it live.
extension PlayerModel {
    /// The subtitle file in use as the main track, when it is a text file from disk (not a track made on this Mac).
    var activeSubtitleFile: ExternalSubtitle? {
        guard let id = activeExternalSubtitleID, let file = externalSubtitles.first(where: { $0.id == id }), file.title == nil, file.url.isFileURL else { return nil }
        return file
    }

    /// Why the Text Encoding menu is off, nil when it works.
    var textEncodingUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        guard let file = activeSubtitleFile else {
            return activeExternalSubtitleID == nil ? "Choose a subtitle file first" : "Only for subtitle files"
        }
        return file.decoded == nil ? "Not a text file" : nil
    }

    /// "Windows-1251" or "Unicode (UTF-8)": what the active file is read as, for the menu and the statistics.
    var activeTextEncoding: SubtitleTextEncoding? { activeSubtitleFile?.decoded?.encoding }

    /// The viewer's choice for the active file (nil: Automatic).
    var chosenTextEncoding: SubtitleTextEncoding? { activeSubtitleFile.flatMap { preferences.rememberedSubtitleEncoding(for: $0.url) } }

    /// Reads the active subtitle file again as `encoding` (nil: Automatic) and swaps the lines in place; the choice is remembered for the file.
    func setTextEncoding(_ encoding: SubtitleTextEncoding?) {
        guard let file = activeSubtitleFile else { return }
        preferences.rememberSubtitleEncoding(encoding, for: file.url)
        reloadSubtitleFile(file, forced: encoding)
    }

    func reloadSubtitleFile(_ file: ExternalSubtitle, forced: SubtitleTextEncoding?) {
        let generation = loadGeneration
        let hints = preferences.encodingLanguageHints
        let id = file.id, url = file.url, track = file.track, stream = SubtitleSidecars.split(URL(string: file.id) ?? file.url).stream
        let frameRate = info?.primaryVideo?.frameRate
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try SubtitleFile.loadDetailed(url, languages: hints, forced: forced, stream: stream, frameRate: frameRate) }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, let index = self.externalSubtitles.firstIndex(where: { $0.id == id }) else { return }
                switch result {
                case .success(let loaded):
                    // The times do not change with the encoding, so a sync correction found for these lines still holds.
                    let synced = self.fingerprint(ofSubtitleTrack: track)
                    track.removeAll()
                    track.add(loaded.cues)
                    self.externalSubtitles[index].decoded = loaded.decoded
                    self.carrySync(from: synced, to: self.fingerprint(ofSubtitleTrack: track))
                    self.refreshCues(at: self.displayTime)
                    self.refreshTranscript()
                    let name = loaded.decoded?.encoding.title ?? "the file's own encoding"
                    self.flash(symbol: "textformat", text: forced == nil ? "Text encoding: Automatic (\(name))" : "Text encoding: \(name)")
                case .failure(let error):
                    self.flash(symbol: "exclamationmark.triangle", text: error.localizedDescription)
                }
            }
        }
    }

    // MARK: Whole-track reads

    /// A token for a read of a whole subtitle track; the one before it for the same use is stopped.
    func newSubtitleRead(_ use: String) -> IOInterruptToken {
        subtitleReads[use]?.cancel()
        let token = IOInterruptToken()
        subtitleReads[use] = token
        return token
    }

    /// The window moved on: what these reads would bring is no longer wanted.
    func stopSubtitleReads() {
        subtitleReads.values.forEach { $0.cancel() }
        subtitleReads = [:]
    }
}
