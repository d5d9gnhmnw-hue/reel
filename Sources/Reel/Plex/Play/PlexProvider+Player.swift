import AppKit
import Foundation

/// A title in one player.
@MainActor
final class PlexTracker {
    weak var model: PlayerModel?
    let item: URL
    /// What the server is told while the title is open; nil: nothing (not playing yet, stopped, ended).
    var state: PlaybackEvent?
    /// The server has been told that the title is open, and not yet that it is closed.
    var isOpenThere = false
    /// It has not played since somebody signed in anew (`hush`): the server is told nothing of it.
    var isQuiet = false
    /// Something was told since the pages last heard of it.
    var isNews = false
    var hasSubtitles = false
    var folder: URL?

    init(model: PlayerModel, item: URL) {
        self.model = model
        self.item = item
    }
}

/// What happens in a player, told to the server; and what the server says, told to the player.
extension PlexProvider {
    @MainActor func note(_ event: PlaybackEvent, of item: URL, in model: PlayerModel) {
        guard let entry = entry(item) else { return }
        let id = ObjectIdentifier(model), film = entry.address.film
        if case .closed(let place) = event {
            if let tracker = trackers[id], tracker.item == item {
                // (Also one that is being opened anew at this moment.)
                if let place, !entry.muted, tracker.state != nil || tracker.isOpenThere { tell(.closed(place), tracker, entry, at: place) }
                else if let place, betweenFiles[film]?.entry.address == entry.address { betweenFiles[film]?.place = place }   // (moved since)
                if tracker.isNews { news(tracker, of: entry.address.server) }
                forget(id)
                // (On a turn of its own: the film's next file opens within this one.)
                if betweenFiles[film] != nil { Task { @MainActor [weak self] in self?.closeUnlessItGoesOn(film) } }
            }
            change(item) { $0.muted = false }
            // (Signed out: the name was kept for this window.)
            if link(entry.address.server) == nil { forget(item) }
            return
        }
        if trackers[id]?.item != item {
            if trackers[id] != nil { forget(id) }
            trackers[id] = PlexTracker(model: model, item: item)
            startClock()
        }
        guard let tracker = trackers[id], !entry.muted, !entry.endedByServer else { return }
        let now = model.sourcePlace ?? model.currentTime
        switch event {
        case .opening: tracker.state = nil
        case .ready: becameReady(tracker, entry, in: model)
        case .playing, .paused, .buffering:
            tracker.state = event
            tell(event, tracker, entry, at: now)
        case .moved(let place), .place(let place):
            if let state = tracker.state { tell(state, tracker, entry, at: place) }
        case .ended:
            tracker.state = nil
            // (The end of the first file of two is not the end of the film: the next one goes on in the same session.)
            guard entry.address.part >= entry.parts - 1 else {
                if tracker.isOpenThere { betweenFiles[film] = (tracker, entry, now) }
                tracker.isOpenThere = false
                return
            }
            if model.playlist.hasNext, model.playlist.continuesAutomatically, model.preferences.autoAdvance { PlexContinuing.set(entry.address) }
            // A file of which only a part is on the server (a copy under way, a damaged one) ends early without an error: it was not seen to its end, it stopped there.
            // (Only when the file's own length and the server's both say that much is missing.)
            let known = max(0, entry.total - entry.offset), whole = known > 0 ? min(model.duration, known) : model.duration
            if whole.isFinite, whole - now > max(5, whole / 10) { tell(.failed(now), tracker, entry, at: now) }
            else { tell(.ended, tracker, entry, at: known) }
            news(tracker, of: entry.address.server)
        case .failed(let place):
            if tracker.state != nil || tracker.isOpenThere { tell(.failed(place), tracker, entry, at: place) }
            tracker.state = nil
        case .closed: break
        }
    }

    /// Places are of the whole film; the player's are of the file.
    @MainActor private func tell(_ event: PlaybackEvent, _ tracker: PlexTracker, _ entry: Entry, at place: Double) {
        if event == .playing { tracker.isQuiet = false }
        guard !tracker.isQuiet else { return }
        switch event {
        case .ended, .failed, .closed: tracker.isOpenThere = false
        default: tracker.isOpenThere = true
        }
        tracker.isNews = true
        betweenFiles[entry.address.film] = nil
        link(entry.address.server)?.reports.note(event, item: entry.address, at: entry.offset + max(0, place), of: entry.total, when: Date())
    }

    /// Between two files of a film nobody speaks for its session, which is still open there: the next file plays on in it, or it is closed here, where the last one stood.
    /// That one may never play: the list does not go on by itself, it does not open, or the person leaves first.
    @MainActor private func closeUnlessItGoesOn(_ film: PlexItemAddress) {
        if !trackers.values.contains(where: { PlexItemAddress($0.item)?.film == film }) { closeBetweenFiles(film) }
    }

    @MainActor private func closeBetweenFiles(_ film: PlexItemAddress) {
        guard let (tracker, entry, left) = betweenFiles.removeValue(forKey: film) else { return }
        let place = tracker.model.flatMap { $0.url == entry.address.url ? $0.sourcePlace : nil } ?? left
        tell(.closed(place), tracker, entry, at: place)
        news(tracker, of: film.server)
    }

    /// First the server hears where the title stands, then the pages ask for it.
    @MainActor private func news(_ tracker: PlexTracker, of server: PlexServerKey) {
        tracker.isNews = false
        guard let reports = link(server)?.reports else { return }
        // (Read now: the player forgets the title when it closes.)
        let item = PlexItemAddress(tracker.item)?.item, isEpisode = seriesKey(tracker.item) != nil
        Task { @MainActor in
            await reports.sendWaiting()
            wasPlayed(server)
            if let item { wasPlayedTitle(item, isEpisode, server) }
        }
    }

    @MainActor private func becameReady(_ tracker: PlexTracker, _ entry: Entry, in model: PlayerModel) {
        change(tracker.item) { $0.ask = .resume; $0.mayJump = false }
        if entry.parts > 1 { follow(tracker, entry, in: model) }
        // A film that was paused while it opened, also anew after a break, starts nothing and so says nothing; the clock and a jump speak for it.
        if !model.pendingPlay, self.entry(tracker.item)?.muted == false { tracker.state = .paused }
        if !tracker.hasSubtitles, !entry.outside.isEmpty { addSubtitles(tracker, entry) }
    }

    // MARK: A film in several files

    /// The other files follow this one in the list; and a film stopped in a later one goes on there.
    @MainActor private func follow(_ tracker: PlexTracker, _ entry: Entry, in model: PlayerModel) {
        var addresses: [URL] = []
        for part in 0..<min(entry.parts, 50) {
            var address = entry
            address.address = PlexItemAddress(server: entry.address.server, item: entry.address.item, part: part)
            address.media = nil
            address.ask = .resume
            address.jump = nil
            address.mayJump = false
            addresses.append(address.address.url)
            if self.entry(address.address.url) == nil { add(address) }
        }
        let missing = addresses.dropFirst(entry.address.part + 1).filter { !model.playlist.items.contains($0) }
        if !missing.isEmpty { model.playlist.playNext(Array(missing)) }
        guard let jump = entry.jump, addresses.indices.contains(jump), jump != entry.address.part else { return }
        change(tracker.item) { $0.muted = true; $0.jump = nil }
        let target = addresses[jump], item = tracker.item
        // (On a turn of its own: the player is in the middle of starting this file.)
        Task { @MainActor [weak model] in
            guard let model, model.url == item else { return }
            if !model.playlist.items.contains(target) { model.playlist.playNext([target]) }
            let stands = model.pausedByViewer
            model.playlist.jump(to: target)
            model.open(target, playlist: model.playlist, autoplay: !stands)
            if stands { model.pausedByViewer = true }
        }
    }

    // MARK: Subtitles beside the film

    @MainActor private func addSubtitles(_ tracker: PlexTracker, _ entry: Entry) {
        guard let link = link(entry.address.server) else { return }
        tracker.hasSubtitles = true
        let folder = PlexSubtitles.newFolder()
        tracker.folder = folder
        let item = tracker.item, outside = entry.outside
        Task { @MainActor [weak tracker] in
            let client = await link.client.value
            for one in outside {
                guard let file = await PlexSubtitles.fetch(one, of: item, from: client, into: folder) else { continue }
                guard let model = tracker?.model, model.url == item, tracker?.folder == folder else { try? FileManager.default.removeItem(at: folder); return }
                // (Asked for each: somebody may have chosen meanwhile.)
                let wanted = PlexSubtitles.shown(of: outside, beside: item, own: model.rememberedForFile?.subtitle, show: model.seriesCarry?.subtitle)
                let shown = one.id == wanted && !model.userPickedSubtitle && model.activeExternalSubtitleID == nil
                model.loadSubtitleFile(file, activate: shown, source: shown ? .restored : .sidecar, title: one.title.flatMap { PlexError.plain($0) })
            }
        }
    }

    /// Not for a film that another window plays at this moment: its session is still open.
    @MainActor func newSessions(for items: [URL], besides model: PlayerModel) {
        for address in items.compactMap(PlexItemAddress.init) where address.part == 0 {
            closeBetweenFiles(address)   // (while its session still has its name)
            let elsewhere = trackers.values.contains { $0.model !== model && $0.state != nil && PlexItemAddress($0.item)?.item == address.item }
            if !elsewhere { PlexSessions.renew(address.server, address.item) }
        }
    }

    // MARK: The clock, and the end of a player

    @MainActor private func startClock() {
        if !holdsWatch {
            holdsWatch = true
            watch.hold()
        }
        guard clockTimer == nil else { return }
        let timer = Timer(timeInterval: clock, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer.tolerance = clock / 10
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    /// Also while paused: a session that says nothing is ended by the server, and an order to stop comes only in an answer.
    @MainActor private func tick() {
        for (id, tracker) in trackers {
            guard let model = tracker.model else { forget(id); continue }
            guard let state = tracker.state, model.url == tracker.item, let place = model.sourcePlace, let entry = entry(tracker.item) else { continue }
            tell(state, tracker, entry, at: place)
        }
    }

    @MainActor private func forget(_ id: ObjectIdentifier) {
        if let folder = trackers.removeValue(forKey: id)?.folder { try? FileManager.default.removeItem(at: folder) }
        guard trackers.isEmpty else { return }
        // The next title of a list comes within this turn. A watch that stops and starts again takes that for another network.
        Task { @MainActor [weak self] in
            guard let self, self.trackers.isEmpty else { return }
            self.clockTimer?.invalidate()
            self.clockTimer = nil
            if self.holdsWatch { self.holdsWatch = false; self.watch.release() }
        }
    }

    /// After waking and on another network. A title that plays without encryption has the token in its address, and the reader would connect to that
    /// address again by itself: it is opened anew, which asks who is there first. `told`: this one has heard of the change already.
    @MainActor func networkChanged(told: (any PlexServing)? = nil) async {
        // Those that play now. What begins while a server is waited for has asked who is there by itself. And no server waits for another.
        let open = trackers.values.filter { $0.state != nil }
        await withDiscardingTaskGroup { group in
            for link in allLinks { group.addTask { @MainActor in await self.networkChanged(link, open, told) } }
        }
    }

    @MainActor private func networkChanged(_ link: PlexLink, _ open: [PlexTracker], _ told: (any PlexServing)?) async {
        let client = await link.client.value
        if told.map({ $0 as AnyObject === client as AnyObject }) != true { await (client as? PlexServerClient)?.networkChanged() }
        for tracker in open where PlexItemAddress(tracker.item)?.server == link.server && tracker.state != nil && entry(tracker.item)?.media?.url.scheme?.lowercased() == "http" {
            if let model = tracker.model, model.url == tracker.item, trackers[ObjectIdentifier(model)] === tracker, let place = model.sourcePlace {
                model.goOnWithFilm(at: place, autoplay: !model.pausedByViewer)
            }
        }
        await link.reports.sendWaiting()
    }

    /// The order to stop, from the answer to a report.
    @MainActor func serverEnded(_ server: PlexServerKey, _ item: PlexItemID, session: String, words: String?) {
        guard PlexSessions.id(server, item) == session else { return }
        PlexSessions.renew(server, item)
        let said = PlexError.ended(serverSays: PlexError.plain(words))
        let items = items(of: PlexItemAddress(server: server, item: item))
        for url in items { change(url) { $0.endedByServer = true; $0.error = said } }
        betweenFiles[PlexItemAddress(server: server, item: item)] = nil
        for tracker in trackers.values where items.contains(tracker.item) {
            tracker.state = nil
            tracker.isOpenThere = false
            if let model = tracker.model, model.url == tracker.item { model.endBySource(said.sentence) }
        }
    }

    // MARK: Errors

    @MainActor func answer(to error: Error, of item: URL, in model: PlayerModel) -> SourceAnswer {
        if let error = error as? PlexError {
            change(item) { $0.error = error }
            if let server = PlexItemAddress(item)?.server { wentWrong(error, server) }
            switch error {
            case .notSignedIn, .signInExpired, .certificateIncomplete, .certificateRefused, .encryptionUnavailable, .ended: return .card
            case .starting, .busy: return .tryAgain
            // A network that is away for a moment, or that this Mac has just come to, ends no film that has played. (One that never began says so at once.)
            case .unreachable, .noNetwork: return model.networkPlayback.hasPlayed ? .tryAgain : .ordinary
            default: return .ordinary
            }
        }
        // A break in the middle of a film has no code; a refused token shows when the file is opened again. Both are cured by a new preparation.
        if error is PlainFailure { return .tryAgain }
        return (error as? FFmpegError)?.code == NetworkError.unauthorized ? .tryAgain : .ordinary
    }

    @MainActor func card(_ item: URL) -> SourceCard? {
        guard let entry = entry(item), let error = entry.error else { return nil }
        return PlexCard.card(for: error, name: entry.name, back: {
            for controller in WindowManager.shared.controllers where controller.model.url == item { controller.window?.performClose(nil) }
            PlexHouse.shared.show()
        }, signIn: { PlexHouse.shared.show() })
    }

    // MARK: Signing in and out

    /// Somebody has signed in anew, and it may be somebody else: a title that does not play says nothing more, not even when it is closed, until somebody plays it.
    @MainActor func hush() {
        for tracker in trackers.values where tracker.state != .playing { tracker.isQuiet = true }
        betweenFiles = [:]
    }

    /// The titles have been ended (`endBySource`) and their last places told. Their windows keep the name on the card, and nothing else of the server.
    @MainActor func forgetAll() {
        for film in betweenFiles.keys { closeBetweenFiles(film) }   // (`endBySource` says nothing of a file that was seen to its end)
        let models = WindowManager.shared.controllers.map(\.model) + trackers.values.compactMap(\.model)
        for tracker in trackers.values {
            tracker.state = nil
            if let folder = tracker.folder { try? FileManager.default.removeItem(at: folder) }
            tracker.folder = nil
        }
        for model in models {
            let others = Set(model.playlist.items.filter { $0.isSourceItem && $0 != model.url })
            if !others.isEmpty { _ = model.playlist.remove(others) }
        }
        forgetAll(but: Set(models.compactMap(\.url)))
    }

    // MARK: Quit

    func flush(within seconds: Double) {
        let waitingFor = Date().addingTimeInterval(seconds)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                for tracker in trackers.values where tracker.state != nil || tracker.isOpenThere {
                    if let model = tracker.model, model.url == tracker.item, let place = model.sourcePlace, let entry = entry(tracker.item), !entry.muted {
                        tell(.closed(place), tracker, entry, at: place)
                        tracker.state = nil
                    }
                }
                for film in betweenFiles.keys { closeBetweenFiles(film) }
                for folder in trackers.values.compactMap(\.folder) { try? FileManager.default.removeItem(at: folder) }
            }
        }
        for link in allLinks { (link.reports as? PlexReporter)?.flush(within: max(0, waitingFor.timeIntervalSinceNow)) }
    }
}

private extension PlexItemAddress {
    /// The same for all files of a film, as its session is.
    var film: PlexItemAddress { PlexItemAddress(server: server, item: item) }
}
