import AppKit
import Foundation

/// The command-line options that stay with a window after it opened: where to start and stop, which tracks to show, the window's
/// size and level, and whether Reel quits when playback is over. The player model calls into it from four places (opening a file,
/// the file becoming ready, the clock ticking, playback finishing); a window without a session is not affected at all.
///
/// Start and stop times, tracks and `--no-resume` apply to every file the window plays from this launch (a playlist or a folder);
/// the window options (full screen, size, level) apply once.
@MainActor
final class LaunchSession {
    let options: LaunchOptions
    /// Replaced in tests; the default quits the app.
    // Not from inside a main-queue block: a quit that waits for a recording to be saved needs that queue.
    var exitHandler: () -> Void = { RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } } }
    private(set) var appliedWindowOptions = false
    private var stopFiredForThisFile = false
    /// The film (`loadGeneration`) the tracks and plain values were applied to; a new engine for the same film keeps what was picked since.
    private var appliedGeneration: Int?
    private var mutedOnce = false
    /// The tracks the options chose, by the ids of the engine that was there then: a new engine counts them anew, unless the viewer has picked another since.
    private var chosenAudio: String?, chosenSubtitle: String?
    /// The viewer switched the sound on after `--no-audio`. What the engine happens to play is no sign of that.
    var soundWanted = false
    /// What the session did for the file just opened, in words (statistics and tests): "start 0:30", "audio track 2" …
    private(set) var notes: [String] = []

    init(_ options: LaunchOptions) { self.options = options }

    // MARK: Opening

    /// The position a file opens at: nothing with `--no-resume` or a start time (which decides itself once the file is ready),
    /// otherwise what Reel had saved.
    func resumePosition(saved: Double?) -> Double? {
        if options.noResume || options.startTime != nil { return nil }
        return saved
    }

    // MARK: Ready

    /// Runs whenever an engine of the window is ready: after an open, and again when the engine changes or a stream reconnects.
    /// `placeKept`: the film goes on from where it was, so the start time has had its turn.
    func mediaReady(_ model: PlayerModel, placeKept: Bool = false) {
        if !placeKept { stopFiredForThisFile = false }
        notes = []
        if let start = options.startTime, !placeKept {
            let limit = model.duration > 0 ? max(0, model.duration - 0.1) : start
            let target = min(start, limit)
            if target > 0 { model.seek(to: target) }
            notes.append("start \(TimeFormatting.clock(target))")
        }
        if appliedGeneration != model.loadGeneration {
            appliedGeneration = model.loadGeneration
            chosenAudio = nil
            chosenSubtitle = nil
            soundWanted = false
            applyLaunchValues(to: model)
            if let pick = options.audioTrack { applyAudio(pick, to: model) }
            if let pick = options.subtitleTrack { applySubtitle(pick, to: model) }
        } else {
            // Picture and sound switched off are states of the engine: the new one has to be told again.
            var engineOnly = LaunchOptions()
            engineOnly.noVideo = options.noVideo
            engineOnly.noAudio = options.noAudio && !soundWanted
            model.applyLaunchVideoOptions(engineOnly, notes: &notes)
            if let pick = options.audioTrack, model.carriedAudioChoice?.id == chosenAudio { applyAudio(pick, to: model) }
            if let pick = options.subtitleTrack, let chosenSubtitle, model.carriedSubtitleChoice?.id == chosenSubtitle { applySubtitle(pick, to: model) }
        }
        applyWindowOptionsOnce(to: model)
    }

    /// The settings that are plain values: mute, delays, picture shape. For this launch only where the player does not remember them.
    private func applyLaunchValues(to model: PlayerModel) {
        if options.muted, !mutedOnce { mutedOnce = true; model.isMuted = true; notes.append("muted") }
        if let aspect = options.aspect, let value = Framing.Aspect(rawValue: aspect) { model.setAspectOverride(value); notes.append("aspect \(value.title)") }
        if let seconds = options.subtitleDelay { model.setSubtitleDelay(seconds); notes.append("subtitle delay \(seconds)") }
        if let seconds = options.audioDelay { model.setAudioDelay(seconds); notes.append("audio delay \(seconds)") }
        model.applyLaunchVideoOptions(options, notes: &notes)
    }

    private func applyAudio(_ pick: LaunchOptions.TrackPick, to model: PlayerModel) {
        guard let id = Self.trackID(for: pick, in: model.audioTracks) else {
            model.flash(symbol: "waveform", text: "No audio track \(Self.describe(pick))", duration: 3)
            ReelLog.warning("Launch", "--audio-track: no audio track matches \(Self.describe(pick))")
            return
        }
        chosenAudio = id
        model.userPickedAudio = true
        model.setAudioTrack(id, announce: false)
        notes.append("audio \(Self.describe(pick))")
    }

    private func applySubtitle(_ pick: LaunchOptions.TrackPick, to model: PlayerModel) {
        if pick == .off {
            model.userPickedSubtitle = true
            model.setSubtitleTrack(nil, announce: false)
            notes.append("subtitles off")
            return
        }
        guard let id = Self.trackID(for: pick, in: model.subtitleTracks) else {
            model.flash(symbol: "captions.bubble", text: "No subtitle track \(Self.describe(pick))", duration: 3)
            ReelLog.warning("Launch", "--subtitle-track: no subtitle track matches \(Self.describe(pick))")
            return
        }
        chosenSubtitle = id
        model.userPickedSubtitle = true
        model.setSubtitleTrack(id, announce: false)
        notes.append("subtitles \(Self.describe(pick))")
    }

    /// The track a pick means: the Nth in menu order, or the first one in that language.
    static func trackID(for pick: LaunchOptions.TrackPick, in tracks: [TrackOption]) -> String? {
        switch pick {
        case .off: return nil
        case .number(let n): return tracks.indices.contains(n - 1) ? tracks[n - 1].id : nil
        case .language(let code):
            let wanted = LanguageCodes.normalize(code)
            return tracks.first { LanguageCodes.normalize($0.language) == wanted && wanted != nil }?.id
        }
    }

    static func describe(_ pick: LaunchOptions.TrackPick) -> String {
        switch pick {
        case .number(let n): "\(n)"
        case .language(let code): code
        case .off: "off"
        }
    }

    private func applyWindowOptionsOnce(to model: PlayerModel) {
        guard !appliedWindowOptions, let controller = model.windowController else { return }
        appliedWindowOptions = true
        if options.alwaysOnTop { controller.window?.level = .floating; notes.append("always on top") }
        if let size = options.windowSize { controller.setContentSize(Self.contentSize(requested: size, picture: model.displayNaturalSize)); notes.append("window \(Int(size.width))x\(Int(size.height))") }
        if options.fullscreen, !model.isFullScreen { controller.toggleFullScreen(); notes.append("full screen") }
    }

    /// The largest window of the picture's shape that fits inside the requested size (the requested size itself for sound only).
    static func contentSize(requested: CGSize, picture: CGSize) -> NSSize {
        guard picture.width > 0, picture.height > 0 else { return NSSize(width: requested.width, height: requested.height) }
        let scale = min(requested.width / picture.width, requested.height / picture.height)
        return NSSize(width: (picture.width * scale).rounded(), height: (picture.height * scale).rounded())
    }

    // MARK: Playing

    /// Called with every clock tick. At the stop time the file ends as if it had played out; returns true when it did, so the
    /// caller leaves the tick alone.
    func timeDidChange(_ time: Double, in model: PlayerModel) -> Bool {
        guard let stop = options.stopTime else { return false }
        // A loop jumped back before the stop time: it may stop there again.
        if stopFiredForThisFile, time < stop - 0.5 { stopFiredForThisFile = false }
        guard !stopFiredForThisFile, time >= stop else { return false }
        stopFiredForThisFile = true
        model.stopTimeReached(start: options.startTime ?? 0)
        return true
    }

    /// Playback ended and nothing follows.
    func playbackDidFinish(in model: PlayerModel) {
        if options.playAndExit { exitHandler() }
    }
}

extension PlayerModel {
    /// A film clicked on the start screen is the viewer's own.
    func openFromStartScreen(_ url: URL) {
        launchSession = nil
        open(url)
    }

    /// `--stop-time` was reached: a loop starts over, anything else ends here like the end of the file (the playlist moves on, or
    /// playback stops, or Reel quits with `--play-and-exit`).
    func stopTimeReached(start: Double) {
        guard let engine else { return }
        if loopEnabled || playlist.repeatMode == .one || (playlist.repeatMode == .all && playlist.count == 1) {
            seek(to: start)
            return
        }
        engine.pause()
        networkPlayback.isOver = true   // a channel ends here too: its connection was not lost
        engineDidReachEnd(engine)
        networkPlayback.isOver = false
    }
}
