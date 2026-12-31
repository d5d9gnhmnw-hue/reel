import Foundation

/// What Reel does by itself when nobody is there to hear or see the film: the Mac goes to sleep, the screen locks, the headphones are gone.
extension PlayerModel {
    /// Sound or picture goes somewhere else than this Mac's screen and speakers.
    var playsElsewhere: Bool {
        receiverName != nil || (engine as? NativeEngine)?.player.isExternalPlaybackActive == true
    }

    /// The window records, streams, casts or plays to AirPlay: it is left to go on.
    var isBusyElsewhere: Bool {
        RecordingRegistry.shared.isRecording(self) || streamState.isActive || playsElsewhere
    }

    /// No picture to miss. While a file is still being opened, its name says.
    var isWithoutPicture: Bool {
        if info != nil || live != nil { return isAudioOnly }
        return url.map { MediaTypes.audio.contains($0.pathExtension.lowercased()) } ?? false
    }

    /// The extended engine stands by itself (`engineGoesOnAfterSleep`); this stops an AVPlayer film, and keeps a film that is still opening from starting.
    func systemWillSleep() {
        if isNetworkSource { fellAsleepAt = Date() }   // (music too: it has the same line)
        guard !isWithoutPicture, !isBusyElsewhere else { return }
        pendingPlay = false
        pausedByViewer = true   // what opens the film again by itself (a reconnect) keeps it standing
        (engine as? NativeEngine)?.pause()
    }

    /// A line to a server is not trusted after a sleep this long. (Changed in tests.)
    static var lineOutlivesSleep: TimeInterval = 60

    /// Nothing is opened now: the network may not be up yet, the Mac may be somewhere else, and nobody may want the film.
    func systemDidWake() {
        guard let since = fellAsleepAt else { return }
        fellAsleepAt = nil
        if Date().timeIntervalSince(since) >= Self.lineOutlivesSleep { networkPlayback.lineIsDoubtful = true }
    }

    /// The next Play or jump opens the film once more (see `renewsDoubtfulLine`). Never a broadcast, or a film whose server cannot resume.
    var renewsLineNext: Bool {
        networkPlayback.lineIsDoubtful && isNetworkSource && status == .ready && engine != nil && live == nil && liveTimeline == nil && duration > 0 && !networkPlayback.isAwaitingRetry
            && !networkPlayback.isBroadcast && networkSession?.cannotResume != true && !isBusyElsewhere
    }

    /// Where the film of this window starts while it is being opened once more at its place (`goOnWithFilm`): a jump meanwhile moves it.
    var placeOfReopening: Double? { status == .loading && networkPlayback.resumeAt != nil ? fallbackSeek : nil }

    /// The server has long closed the line of a film that slept, or its router has forgotten it, and nothing tells: it would go on for the seconds that were read
    /// ahead and then stand for half a minute. The next Play or jump opens the film once more at its place instead. True when that was done.
    func renewsDoubtfulLine(at place: Double, autoplay: Bool) -> Bool {
        guard renewsLineNext else { return false }
        // An open that fails (no network yet) is tried again, and ends on the card with the film's place, as after any lost connection.
        networkPlayback.attempts = 1
        networkPlayback.returns = 0
        goOnWithFilm(at: place, autoplay: autoplay)
        startsReopening(at: place)
        return true
    }

    /// Where a film that is being opened once more goes on, the very beginning too.
    func startsReopening(at place: Double) {
        (pendingSeek, fallbackSeek, networkPlayback.resumeAt) = (nil, place, place)
        if place <= 1, let url { preferences.savePosition(nil, for: url) }   // a further try would take the old place for it
    }

    func engineGoesOnAfterSleep(_ engine: PlaybackEngine) -> Bool { engine === self.engine && isBusyElsewhere }

    /// The screen locked or went to sleep, or another user took over the Mac.
    func screenWentAway() {
        guard preferences.pauseWhenScreenLocks, live == nil, !isWithoutPicture, !isBusyElsewhere,
              audioStage.currentDevice?.transport != "AirPlay" else { return }   // an MKV's AirPlay is its sound on that speaker
        keepLostFilmStanding()
        if playIsWanted { pause() }
    }

    /// The headphones that were playing are gone and the sound has moved to the Mac's own speakers.
    func headphonesLost() {
        guard !playsElsewhere else { return }
        keepLostFilmStanding()
        // (AVPlayer may have stopped by itself a moment before: the line still says why.)
        guard playIsWanted || engine?.willPlayAfterWake == true || Date().timeIntervalSince(stoppedByItselfAt) < HeadphoneWatch.window else { return }
        stoppedByItselfAt = .distantPast
        pause()
        flash(symbol: "headphones", text: "Paused: headphones disconnected", duration: 3)
    }
}
