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
        guard !isWithoutPicture, !isBusyElsewhere else { return }
        pendingPlay = false
        pausedByViewer = true   // what opens the film again by itself (a reconnect) keeps it standing
        (engine as? NativeEngine)?.pause()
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
