import AppKit
import CFFmpeg
import Foundation

/// One window's network playback bookkeeping (PlayerModel+Network.swift): the retry schedule, the stall watcher, the title observer.
struct NetworkPlayback {
    /// Whole-stream retries made since the stream last played for a while.
    var attempts = 0
    var token = 0
    var retryTask: Task<Void, Never>?
    var monitor: Timer?
    var titleObserver: NSObjectProtocol?
    var readySince: Date?
    var stalled = false
    /// Reconnects already announced (FFmpeg resumes some drops inside a read, with no failure to react to).
    var announcedReconnects = 0
    /// The card stands and the film's server is asked now and then whether it is back.
    var isAwaitingServer = false
    /// The Mac slept since the film's line was last opened (PlayerModel+Away.swift).
    var lineIsDoubtful = false
    /// The card as it came, for a title of a source: what the questions turn up does not change it.
    var waitingCard: SourceCard?
    /// The server answered and said no: its words, in place of the card's.
    var serverSaidNo: String?
    /// Everything that card may come to say: it takes the room for the longest from the start, so that its buttons stay where they are.
    var cardMayAlsoSay: [String] = []
    /// How often it went on by itself because its server was back, since it last played for a while.
    var returns = 0
    /// Set while a retry is the reason the stream is opening, so the open does not start the count again.
    var isRetrying = false
    /// A try is scheduled and has not opened yet.
    var isAwaitingRetry = false { didSet { if !isAwaitingRetry { asksWhetherOver = false } } }
    /// What is awaited is the answer whether an ended broadcast is over. Its engine still stands there, with what is kept of it.
    var asksWhetherOver = false
    /// The viewer called that question off by going back: it is asked again at the next end.
    var wasCalledOff = false
    /// The newest playlist that was asked for and is still being fetched or read (only that one may open).
    var openRequest = 0
    /// How many of these requests were answered and used.
    var answeredRequests = 0
    /// How many opens Reel made by itself (the next file, a reconnect): they do not cancel what was asked for.
    var automaticLoads = 0
    /// While Reel opens something by itself: where the count of the opens stood when it began.
    var opensBefore: Int?
    /// A playlist file is being read for this window.
    var isAwaitingList = false
    /// Where the film stood when it broke off (also one from a drive): what goes on with it starts there, whatever the resume setting says.
    var resumeAt: Double?
    /// It has played since the viewer opened it: its address is good, whatever the server says about it now.
    var hasPlayed = false
    /// It had no length when it broke off.
    var isBroadcast = false
    /// The end that comes now is the real one: nothing is asked again.
    var isOver = false
    /// Why FFmpeg could not read what this open got, while the system player has its turn.
    var openFailure: Error?
    /// What the source of a title said last about a failure, in words for people: its card shows them as they are.
    var sourceWords: String?
    /// What an ended broadcast's address has just answered, open already.
    var answer: (demuxer: Demuxer, info: MediaInfo)?
}

@MainActor
extension PlayerModel {
    // MARK: - Requests that take a while

    struct OpenTicket { var request: Int; var opens: Int; var answered = 0 }

    /// For a playlist that must be fetched or read before it can open.
    func newOpenRequest() -> OpenTicket {
        networkPlayback.openRequest += 1
        networkPlayback.isAwaitingList = false
        clearFlash(symbol: "dot.radiowaves.left.and.right")   // an older station that is still being read is no longer wanted
        return OpenTicket(request: networkPlayback.openRequest, opens: opensAskedFor)
    }

    /// For a choice that is not known yet (the clipboard, the Keychain): unlike `newOpenRequest` it calls nothing off.
    func presentRequest() -> OpenTicket { OpenTicket(request: networkPlayback.openRequest, opens: opensAskedFor, answered: networkPlayback.answeredRequests) }

    /// Whether nothing was asked for or opened in this window since. A station or a list that was asked for before the ticket and opened meanwhile does
    /// not count: the choice with the ticket is still the newer one.
    func isUnchanged(since ticket: OpenTicket) -> Bool {
        ticket.request == networkPlayback.openRequest && (ticket.opens == opensAskedFor || ticket.answered != networkPlayback.answeredRequests)
    }

    /// How many opens the viewer asked for. While Reel opens something by itself, that open is not one of them yet.
    private var opensAskedFor: Int { (networkPlayback.opensBefore ?? loadGeneration) - networkPlayback.automaticLoads }

    /// Whether the answer is still wanted: nothing newer was asked for, and the viewer has not opened or closed anything since.
    func claimOpenRequest(_ ticket: OpenTicket) -> Bool {
        guard ticket.request == networkPlayback.openRequest else { return false }
        networkPlayback.isAwaitingList = false
        guard ticket.opens == opensAskedFor else { return false }
        networkPlayback.answeredRequests += 1
        return true
    }

    /// For the opens nobody asked for just now.
    @discardableResult
    func openingByItself<T>(_ body: () -> T) -> T {
        // One inside another counts once, with the outer one.
        guard networkPlayback.opensBefore == nil else { return body() }
        let before = loadGeneration
        networkPlayback.opensBefore = before
        defer { networkPlayback.opensBefore = nil; networkPlayback.automaticLoads += loadGeneration - before }
        return body()
    }

    var isNetworkSource: Bool { url.map { !$0.isFileURL } ?? false }

    /// The session of the stream in this window, nil for a local file.
    var networkSession: NetworkSession? { url.flatMap { NetworkRegistry.shared.session(for: $0) } }

    /// The stream's own title (ICY metadata) when it sends one.
    nonisolated static func streamTitle(for url: URL?) -> String? {
        guard let url, !url.isFileURL else { return nil }
        return NetworkRegistry.shared.session(for: url)?.snapshot().title
    }

    // MARK: Opening

    /// Called by `open` once the address is known.
    func networkWillOpen(_ url: URL) {
        let retrying = networkPlayback.isRetrying
        networkPlayback.isRetrying = false
        forgetLostServer()
        networkPlayback.isAwaitingRetry = false
        networkPlayback.lineIsDoubtful = false
        // A file the viewer opens starts with a clean slate; a retry keeps a pause.
        if !retrying { pausedByViewer = false }
        // A station that is still being read is not what is on screen now.
        if !retrying { clearFlash(symbol: "dot.radiowaves.left.and.right") }
        networkPlayback.retryTask?.cancel()
        networkPlayback.token += 1
        if !retrying {
            networkPlayback.attempts = 0
            networkPlayback.returns = 0
            networkPlayback.resumeAt = nil
            networkPlayback.hasPlayed = false
            networkPlayback.isBroadcast = false
            NetworkRetry.clear(url)
        }
        networkPlayback.isOver = false
        networkPlayback.wasCalledOff = false
        networkPlayback.openFailure = nil
        networkPlayback.stalled = false
        networkPlayback.readySince = nil
        networkPlayback.announcedReconnects = retrying ? (NetworkRegistry.shared.session(for: url)?.snapshot().reconnects ?? 0) : 0
        guard !url.isFileURL else { stopNetworkMonitor(); return }
        startNetworkMonitor()
    }

    /// Called when the engine is ready: the stream is playing.
    func networkDidBecomeReady() {
        networkPlayback.hasPlayed = true
        guard isNetworkSource else { return }
        networkPlayback.readySince = Date()
        if let url, NetworkRetry.isRetrying(url), networkPlayback.attempts > 0 {
            flash(symbol: "wifi", text: "Reconnected", duration: 1.5)
        }
    }

    func networkShutdown() {
        forgetLostServer()
        networkPlayback.isAwaitingRetry = false
        networkPlayback.retryTask?.cancel()
        networkPlayback.token += 1
        stopNetworkMonitor()
    }

    // MARK: Failures

    /// A failed open. True when this handled it (a login prompt, a plain message, or another try).
    func networkOpenFailed(_ error: Error, url: URL) -> Bool {
        guard !url.isFileURL else { return false }
        if answeredBySource(error) { return true }
        let code = (error as? FFmpegError)?.code ?? 0
        if code == NetworkError.unauthorized {
            askForLogin(url: url)
            return true
        }
        let isListedTitle = url.isSourceItem && openStep != 0
        if isListedTitle, let isLeftOut = isLeftOutOfList(error) {
            if !isLeftOut { failLoad(error.localizedDescription) }
            return !isLeftOut
        }
        // An address the viewer chose fails at once; the next one of a list is asked twice more.
        if networkPlayback.attempts > 0 || openStep != 0 && NetworkError.isRefusal(code), scheduleReconnect(code: code, reason: error.localizedDescription) { return true }
        if let text = Self.plainNetworkFailure(error) {
            giveUp(text, code: code)
            return true
        }
        // No answer, and the next title is on the same server: the list stays here, as it does for web addresses. (Those come to the reconnect through the try with the
        // system player, which a title does not get.)
        if isListedTitle, !Self.isContentFailure(error) {
            if !scheduleReconnect(code: -5, reason: error.localizedDescription) { failLoad(error.localizedDescription) }
            return true
        }
        networkPlayback.openFailure = error
        return false
    }

    /// The source of a title says first what its error means. False: Reel deals with it as with that of any address (also when trying again is switched off).
    private func answeredBySource(_ error: Error) -> Bool {
        guard let sourceProvider, let url else { return false }
        networkPlayback.sourceWords = (error as? PlexError)?.sentence
        switch sourceProvider.answer(to: error, of: url, in: self) {
        case .card: failLoad(sourceProvider.card(url)?.text ?? error.localizedDescription); return true
        case .tryAgain: return scheduleReconnect(code: -5, reason: error.localizedDescription)
        case .ordinary: return false
        }
    }

    /// The server's answer is final. One reached by Next or by the list moving on is skipped, like a file that does not open. Busy, or a page in place of the
    /// film, may be all of the server, and the next entry is on the same one: one is skipped, the second in a row keeps its card.
    private func giveUp(_ text: String, code: Int32) {
        let mayBeTheServer = [NetworkError.server, NetworkError.tooManyRequests, NetworkError.invalidData, NetworkError.demuxerNotFound].contains(code)
        if openStep != 0, !mayBeTheServer || skipsInARow == 0 { failedToOpen(text) } else { failLoad(text) }
    }

    /// A stream that started and then failed. True when a reconnect was scheduled.
    func networkPlaybackFailed(_ error: Error) -> Bool {
        guard isNetworkSource, let url else { return false }
        if answeredBySource(error) { return true }
        // The server did answer, and neither engine can make anything of it (a sign-in page, an empty file): waiting changes nothing.
        if !networkPlayback.hasPlayed, let first = networkPlayback.openFailure as? FFmpegError, first.code == NetworkError.invalidData || first.code == NetworkError.demuxerNotFound {
            giveUp(first.localizedDescription, code: first.code)
            return true
        }
        let code = (error as? FFmpegError)?.code ?? -5
        if code == NetworkError.unauthorized { askForLogin(url: url); return true }
        if scheduleReconnect(code: code, reason: error.localizedDescription) { return true }
        // (Trying again is switched off, and there was no answer: the list stays here, as it does after the tries.)
        guard openStep != 0, ReconnectPolicy.isRetryable(code: code) else { return false }
        failLoad(error.localizedDescription)
        return true
    }

    /// A live source that ended by itself (radio, camera, broadcast): a dropped connection, not the end of a program.
    func networkEndedUnexpectedly() -> Bool {
        guard let url, !url.isFileURL, let session = networkSession, !networkPlayback.isOver else { return false }
        if session.isLive { return scheduleReconnect(code: -5, reason: "The stream ended") }
        // (Both end only when the server says that there is nothing any more.)
        // (A question that was called off has left a session of its own, which knows neither.)
        if !networkPlayback.wasCalledOff {
            guard session.goesOnWhenClosed || session.listFailure != nil else { return false }
            networkPlayback.isBroadcast = session.hasNoLength
        }
        return asksWhetherItIsOver(url)
    }

    /// The address of a broadcast, or its list, is gone: it is over, or its server is starting again. The address is asked three times while the last picture
    /// stands. Then the end counts as the end.
    private func asksWhetherItIsOver(_ url: URL) -> Bool {
        startCountAnew()
        networkPlayback.readySince = nil   // (nothing is opened between the questions)
        let attempt = networkPlayback.attempts + 1, tries = 3
        guard let engine, NetworkSettings.shared.reconnectAutomatically, attempt <= tries, let delay = ReconnectPolicy.standard.delay(beforeAttempt: attempt) else { return false }
        networkPlayback.attempts = attempt
        flash(symbol: "arrow.triangle.2.circlepath", text: "Reconnecting… (try \(attempt) of \(tries))", duration: delay + 4, repeating: true)
        let token = networkPlayback.token, shift = ShiftPolicy.fromSettings(), interrupt = IOInterruptToken(), hadNoLength = networkPlayback.isBroadcast
        networkPlayback.isAwaitingRetry = true
        networkPlayback.asksWhetherOver = true
        networkPlayback.retryTask?.cancel()
        networkPlayback.retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.networkPlayback.token == token else { return }
            self.pendingInterrupt?.cancel()
            self.pendingInterrupt = interrupt   // closing the window and any other open end the question
            NetworkRetry.mark(url)
            let source = self.sourceProvider
            let answer = await Task.detached(priority: .userInitiated) { () -> Result<(demuxer: Demuxer, info: MediaInfo)?, Error> in
                if let source { do { try await source.prepare(url, again: true, interrupt: interrupt) } catch { return .failure(error) } }
                return Result {
                    let opened = try MediaProbe.open(url, interrupt: interrupt, shift: shift, keeps: true)
                    if interrupt.isCancelled { throw FFmpegError(NetworkError.exit, "Called off") }   // nobody wants it: closed here, not on the main thread
                    if hadNoLength, opened.info.duration > 0 { return nil }   // it has an end now
                    opened.demuxer.joinTimeline()
                    return opened
                }
            }.value
            guard !Task.isCancelled, self.networkPlayback.token == token, self.engine === engine, self.pendingInterrupt === interrupt else { return }
            guard !self.isPlaying else { self.callOffTheQuestion(); return }
            self.pendingInterrupt = nil
            self.networkPlayback.isAwaitingRetry = false
            self.clearFlash(symbol: "arrow.triangle.2.circlepath")
            switch answer {
            case .success(nil): break
            case .success(let opened?):
                self.networkPlayback.answer = opened
                self.goOnWithFilm(at: hadNoLength ? nil : self.currentTime, autoplay: !self.pausedByViewer)
                self.networkPlayback.token = token
                return
            case .failure(let error):
                let code = (error as? FFmpegError)?.code ?? -5
                if code == NetworkError.notFound ? self.asksWhetherItIsOver(url) : self.scheduleReconnect(code: code, reason: error.localizedDescription) { return }
            }
            self.networkPlayback.isOver = true
            if !self.pausedByViewer { self.engineDidReachEnd(engine) }
        }
        return true
    }

    /// The viewer goes somewhere else in what is kept of a broadcast while its address is asked about: that counts, and the end is judged anew when it comes
    /// again. True when the film is to play from there (its engine stands at the end and does not do so by itself).
    @discardableResult
    func callOffTheQuestion() -> Bool {
        guard networkPlayback.asksWhetherOver else { return false }
        networkPlayback.retryTask?.cancel()
        pendingInterrupt?.cancel()
        pendingInterrupt = nil
        networkPlayback.isAwaitingRetry = false
        networkPlayback.wasCalledOff = true
        networkPlayback.attempts = 0
        clearFlash(symbol: "arrow.triangle.2.circlepath")
        return !pausedByViewer
    }

    /// The retry of a broadcast found a list with an end: it is over, and its last minutes are not played again. The engine only shows the last picture.
    func endsAsOver(_ info: MediaInfo) {
        guard networkPlayback.isBroadcast, info.duration > 0, networkSession?.isInPieces == true else { return }
        networkPlayback.isOver = true
        pendingPlay = false
        pendingSeek = nil
        fallbackSeek = info.duration
    }

    // MARK: The same film goes on

    /// The film of this window goes on in a new engine, from `place` (nil: from where any open starts). A reconnect, a drive that is back and Try Again all
    /// come through here; what the viewer has set for the film stays.
    func goOnWithFilm(at place: Double?, autoplay: Bool, word: DriveWord? = nil) {
        guard let url else { return }
        networkPlayback.isRetrying = true
        networkPlayback.resumeAt = place
        if !url.isFileURL { NetworkRetry.mark(url) }
        pendingStep = openStep   // one that never opened is still skipped in the end
        openingByItself { open(url, playlist: playlist.items.contains(url) ? nil : playlist, autoplay: autoplay, word: word) }
        networkPlayback.isRetrying = false
        if let place = networkPlayback.resumeAt, place > 1 {
            pendingSeek = nil
            fallbackSeek = place
        }
    }

    /// The viewer wants a failed address once more: a film that had been playing goes on where it was. False when there is no such place.
    func goOnAgain(with address: URL, autoplay: Bool = true) -> Bool {
        guard address == url, let place = networkPlayback.resumeAt, !networkPlayback.isBroadcast else { return false }
        _ = newOpenRequest()   // an older request that is still being read is no longer wanted
        networkPlayback.attempts = 0
        networkPlayback.returns = 0
        goOnWithFilm(at: place, autoplay: autoplay)
        return true
    }

    /// The film broke off at `place`. A live stream has none, a server that cannot resume starts over, and a disc keeps its own.
    func keepLostPlace(_ place: Double) {
        guard let url, duration > 0, liveTimeline == nil || liveTimeline?.kind == .growingFile, url.isFileURL ? openedFile != nil : networkSession?.cannotResume != true else {
            networkPlayback.resumeAt = nil
            return
        }
        networkPlayback.resumeAt = place
    }

    nonisolated static func plainNetworkFailure(_ error: Error) -> String? {
        guard let failure = error as? FFmpegError else { return nil }
        if failure.code == NetworkError.protocolNotFound { return failure.context }
        return NetworkError.plain(code: failure.code)
    }

    private func scheduleReconnect(code: Int32, reason: String) -> Bool {
        guard let url, NetworkSettings.shared.reconnectAutomatically,
              ReconnectPolicy.isRetryable(code: code, addressIsGood: networkPlayback.hasPlayed || openStep != 0) else { return false }
        startCountAnew()
        // Nobody can go on with a broadcast later, so it is tried for longer. Not where the server says that there is nothing for us (404, 403).
        let isBroadcast = networkPlayback.hasPlayed && (networkPlayback.isBroadcast || networkSession?.hasNoLength == true)
        let policy = isBroadcast && code != NetworkError.notFound && code != NetworkError.forbidden ? ReconnectPolicy.broadcast : ReconnectPolicy.standard
        // The next film of a list does not keep the evening waiting for a server that says no.
        let refusedNext = openStep != 0 && NetworkError.isRefusal(code)
        let attempt = networkPlayback.attempts + 1, tries = refusedNext ? 2 : policy.maxAttempts
        // (Between two engines the place waits for the second one.)
        // (A knob held on the timeline says where the viewer is going.)
        let resumeAt = (duration > 0 && networkSession?.cannotResume != true) ? (isScrubbing ? scrubTime : fallbackSeek ?? currentTime) : nil
        // A try that never opened has no length; the place from before it stays.
        if duration > 0 { networkPlayback.resumeAt = resumeAt }
        if networkSession?.hasNoLength == true { networkPlayback.isBroadcast = true }   // (a try that failed has a session of its own, which does not know)
        guard attempt <= tries, let delay = policy.delay(beforeAttempt: attempt) else {
            networkPlayback.attempts = 0
            if refusedNext, let plain = NetworkError.plain(code: code == NetworkError.tooManyRequests ? NetworkError.server : code) { giveUp(plain, code: code); return true }
            let what = networkPlayback.hasPlayed ? "The connection was lost and \(tries) tries to reconnect did not work." : "The server did not answer, and \(tries) more tries did not work."
            // Not on to the next entry of a list: it is on the same server, or behind the same connection, and a later one would start when that is back.
            failLoad("\(what) \(Self.shortReason(reason))")
            waitForLostServer(url)
            return true
        }
        networkPlayback.attempts = attempt
        if engine != nil || duration > 0 { saveRetryPosition(resumeAt, url: url) }
        // (The line that says which entry was left out is not written over at once by the next one's first try.)
        if attempt > 1 || openStep == 0 || hud?.text?.hasPrefix("Skipped ") != true {
            flash(symbol: "arrow.triangle.2.circlepath", text: "Reconnecting… (try \(attempt) of \(tries))", duration: delay + 4, repeating: true)
        }
        let token = networkPlayback.token
        networkPlayback.isAwaitingRetry = true
        networkPlayback.asksWhetherOver = false
        networkPlayback.retryTask?.cancel()
        networkPlayback.retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.networkPlayback.token == token, self.url == url else { return }
            // (Still held, and perhaps moved since.)
            if self.isScrubbing, self.networkPlayback.resumeAt != nil { self.networkPlayback.resumeAt = self.scrubTime }
            self.goOnWithFilm(at: self.networkPlayback.resumeAt, autoplay: !self.pausedByViewer)
            self.networkPlayback.token = token   // the open bumped it; the schedule it belongs to goes on
        }
        return true
    }

    // MARK: A server that is back

    /// How long the server of a film that broke off is asked for, and how long between two questions. (Changed in tests.)
    static var serverReturnsWithin: TimeInterval = 600
    static var serverQuestionPause: TimeInterval = 10
    /// It goes on by itself this many times without having played for a while in between: a server that answers but breaks off at the same place each time
    /// (a bad spot on its disk) does not begin again and again, and the card stays to be read.
    static var mostReturns = 3   // (changed in tests)
    /// What a card says first when the server answers and says no.
    nonisolated static let serverAnswersAgain = "The server answers again."

    private enum ServerAnswer: Sendable { case away, back, no(String) }

    /// The card stands, and the film had been playing: its server is asked now and then (it was started anew, or the router was), and then the film goes
    /// on where it was, as it does when a drive comes back. Try Again, another film and closing the window end the asking (`forgetLostServer`).
    private func waitForLostServer(_ url: URL) {
        guard case .failed(let message) = status, networkPlayback.hasPlayed, !networkPlayback.isBroadcast, networkPlayback.resumeAt != nil,
              networkPlayback.returns < Self.mostReturns,
              url.isSourceItem || ["http", "https"].contains(NetworkSource.scheme(of: url)) else { return }
        let refusals = url.isSourceItem
            ? [PlexError.signInExpired.sentence, PlexError.gone.sentence, PlexError.refused(code: 403, serverSays: nil).sentence]
            : [NetworkError.unauthorized, NetworkError.forbidden, NetworkError.notFound].compactMap { Self.refusedWords($0) }
        networkPlayback.waitingCard = sourceCard(for: message)
        networkPlayback.cardMayAlsoSay = [networkPlayback.waitingCard?.text ?? message] + refusals
        networkPlayback.isAwaitingServer = true
        let since = Date(), token = networkPlayback.token, source = sourceProvider
        networkPlayback.retryTask?.cancel()
        networkPlayback.retryTask = Task { [weak self] in
            while Date().timeIntervalSince(since) < Self.serverReturnsWithin {
                try? await Task.sleep(for: .seconds(Self.serverQuestionPause))
                guard !Task.isCancelled, self?.stillWaits(for: url, token) == true else { return }
                let interrupt = IOInterruptToken()
                let answer = await withTaskCancellationHandler { await Self.askServer(url, source: source, interrupt: interrupt) } onCancel: { interrupt.cancel() }
                guard !Task.isCancelled, let self, self.stillWaits(for: url, token) else { return }
                switch answer {
                case .away: continue
                case .no(let words):
                    self.networkPlayback.isAwaitingServer = false
                    self.networkPlayback.waitingCard = nil
                    self.networkPlayback.serverSaidNo = words
                    self.failLoad(words)
                    return
                case .back:
                    // As for a drive that is back: it plays on by itself only a short while after its card came.
                    let plays = !self.pausedByViewer && Date().timeIntervalSince(since) < Self.returnPlaysWithin
                    // (It counts as a try: an opening that fails all the same is followed by the next one, and then by this card again.)
                    self.networkPlayback.attempts = 1
                    self.networkPlayback.returns += 1
                    self.goOnWithFilm(at: self.networkPlayback.resumeAt, autoplay: plays)
                    if !plays { self.pausedByViewer = true }
                    return
                }
            }
            self?.networkPlayback.isAwaitingServer = false
        }
    }

    private func stillWaits(for url: URL, _ token: Int) -> Bool {
        guard case .failed = status else { return false }
        return NetworkSettings.shared.reconnectAutomatically && networkPlayback.isAwaitingServer && networkPlayback.token == token && self.url == url
    }

    private func forgetLostServer() {
        if networkPlayback.isAwaitingServer { networkPlayback.retryTask?.cancel() }
        networkPlayback.isAwaitingServer = false
        networkPlayback.waitingCard = nil
        networkPlayback.serverSaidNo = nil
        networkPlayback.cardMayAlsoSay = []
    }

    private nonisolated static func refusedWords(_ code: Int32) -> String? { NetworkError.plain(code: code).map { "\(serverAnswersAgain) \($0)" } }

    /// One small question. For a title its source prepares it, as before every try; for a web address one byte of the file is asked for, with the same
    /// settings as when it is opened.
    private nonisolated static func askServer(_ url: URL, source: (any SourceItemProvider)?, interrupt: IOInterruptToken) async -> ServerAnswer {
        if let source {
            do {
                try await source.prepare(url, again: true, interrupt: interrupt)
                return .back
            } catch {
                guard let error = error as? PlexError else { return .away }
                switch error {
                case .gone, .notSignedIn, .signInExpired, .certificateRefused, .certificateIncomplete, .encryptionUnavailable, .ended: return .no(error.sentence)
                // (A server's own trouble, 500 and on, is no answer about the film.)
                case .refused(let code, _): return (500..<600).contains(code) ? .away : .no(error.sentence)
                default: return .away
                }
            }
        }
        return await Task.detached(priority: .utility) { () -> ServerAnswer in
            guard case .allowed(let entry) = NetworkSource.decisionToOpen(url), entry.id == "web" else { return .away }
            var options: OpaquePointer?
            NetworkOptions.apply(to: &options, url: url, entry: entry)
            defer { av_dict_free(&options) }
            for (name, value) in [("reconnect", "0"), ("reconnect_streamed", "0"), ("multiple_requests", "0"), ("end_offset", "1"), ("rw_timeout", "8000000"), ("timeout", "8000000")] {
                av_dict_set(&options, name, value, 0)
            }
            var callback = AVIOInterruptCB(callback: reel_interrupt_callback, opaque: UnsafeMutableRawPointer(interrupt.flag))
            var io: UnsafeMutablePointer<AVIOContext>?
            let result = withExtendedLifetime(interrupt) { avio_open2(&io, NetworkSource.address(for: url), AVIO_FLAG_READ, &callback, &options) }
            if result >= 0 { avio_closep(&io); return .back }
            guard [NetworkError.unauthorized, NetworkError.forbidden, NetworkError.notFound].contains(result), let words = refusedWords(result) else { return .away }
            return .no(words)
        }.value
    }

    /// A stream that played for a while before dropping starts a fresh count.
    private func startCountAnew() {
        if let since = networkPlayback.readySince, Date().timeIntervalSince(since) > 30 {
            networkPlayback.attempts = 0
            networkPlayback.returns = 0
        }
    }

    private func saveRetryPosition(_ position: Double?, url: URL) {
        if let position, position > 1 { preferences.savePosition(position, for: url, duration: duration) } else { preferences.savePosition(nil, for: url) }
    }

    private static func shortReason(_ reason: String) -> String { String(reason.prefix(120)) }

    // MARK: Login

    /// Where logins are looked up and kept. Replaced in tests.
    static var logins = CredentialVault.shared

    func askForLogin(url: URL) {
        // (Its sign-in is another one, and a name typed here would go to nobody.)
        if url.isSourceItem { failLoad("The server did not accept the sign-in"); return }
        // The open that just failed has asked the Keychain, in the background; what it got is in memory.
        let hadLogin = Self.logins.remembered(for: url) != nil
        let origin = NetworkSource.origin(of: url)
        failLoad("The server wants a user name and password")
        let result = NetworkLoginSheet.ask(host: url.host ?? origin, wrongBefore: hadLogin, window: windowController?.window, model: self) { [weak self] login, remember in
            guard let self else { return }
            guard let login else { return }
            Self.logins.store(login, for: url, remember: remember)
            if !self.goOnAgain(with: url, autoplay: !self.pausedByViewer) { self.open(url, autoplay: !self.pausedByViewer) }
        }
        _ = result
    }

    // MARK: Watching

    private func startNetworkMonitor() {
        stopNetworkMonitor()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.networkMonitorTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        networkPlayback.monitor = timer
        networkPlayback.titleObserver = NotificationCenter.default.addObserver(forName: .reelNetworkTitleChanged, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let session = note.object as? NetworkSession, session === self.networkSession else { return }
                self.stationTitles += 1   // the server sends a notice only for a title that differs
                self.windowController?.updateTitle()
                NowPlayingController.shared.update(for: self)
            }
        }
    }

    private func stopNetworkMonitor() {
        networkPlayback.monitor?.invalidate()
        networkPlayback.monitor = nil
        if let observer = networkPlayback.titleObserver { NotificationCenter.default.removeObserver(observer) }
        networkPlayback.titleObserver = nil
    }

    /// How long the system player waits for a server that sends nothing new. (Changed in tests.)
    static var silenceAtMost: TimeInterval = 45

    /// Once a second: is the stream silent while the picture is about to run out of data?
    private func networkMonitorTick() {
        guard isNetworkSource, let session = networkSession else { stopNetworkMonitor(); return }
        let reconnects = session.resumedReconnects
        if reconnects > networkPlayback.announcedReconnects {
            networkPlayback.announcedReconnects = reconnects
            flash(symbol: "arrow.triangle.2.circlepath", text: "Connection dropped and resumed", duration: 2)
        }
        // After a jump nothing is read ahead at the new place, whatever the old one had. A film that stands waits for a server that is slow as well as for a silent one.
        let hybrid = engine as? HybridEngine
        let waits = status == .ready && (hybrid?.secondsWaitingForPlace ?? 0) > 3 && (session.secondsSinceData > 3 || hybrid?.isWaitingForSource == true)
        let stalled = waits || Self.isStalled(playing: isPlaying && status == .ready, snapshot: networkNumbers(session), idle: session.secondsSinceData)
        // The system player keeps what it has read to itself: its clock tells.
        let stands = status == .ready && ((engine as? NativeEngine)?.secondsStanding() ?? 0) > 3
        // It would wait without end, and begin to play whenever the server is back, hours later. As in the other engine: tries, then the card.
        if stands, !networkPlayback.isAwaitingRetry, !isScrubbing, duration > 0, liveTimeline == nil, !playsElsewhere, let silence = (engine as? NativeEngine)?.secondsOfSilence, silence > Self.silenceAtMost {
            keepLostPlace(currentTime)
            if networkPlaybackFailed(FFmpegError(Demuxer.connectionGaveUp, "The server stopped answering")) { return }
            if !NetworkSettings.shared.reconnectAutomatically {   // (as a film of the other engine: the card at once, and nothing plays behind it later)
                saveResumePoint()
                (engine as? NativeEngine)?.pause()
                failLoad("The connection was lost.")
                return
            }
        }
        if stalled || stands {
            if !networkPlayback.stalled { noteSource(.buffering) }
            networkPlayback.stalled = true
            flash(symbol: "wifi.exclamationmark", text: "Waiting for the stream…", duration: 2, repeating: true)
        } else if networkPlayback.stalled {
            networkPlayback.stalled = false
            if isPlaying { noteSource(.playing) }
            if hud?.symbol == "wifi.exclamationmark" { flash(symbol: "wifi", text: "Stream is back", duration: 1.2) }
        }
    }

    /// Silence from the server only matters once what was read ahead is nearly used up (a full queue also stops reading).
    nonisolated static func isStalled(playing: Bool, snapshot: NetworkSession.Snapshot, idle: Double) -> Bool {
        guard playing, idle > 3, let ahead = snapshot.readAheadSeconds else { return false }
        return ahead < 1.0
    }

    /// Statistics panel rows for the stream in this window.
    var networkStatisticsRows: [(String, String)] {
        guard let session = networkSession else { return [] }
        // The native engine reads the address itself (its own connection, buffering and recovery); the numbers below are FFmpeg's.
        if engineKind == .native { return [("Network", "\(session.protocolLabel) · read by AVFoundation (its own buffering and reconnects)")] }
        return NetworkSession.rows(networkNumbers(session))
    }

    /// With a rewind buffer the buffer says how much is there to play: the session only knows the stream's own clock, which jumps, and which the buffer closes up.
    private func networkNumbers(_ session: NetworkSession) -> NetworkSession.Snapshot {
        var numbers = session.snapshot(playhead: currentTime)
        if let timeline = engine?.liveTimeline, timeline.kind == .timeShift, numbers.readAheadSeconds != nil { numbers.readAheadSeconds = timeline.behind(currentTime) }
        return numbers
    }

    /// A live network stream (a station that sends song titles, a camera, a broadcast: no length) is played by the extended
    /// engine even where AVFoundation could take it, because reconnecting, titles and the buffer readout live there.
    /// Finished files (an MP4 or MP3 with a length) stay with the native engine, which has its own caching. Only in Automatic.
    func networkEngineKind(_ chosen: EngineKind, info: MediaInfo) -> EngineKind {
        guard chosen == .native, preferences.engineMode == .automatic, let session = networkSession, isNetworkSource else { return chosen }
        return session.snapshot().station != nil || info.duration <= 0 ? .extended : chosen
    }
}
