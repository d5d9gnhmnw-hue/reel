import AppKit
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
    /// Set while a retry is the reason the stream is opening, so the open does not start the count again.
    var isRetrying = false
    /// A try is scheduled and has not opened yet.
    var isAwaitingRetry = false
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
    /// Where the stream stood when it dropped: the reconnect goes on from there, whatever the resume setting says.
    var resumeAt: Double?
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
        networkPlayback.isAwaitingRetry = false
        // A file the viewer opens starts with a clean slate; a retry keeps a pause.
        if !retrying { pausedByViewer = false }
        // A station that is still being read is not what is on screen now.
        if !retrying { clearFlash(symbol: "dot.radiowaves.left.and.right") }
        networkPlayback.retryTask?.cancel()
        networkPlayback.token += 1
        if !retrying {
            networkPlayback.attempts = 0
            networkPlayback.resumeAt = nil
            NetworkRetry.clear(url)
        }
        networkPlayback.stalled = false
        networkPlayback.readySince = nil
        networkPlayback.announcedReconnects = retrying ? (NetworkRegistry.shared.session(for: url)?.snapshot().reconnects ?? 0) : 0
        guard !url.isFileURL else { stopNetworkMonitor(); return }
        startNetworkMonitor()
    }

    /// Called when the engine is ready: the stream is playing.
    func networkDidBecomeReady() {
        guard isNetworkSource else { return }
        networkPlayback.readySince = Date()
        if let url, NetworkRetry.isRetrying(url), networkPlayback.attempts > 0 {
            flash(symbol: "wifi", text: "Reconnected", duration: 1.5)
        }
    }

    func networkShutdown() {
        networkPlayback.isAwaitingRetry = false
        networkPlayback.retryTask?.cancel()
        networkPlayback.token += 1
        stopNetworkMonitor()
    }

    // MARK: Failures

    /// A failed open. True when this handled it (a login prompt, a plain message, or another try).
    func networkOpenFailed(_ error: Error, url: URL) -> Bool {
        guard !url.isFileURL else { return false }
        let code = (error as? FFmpegError)?.code ?? 0
        if code == NetworkError.unauthorized {
            askForLogin(url: url)
            return true
        }
        if networkPlayback.attempts > 0, scheduleReconnect(code: code, reason: error.localizedDescription) { return true }
        if let text = Self.plainNetworkFailure(error) {
            failLoad(text)
            return true
        }
        return false
    }

    /// A stream that started and then failed. True when a reconnect was scheduled.
    func networkPlaybackFailed(_ error: Error) -> Bool {
        guard isNetworkSource else { return false }
        let code = (error as? FFmpegError)?.code ?? -5
        return scheduleReconnect(code: code, reason: error.localizedDescription)
    }

    /// A live source that ended by itself (radio, camera, broadcast): a dropped connection, not the end of a program.
    func networkEndedUnexpectedly() -> Bool {
        guard let url, !url.isFileURL, let session = networkSession, session.isLive else { return false }
        return scheduleReconnect(code: -5, reason: "The stream ended")
    }

    nonisolated static func plainNetworkFailure(_ error: Error) -> String? {
        guard let failure = error as? FFmpegError else { return nil }
        if failure.code == NetworkError.protocolNotFound { return failure.context }
        return NetworkError.plain(code: failure.code)
    }

    private func scheduleReconnect(code: Int32, reason: String) -> Bool {
        guard let url, NetworkSettings.shared.reconnectAutomatically, ReconnectPolicy.isRetryable(code: code) else { return false }
        // A stream that played for a while before dropping starts a fresh count.
        if let since = networkPlayback.readySince, Date().timeIntervalSince(since) > 30 { networkPlayback.attempts = 0 }
        let policy = ReconnectPolicy.standard
        let attempt = networkPlayback.attempts + 1
        guard let delay = policy.delay(beforeAttempt: attempt) else {
            networkPlayback.attempts = 0
            failLoad("The connection was lost and \(policy.maxAttempts) tries to reconnect did not work. \(Self.shortReason(reason))")
            return true
        }
        networkPlayback.attempts = attempt
        let resumeAt = (duration > 0 && networkSession?.cannotResume != true) ? currentTime : nil
        if let engine { _ = engine; saveRetryPosition(resumeAt, url: url) }
        // A try that never opened has no length; the place from before it stays.
        if duration > 0 { networkPlayback.resumeAt = resumeAt }
        flash(symbol: "arrow.triangle.2.circlepath", text: "Reconnecting… (try \(attempt) of \(policy.maxAttempts))", duration: delay + 4, repeating: true)
        let token = networkPlayback.token
        networkPlayback.isAwaitingRetry = true
        networkPlayback.retryTask?.cancel()
        networkPlayback.retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.networkPlayback.token == token, self.url == url else { return }
            self.networkPlayback.isRetrying = true
            NetworkRetry.mark(url)
            self.openingByItself { self.open(url, autoplay: !self.pausedByViewer) }
            if let place = self.networkPlayback.resumeAt, place > 1 {
                self.pendingSeek = nil
                self.fallbackSeek = place
            }
            self.networkPlayback.token = token   // the open bumped it; the schedule it belongs to goes on
        }
        return true
    }

    private func saveRetryPosition(_ position: Double?, url: URL) {
        if let position, position > 1 { preferences.savePosition(position, for: url, duration: duration) } else { preferences.savePosition(nil, for: url) }
    }

    private static func shortReason(_ reason: String) -> String { String(reason.prefix(120)) }

    // MARK: Login

    /// Where logins are looked up and kept. Replaced in tests.
    static var logins = CredentialVault.shared

    func askForLogin(url: URL) {
        // The open that just failed has asked the Keychain, in the background; what it got is in memory.
        let hadLogin = Self.logins.remembered(for: url) != nil
        let origin = NetworkSource.origin(of: url)
        failLoad("The server wants a user name and password")
        let result = NetworkLoginSheet.ask(host: url.host ?? origin, wrongBefore: hadLogin, window: windowController?.window, model: self) { [weak self] login, remember in
            guard let self else { return }
            guard let login else { return }
            Self.logins.store(login, for: url, remember: remember)
            self.open(url, autoplay: !self.pausedByViewer)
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

    /// Once a second: is the stream silent while the picture is about to run out of data?
    private func networkMonitorTick() {
        guard isNetworkSource, let session = networkSession else { stopNetworkMonitor(); return }
        let reconnects = session.snapshot().reconnects
        if reconnects > networkPlayback.announcedReconnects {
            networkPlayback.announcedReconnects = reconnects
            flash(symbol: "arrow.triangle.2.circlepath", text: "Connection dropped and resumed", duration: 2)
        }
        // After a jump nothing is read ahead at the new place, whatever the old one had. A film that stands waits for a server that is slow as well as for a silent one.
        let hybrid = engine as? HybridEngine
        let waits = status == .ready && (hybrid?.secondsWaitingForPlace ?? 0) > 3 && (session.secondsSinceData > 3 || hybrid?.isWaitingForSource == true)
        let stalled = waits || Self.isStalled(playing: isPlaying && status == .ready, snapshot: session.snapshot(playhead: currentTime), idle: session.secondsSinceData)
        // The system player keeps what it has read to itself: its clock tells.
        let stands = status == .ready && ((engine as? NativeEngine)?.secondsStanding() ?? 0) > 3
        if stalled || stands {
            networkPlayback.stalled = true
            flash(symbol: "wifi.exclamationmark", text: "Waiting for the stream…", duration: 2, repeating: true)
        } else if networkPlayback.stalled {
            networkPlayback.stalled = false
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
        return NetworkSession.rows(session.snapshot(playhead: currentTime))
    }

    /// A live network stream (a station that sends song titles, a camera, a broadcast: no length) is played by the extended
    /// engine even where AVFoundation could take it, because reconnecting, titles and the buffer readout live there.
    /// Finished files (an MP4 or MP3 with a length) stay with the native engine, which has its own caching. Only in Automatic.
    func networkEngineKind(_ chosen: EngineKind, info: MediaInfo) -> EngineKind {
        guard chosen == .native, preferences.engineMode == .automatic, let session = networkSession, isNetworkSource else { return chosen }
        return session.snapshot().station != nil || info.duration <= 0 ? .extended : chosen
    }
}
