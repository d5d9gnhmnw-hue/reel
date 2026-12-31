import Foundation

/// The subtitle files beside the video, on the window's side: what is listed, what is read at once and what waits until it is chosen.
extension PlayerModel {
    /// Told once in a run of Reel; Media Info and the Subtitles menu say it for every such film.
    static var didSayFolderIsClosed = false
    static let folderIsClosedMessage = "Reel can’t look into this folder (see Media Info)"
    static let folderIsClosedMenuLine = "Reel can’t look into this folder (see Media Info)"

    /// Why the folder of the film in this window cannot be listed; nil when it can, or nobody had a reason to look.
    var folderRefusal: SubtitleSidecars.FolderRefusal? { closedFolder.flatMap { $0.url == url ? $0.why : nil } }

    /// The film plays (the person opened it), but the folder around it stays shut: no subtitle file is found and no next episode.
    /// Said after whatever the open itself says ("Resumed at…"), which would else replace it at once.
    func sayFolderIsClosed() {
        guard folderRefusal != nil, !Self.didSayFolderIsClosed else { return }
        let film = url
        Task { @MainActor [weak self] in
            for _ in 0..<60 where self?.hud != nil { try? await Task.sleep(for: .milliseconds(250)) }
            guard let self, self.url == film, self.status == .ready, self.folderRefusal != nil, !Self.didSayFolderIsClosed else { return }
            Self.didSayFolderIsClosed = true
            self.flash(symbol: "folder.badge.minus", text: Self.folderIsClosedMessage)
        }
    }

    /// Before the engine starts: the order of the menu (name order), and the file the last episode's choice names.
    func noteSidecars(_ files: [SubtitleSidecars.File], first: SubtitleSidecars.File?) {
        sidecarOrder = files.map(\.reference.absoluteString)
        sidecarLanguages = Dictionary(files.compactMap { file in file.language.map { (file.reference.absoluteString, $0) } }, uniquingKeysWith: { a, _ in a })
        carriedSidecarID = nil
        guard let first, continuesSeries(first), !hasOwnSubtitleChoice else { return }
        carriedSidecarID = first.reference.absoluteString
    }

    /// The last episode showed a subtitle file of this language and kind: a full one is never swapped for a forced one, or the other way round.
    func continuesSeries(_ file: SubtitleSidecars.File) -> Bool {
        guard let previous = seriesCarry?.subtitle, previous.kind == .external, let language = LanguageCodes.normalize(previous.language) else { return false }
        return file.language == language && file.isForced == previous.isForced
    }

    /// The first file (the one that may be shown) is read at once; the rest are listed as they are read, one after another. Picture formats
    /// are listed without being read.
    func loadSidecars(_ files: [SubtitleSidecars.File]) {
        guard let first = files.first else { return }
        sidecarsByPreference = files
        loadSubtitleFile(first.reference, activate: selectedEmbeddedSubtitleID == nil || first.reference.absoluteString == carriedSidecarID,
                         source: .sidecar, title: first.title, otherwise: Array(files.dropFirst()))
        var rest: [SubtitleSidecars.File] = []
        for file in files.dropFirst() {
            if SubtitleSidecars.pictureExtensions.contains(file.url.pathExtension.lowercased()) { listPictureSubtitle(file) } else { rest.append(file) }
        }
        guard !rest.isEmpty else { return }
        let generation = loadGeneration
        let hints = preferences.encodingLanguageHints
        let encodings = rest.map { preferences.rememberedSubtitleEncoding(for: $0.url) }
        // A picture file is not text in memory, and does not use up the room of the others.
        let firstText = SubtitleSidecars.pictureExtensions.contains(first.url.pathExtension.lowercased()) ? nil : first.url
        let frameRate = info?.primaryVideo?.frameRate
        Task.detached(priority: .utility) { [weak self, rest] in
            var bytes = firstText.flatMap { SubtitleFileStamp.of($0)?.size } ?? 0
            for (file, forced) in zip(rest, encodings) {
                let stamp = SubtitleFileStamp.of(file.url)
                let size = stamp?.size ?? 0
                // One that is too big is left out; the smaller ones after it are still listed.
                guard bytes + size <= SubtitleSidecars.maximumTotalBytes else { continue }
                bytes += size
                let loaded = try? SubtitleFile.loadDetailed(file.url, languages: hints, forced: forced, stream: file.stream, frameRate: frameRate)
                let stillOpen = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.loadGeneration == generation else { return false }
                    let id = file.reference.absoluteString
                    if let loaded, !self.externalSubtitles.contains(where: { $0.id == id }) {
                        let track = SubtitleTrack()
                        track.add(loaded.cues)
                        self.addExternalSubtitle(ExternalSubtitle(id: id, url: file.url, track: track, title: file.title, decoded: loaded.decoded, stamp: stamp))
                    }
                    return true
                }
                if !stillOpen { return }
            }
        }
    }

    /// Adds a subtitle file to the menu; the ones found beside the video keep their name order however they arrive.
    func addExternalSubtitle(_ subtitle: ExternalSubtitle) {
        var at = externalSubtitles.endIndex
        if let order = sidecarOrder.firstIndex(of: subtitle.id),
           let later = externalSubtitles.firstIndex(where: { (sidecarOrder.firstIndex(of: $0.id) ?? -1) > order }) {
            at = later
        }
        externalSubtitles.insert(subtitle, at: at)
        reconcileSavedTranslations()
        secondSubtitleSourcesChanged()
    }

    /// A track of pictures goes into the menu empty and is read when it is chosen.
    func listPictureSubtitle(_ file: SubtitleSidecars.File) {
        let id = file.reference.absoluteString
        guard !externalSubtitles.contains(where: { $0.id == id }) else { return }
        addExternalSubtitle(ExternalSubtitle(id: id, url: file.url, track: SubtitleTrack(), title: file.title, pendingStream: file.stream))
    }

    /// Reads a track that was only listed, now that it is shown.
    func readPendingSubtitle(_ id: String) {
        guard let index = externalSubtitles.firstIndex(where: { $0.id == id }), let stream = externalSubtitles[index].pendingStream else { return }
        externalSubtitles[index].pendingStream = nil
        let url = externalSubtitles[index].url, track = externalSubtitles[index].track
        let generation = loadGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try SubtitleFile.loadDetailed(url, stream: stream) }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                switch result {
                case .success(let loaded):
                    track.add(loaded.cues)
                    self.refreshCues(at: self.displayTime)
                    self.refreshTranscript()
                case .failure(let error):
                    // Still unread, so that choosing it again (a share that has woken up) reads it.
                    if let i = self.externalSubtitles.firstIndex(where: { $0.id == id }) { self.externalSubtitles[i].pendingStream = stream }
                    self.flash(symbol: "exclamationmark.triangle", text: error.localizedDescription)
                }
            }
        }
    }

    /// Loading a file again: when it was edited or replaced since it was read, its lines are swapped in the same track. A correction from
    /// Sync Subtitles to Sound was found for the old lines and goes with them (subtitleSelectionDidChange).
    func rereadSubtitleIfChanged(_ id: String) {
        guard let file = externalSubtitles.first(where: { $0.id == id }), file.pendingStream == nil, let before = file.stamp else { return }
        let url = file.url, track = file.track, stream = SubtitleSidecars.split(URL(string: id) ?? file.url).stream
        let generation = loadGeneration
        let forced = preferences.rememberedSubtitleEncoding(for: url)
        let hints = preferences.encodingLanguageHints
        let frameRate = info?.primaryVideo?.frameRate
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let now = SubtitleFileStamp.of(url), now != before else { return }
            let result = Result { try SubtitleFile.loadDetailed(url, languages: hints, forced: forced, stream: stream, frameRate: frameRate) }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, let index = self.externalSubtitles.firstIndex(where: { $0.id == id }) else { return }
                switch result {
                case .success(let loaded):
                    track.removeAll()
                    track.add(loaded.cues)
                    self.externalSubtitles[index].decoded = loaded.decoded
                    self.externalSubtitles[index].stamp = now
                    if self.activeExternalSubtitleID == id {
                        if let code = self.subtitleSync.applied?.fingerprint, code != self.currentSubtitleFingerprint() { self.subtitleSync.applied = nil }
                        self.subtitleSelectionDidChange()
                    }
                    self.reconcileSavedTranslations()
                    self.refreshCues(at: self.displayTime)
                    self.refreshTranscript()
                case .failure(let error):
                    self.flash(symbol: "exclamationmark.triangle", text: error.localizedDescription)
                }
            }
        }
    }
}
