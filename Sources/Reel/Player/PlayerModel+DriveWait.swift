import Foundation

/// An open whose drive has not answered yet (a sleeping disk, a share that went away). The window shows its usual opening state with the address as it was
/// given; what is still to be done stands here. Another open, closing the window or quitting calls it off (`shutdownEngine`).
struct DriveWait {
    var question: any DriveQuestion
    var requested: URL
    /// Whether the open came with a list, the list of the window before it, and what the list held right after it.
    var given: Bool
    var before: Playlist
    var items: [URL] = []
    var asNext: Bool
    /// The walk through the list that reached this file: it goes on when the file turns out to be missing.
    var step: PlaylistStep?
    /// Subtitle files the viewer chose meanwhile.
    var subtitles: [URL] = []
    /// A place chosen on a disc: it starts at its beginning, not where it was left at an earlier visit.
    var fromItsStart = false
    /// What asks the drive as well and therefore waits for the answer.
    var work: [() -> Void] = []
}

/// What a failed open was asked for, when that is more than the one address in `url`: a folder, a list, several files, or a station whose playlist could not
/// be read. Try Again asks for it again. Any other open, and closing the window, forgets it (`shutdownEngine`).
struct FailedRequest {
    /// What the card is about, when the window's own address is not that.
    var address: URL?
    var again: @MainActor (PlayerModel) -> Void
}

/// What a drive has said about a file that is to be opened.
enum DriveWord {
    case known(FileLook)
    /// Nothing yet. Whoever asked goes on with the open.
    case pending(any DriveQuestion)
}

@MainActor
extension PlayerModel {
    /// The next song of a gapless or crossfading list is open already: its drive is not asked again.
    func isPrepared(_ url: URL) -> Bool { music.gapless.adopting && music.gapless.prepared?.url == url }

    /// "Waiting for the drive…" stays for as long as a jump waits, and goes when the drive has answered or the film is left. ("Finding the place…" the same.)
    func showDriveMessage(_ text: String = ResilienceWording.waitingForDrive) {
        guard let engine = engine as? HybridEngine else { return }
        let finds = text == HybridEngine.findingPlace, symbol = finds ? "hourglass" : "exclamationmark.triangle"
        flash(symbol: symbol, text: text, duration: 60)
        Task { [weak self, weak engine] in
            while let self, let engine, self.engine === engine, self.status == .ready, finds ? engine.isFindingPlace : engine.secondsWaitingForPlace > 0 {
                // (Back after another message, the volume for example.)
                if self.hud == nil { self.flash(symbol: symbol, text: text, duration: 60, repeating: true) }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if let self, self.hud?.text == text { self.clearFlash(symbol: symbol) }
        }
    }

    /// Runs `work` now, or, while a drive has not answered about the file that is being opened, once it has.
    func onceTheDriveAnswers(_ work: @escaping () -> Void) {
        if driveWait == nil { work() } else { driveWait?.work.append(work) }
    }

    func takeDriveWait() -> DriveWait? {
        defer { driveWait = nil }
        return driveWait
    }

    func waitForDrive(_ answer: DriveAnswer<FileLook>) {
        let generation = loadGeneration
        Task { [weak self] in
            let look = await answer.later(within: DriveQuestions.limit)
            guard let self, self.loadGeneration == generation, let wait = self.takeDriveWait() else { return }
            self.goOn(with: look, after: wait)
        }
    }

    private func goOn(with look: FileLook?, after wait: DriveWait) {
        guard let url else { return }
        // Not on to the next entry of the list: each one on this drive would take as long.
        guard let look else { failLoad(ResilienceWording.noAnswer); return }
        if var step = wait.step {
            guard look.isThere else {
                step.skipped.append(wait.requested)
                if playlist.current == wait.requested { step.list = playlist }
                step.autoplay = pendingPlay
                let paused = pausedByViewer
                if openingByItself({ goThrough(step) }) { pausedByViewer = paused } else if let film = step.film { goBack(to: film) } else { failLoad("The file was not found.") }
                return
            }
            PlaylistMetadata.shared.clearMissing(wait.requested)
        }
        // The same film was to go on (Try Again), and the drive that is there now has another one under its name: nothing of the last one is for it.
        let isAnother = openedFile.flatMap { film in look.identity.map { !$0.isSameFile(as: film) } } ?? false
        if isAnother { fallbackSeek = nil }
        if look.isPlain(url), !isAnother {
            adoptLateIdentity(look, fromItsStart: wait.fromItsStart)
            wait.work.forEach { $0() }
            windowController?.updateTitle()
            readFile(url)
        } else {
            openingByItself { carryOn(after: wait) { open(wait.requested, playlist: $0, word: .known(look)) } }
        }
    }

    /// Nothing that follows is there: the film Next was pressed in goes on where it was.
    private func goBack(to film: PlaylistStep.Film) {
        let plays = film.plays && !pausedByViewer
        // The list as it is now: it may have been changed while the drive was waited for.
        var list = playlist.items == film.list.items ? film.list : playlist
        guard list.items.contains(film.url) else { failLoad("The file was not found."); return }
        if list.isShuffled != playlist.isShuffled { list.setShuffle(playlist.isShuffled) }
        openingByItself { open(film.url, playlist: list, autoplay: plays) }
        if !plays { pausedByViewer = true }
        pendingSeek = nil
        fallbackSeek = film.place
    }

    /// For a place chosen on a disc: no saved position applies, also when its drive has not answered yet and the place is opened again then.
    func startAtTheBeginning() {
        pendingSeek = nil
        driveWait?.fromItsStart = true
    }

    /// Opens what the window has been waiting for: it turned out to be something else than the address said (an alias, a disc), or one of several files.
    /// What was asked for meanwhile (a pause, a start time, subtitles, repeat and shuffle) holds for it. `begin` gets the list to open it with.
    func carryOn(after wait: DriveWait, _ begin: (Playlist?) -> Void) {
        let plays = pendingPlay, paused = pausedByViewer, place = fallbackSeek
        var list: Playlist? = playlist
        if !wait.given, playlist.items == wait.items {
            // The list has only this open's own entry: the one from before it decides, as if the drive had answered at once.
            var before = wait.before
            before.repeatMode = playlist.repeatMode
            if before.isShuffled != playlist.isShuffled { before.setShuffle(playlist.isShuffled) }
            // Only a step on the way: what is kept for the next launch stays as it is (this window's list may be empty, and another window's is kept there).
            let kept = preferences.savedPlaylistData
            playlist = before
            preferences.savedPlaylistData = kept
            list = nil
        }
        openedAsNext = wait.asNext
        pendingStep = openStep
        begin(list)
        guard status == .loading else { return }
        pendingPlay = plays
        pausedByViewer = paused
        if let place { fallbackSeek = place }
        if wait.fromItsStart { startAtTheBeginning() }
        wait.subtitles.forEach { loadSubtitleFile($0) }
    }
}
