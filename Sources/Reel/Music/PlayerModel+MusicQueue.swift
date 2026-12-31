import AVFoundation
import Foundation

/// The next track of a music playlist while it is being prepared: opened, decoder primed, paused, waiting for its moment.
/// Plain data (no logic); the logic is in `PlayerModel+MusicQueue.swift`.
final class GaplessSlot {
    struct Prepared {
        let url: URL
        let info: MediaInfo
        let demuxer: Demuxer
        let engine: any PlaybackEngine
        let kind: EngineKind
        /// The saved resume point the engine was already moved to, if any.
        var resumedAt: Double?
    }
    var prepared: Prepared?
    /// The file being probed right now.
    var preparing: URL?
    /// Bumped whenever the preparation is dropped, so a late probe result knows it is stale.
    var token = 0
    /// Stops the measurement of the next song's level when the preparation is dropped.
    var levelInterrupt: IOInterruptToken?
    /// When the prepared engine was told to start, on the host clock.
    var scheduledHost: CMTime?
    /// Set while `open` is taking the prepared track over; `startEngine` then adopts its engine.
    var adopting = false
    var adopted: Prepared?
    /// The outgoing songs of crossfades, oldest first, until each has faded away. More than one only when the viewer jumps to the end of a song
    /// that is still coming in (a fade is never longer than half a song).
    var fades: [Fade] = []
    /// When the song on screen began to come in, and over how long. Kept beside the fades: an older song can still be going out when this one is in.
    var comingIn: (began: Date, seconds: Double)?
    /// A file that was probed and cannot be queued (a video, a broken file): not tried again until the playing song or the next entry changes.
    var refused: URL?
    var fadeStart: DispatchWorkItem?
    /// Next-file probes started (tests: a file that is refused is opened once).
    var probes = 0
    /// Hand-overs done in this window, and the last one's kind ("gapless" or "crossfade 4 s"), for the statistics panel.
    var joins = 0
    var lastJoin: String?
    /// How far the old track's end came from the moment the next one was scheduled to start (seconds; 0 = exact).
    var lastSkew: Double?
    /// Estimated end minus the extended engine's exact end of its last queued sample (seconds), when it was available.
    var estimateError: Double?

    struct Fade {
        let old: FadingEngine
        let began: Date
        let seconds: Double
        /// How far this song had come in itself when it began to go out (1 unless its own fade was still running).
        let gain: Float
        var timer: Timer?
        var progress: Double { seconds > 0 ? min(1, max(0, Date().timeIntervalSince(began) / seconds)) : 1 }
    }
}

extension PlayerModel {
    /// How long before the end the next track is opened.
    nonisolated static let gaplessPrepareLead = 10.0
    /// How long before the start moment the host-clock start is handed to the engine.
    nonisolated static let gaplessScheduleLead = 1.5
    /// How long the next song's level may be waited for, and how long before the end it has to be open whatever the level.
    nonisolated static let levelWait = 3.0
    nonisolated static let levelMargin = 4.0
    /// Tests only: seconds that opening the next song takes on a slow drive.
    nonisolated(unsafe) static var slowOpenForTests = 0.0
    /// How long before the start moment the system player is told to start at any speed but 1x.
    nonisolated static let gaplessSpeedLead = 0.05
    /// Prediction error that cancels a scheduled start (a seek, a pause, a speed change moved the end).
    nonisolated static let gaplessTolerance = 0.15

    private var crossfadeSeconds: Double { MusicPreferences.shared.crossfade }
    /// The crossfade between these two songs: the setting, but at most half of the shorter one. So a song has always come in fully before it
    /// goes out again, and a list of short songs neither fades to near silence nor piles up engines.
    private func crossfade(from playing: any PlaybackEngine, into next: GaplessSlot.Prepared) -> Double {
        let coming = next.info.duration > 0 ? next.info.duration - (next.resumedAt ?? 0) : .infinity
        return min(crossfadeSeconds, max(0, min(playing.duration, coming)) / 2 / Double(max(0.1, playing.rate)))
    }
    private var wantsHandOver: Bool { MusicPreferences.shared.gapless || MusicPreferences.shared.crossfade > 0 }

    /// The file that follows the playing one in this playlist, when playback moves on by itself and the hand-over can be exact.
    var gaplessNextURL: URL? {
        guard isAudioOnly, wantsHandOver, preferences.autoAdvance, playlist.continuesAutomatically, playlist.repeatMode != .one,
              !loopEnabled, abLoop.a == nil, detailsEditingURL == nil, receiverName == nil, playlist.hasNext,
              // "Stop here" (the playlist's mark, or the sleep timer's End of Current Video) means no next song, queued or faded in.
              !stopsAfterCurrent, !SleepTimer.shared.waitsForEnd(of: self) else { return nil }
        let next: URL?
        if playlist.isShuffled {
            next = playlist.shuffleQueue.first
        } else if playlist.index + 1 < playlist.count {
            next = playlist.items[playlist.index + 1]
        } else {
            next = playlist.repeatMode == .all && playlist.count > 1 ? playlist.items[0] : nil
        }
        guard let next, next.isFileURL, next != url else { return nil }
        return next
    }

    /// Why this file cannot be edited right now, when another engine of this window holds it: the song queued as the next one is already
    /// open in a prepared engine (Edit Details replaces the file on disk, and that engine must never be left reading a file that changed).
    func detailsEditHeldReason(for url: URL?, isDisc: Bool? = nil) -> String? {
        if isLive { return detailsEditRefusal(for: nil) }
        guard let url else { return nil }
        if let reason = detailsEditRefusal(for: url, isDisc: isDisc) { return reason }
        let slot = music.gapless
        if slot.prepared?.url == url || slot.preparing == url { return "This song is already queued as the next one. Edit it once it plays." }
        return nil
    }

    /// Where the next file starts: its saved resume point (the same rule the normal open uses), or nil for the beginning.
    func gaplessResumePosition(for next: URL, info: MediaInfo) -> Double? {
        let duration = info.duration
        guard preferences.resumePlayback, !BookSpeed.isSong(url: next, info: info), let seek = preferences.savedPosition(for: next), seek > 5, duration == 0 || seek < duration - 10 else { return nil }
        return seek
    }

    /// The audio delay the viewer saved for the next file; the extended engine starts with it, as the normal open does.
    func gaplessAudioDelay(for next: URL) -> Double {
        // The delay of the output device applies to whatever plays on it, so the next song carries it too (the hand-over adds nothing later).
        let saved = preferences.rememberTracks ? (preferences.rememberedTracks(for: next)?.audioDelay ?? 0) : 0
        return AudioDelayBox.clamped(saved + deviceAudioDelay)
    }

    /// The downmix remembered for the next song (a multichannel file folds like it did last time), or Automatic.
    func gaplessDownmix(for next: URL) -> DownmixMode {
        guard preferences.rememberTracks else { return .automatic }
        return preferences.rememberedTracks(for: next)?.downmix.flatMap(DownmixMode.init(rawValue:)) ?? .automatic
    }

    /// Called from every time update of the playing engine.
    func gaplessTick(at time: Double) {
        guard let engine, isAudioOnly, isPlaying, engine.duration > 0 else { return }
        let slot = music.gapless
        guard let next = gaplessNextURL else {
            if slot.prepared != nil || slot.preparing != nil { cancelPreparedTrack() }
            return
        }
        let remaining = max(0, engine.duration - engine.currentTime) / Double(max(0.1, engine.rate))
        if let prepared = slot.prepared, prepared.url != next { cancelPreparedTrack(); return }
        if slot.prepared == nil, slot.preparing == nil, slot.refused != next, remaining < Self.gaplessPrepareLead + crossfadeSeconds, remaining > 0.4 {
            prepareTrack(next)
        }
        guard let prepared = slot.prepared else { return }
        // Nothing comes on under a held knob: where the viewer lets go decides.
        if isScrubbing { cancelPreparedSchedule(); return }
        // While a jump waits for its drive the clock stands: nobody knows yet when this song ends, and the next one must not begin before it goes on.
        if let hybrid = engine as? HybridEngine, hybrid.secondsWaitingForPlace > 0 { cancelPreparedSchedule(); return }
        let xf = crossfade(from: engine, into: prepared)
        let nowHost = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        // With an audio delay the clock's end is not where the sound ends; the extended engine knows the sound's real end.
        let exactEnd = (engine as? HybridEngine)?.audioEndHostTime()
        if let scheduled = slot.scheduledHost {
            // The end moved (seek, speed change): start over with the new prediction.
            let predicted = exactEnd.map { $0.seconds - xf } ?? (nowHost + remaining - xf)
            if abs(predicted - scheduled.seconds) > Self.gaplessTolerance { cancelPreparedSchedule() }
            return
        }
        if audioDelay != 0, exactEnd == nil { return }
        guard remaining <= xf + Self.gaplessScheduleLead, remaining > xf + 0.05, prepared.engine.canStartAtHostTime else { return }
        var startSeconds = nowHost + remaining - xf
        // The extended engine knows exactly when its last queued sample ends on the host clock; use that over the estimate.
        if let hybrid = engine as? HybridEngine, let end = hybrid.audioEndHostTime() {
            slot.estimateError = startSeconds - (end.seconds - xf)
            startSeconds = end.seconds - xf
        } else {
            slot.estimateError = nil
        }
        let start = CMTime(seconds: startSeconds, preferredTimescale: 1_000_000_000)
        slot.scheduledHost = start
        if xf > 0 { prepared.engine.volume = 0 }
        startPrepared(prepared, at: start)
        if xf > 0 {
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.beginCrossfade() } }
            slot.fadeStart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, remaining - xf), execute: work)
        }
    }

    /// At any speed but 1x the system player starts (1 - 1/speed) of the lead too early (measured: 450 ms at 1.5x with a lead of 1.4 s,
    /// 0 to 4 ms with 0.05 s), so it is told only then. A main thread that was busy makes the start late by that much, never one in the past:
    /// that would cut off the song's beginning.
    private func startPrepared(_ prepared: GaplessSlot.Prepared, at start: CMTime) {
        let lead = start.seconds - CMClockGetTime(CMClockGetHostTimeClock()).seconds - Self.gaplessSpeedLead
        guard prepared.kind == .native, abs(prepared.engine.rate - 1) > 0.001, lead > 0 else { prepared.engine.startPlaying(atHostTime: start); return }
        let slot = music.gapless
        DispatchQueue.main.asyncAfter(deadline: .now() + lead) {
            MainActor.assumeIsolated {
                guard slot.scheduledHost == start, slot.prepared?.engine === prepared.engine else { return }
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                prepared.engine.startPlaying(atHostTime: CMTimeMaximum(start, now + CMTime(seconds: 0.02, preferredTimescale: 1000)))
            }
        }
    }

    private func prepareTrack(_ next: URL) {
        let slot = music.gapless
        slot.preparing = next
        slot.probes += 1
        let token = slot.token
        let interrupt = IOInterruptToken()
        let model = self
        // Normalize Volume: the next song gets its level before its first sound. A level that must be measured is waited for only as
        // long as this song has time to spare; the next one starts on time either way.
        let leveling = audioStage.levelQuestion(for: next)
        let spare = (engine.map { max(0, $0.duration - $0.currentTime) / Double(max(0.1, $0.rate)) } ?? 0) - crossfadeSeconds - Self.levelMargin
        let latest = Date().addingTimeInterval(spare)   // a moment, not a length: a slow drive uses this time up while it opens the song
        let levelInterrupt = IOInterruptToken()
        slot.levelInterrupt = levelInterrupt
        let slow = Self.slowOpenForTests
        Task.detached(priority: .userInitiated) {
            let result = Result { let o = try MediaProbe.open(next, interrupt: interrupt); o.demuxer.joinTimeline(); return o }
            if slow > 0 { try? await Task.sleep(for: .seconds(slow)) }
            var level: AudioStageCoordinator.Level?
            if let leveling, let info = (try? result.get())?.info, info.isAudioOnly {
                level = await leveling.answer(for: info, within: min(Self.levelWait, latest.timeIntervalSinceNow), interrupt: levelInterrupt)
            }
            await MainActor.run {
                                let slot = model.music.gapless
                guard slot.token == token, slot.preparing == next else { return }
                slot.preparing = nil
                guard model.gaplessNextURL == next else { return }
                guard case .success(let opened) = result, opened.info.isAudioOnly else { slot.refused = next; return }
                let kind = EngineSelector.choose(for: opened.info, mode: model.preferences.engineMode)
                let engine: any PlaybackEngine = kind == .extended
                    ? HybridEngine(demuxer: opened.demuxer, options: model.preferences.engineOptions, info: opened.info)
                    : NativeEngine(url: next, info: opened.info, alwaysNative: model.preferences.engineMode == .native)
                engine.volume = Float(model.volume * model.sleepFade)
                engine.isMuted = model.isMuted
                engine.rate = model.speedForNextSong(next, info: opened.info)
                (engine as? HybridEngine)?.downmixMode = model.gaplessDownmix(for: next)   // before Night Mode: Night Downmix turns it on
                engine.setAudioEnhancement(night: model.preferences.nightMode, dialogue: model.preferences.dialogueBoost)
                model.audioStage.carry(to: engine)
                if let level { model.audioStage.know(level, in: engine) }
                if let hybrid = engine as? HybridEngine { hybrid.audioDelay = model.gaplessAudioDelay(for: next) }
                if let native = engine as? NativeEngine, let playing = model.engine as? NativeEngine { native.carryOutputRoute(from: playing) }
                engine.load()
                // A saved resume point: the next track is buffered from there, so the hand-over still starts it at once.
                let resume = model.gaplessResumePosition(for: next, info: opened.info)
                if let resume { engine.seek(to: resume) }
                slot.prepared = GaplessSlot.Prepared(url: next, info: opened.info, demuxer: opened.demuxer, engine: engine, kind: kind, resumedAt: resume)
            }
        }
    }

    /// The playing engine stopped: a pause by the viewer cancels the scheduled start; the engine stopping at the very end of the file does not.
    func cancelPreparedScheduleIfPaused(_ engine: any PlaybackEngine) {
        guard music.gapless.scheduledHost != nil else { return }
        if engine.duration - engine.currentTime > 0.25 { cancelPreparedSchedule() }
    }

    /// The volume and the speed chosen in the last seconds of a song are the next one's from its first moment.
    func passOnToPreparedSong() {
        let slot = music.gapless
        guard let next = slot.prepared else { return }
        let speed = speedForNextSong(next.url, info: next.info)
        // A start that is already ordered was worked out for the old speed, and an engine told to run changes its speed by starting.
        if next.engine.rate != speed { cancelPreparedSchedule(); next.engine.rate = speed }
        // (One that is about to fade in starts at nothing; the fade follows the volume.)
        if slot.scheduledHost == nil || crossfadeSeconds == 0 { next.engine.volume = Float(volume * sleepFade) }
    }

    /// Stops a scheduled start (the prepared engine waits again).
    func cancelPreparedSchedule() {
        let slot = music.gapless
        guard slot.scheduledHost != nil else { return }
        slot.scheduledHost = nil
        slot.fadeStart?.cancel()
        slot.fadeStart = nil
        slot.prepared?.engine.pause()
    }

    /// Drops the next track's preparation altogether.
    func cancelPreparedTrack() {
        let slot = music.gapless
        slot.token += 1
        slot.levelInterrupt?.cancel()
        slot.levelInterrupt = nil
        slot.preparing = nil
        slot.fadeStart?.cancel()
        slot.fadeStart = nil
        slot.scheduledHost = nil
        slot.refused = nil
        if let prepared = slot.prepared {
            slot.prepared = nil
            prepared.engine.delegate = nil
            prepared.engine.shutdown()
        }
    }

    /// The playing track ended: if the next one is ready, take it over (it is already playing when it was scheduled).
    func adoptPreparedAtEnd() -> Bool {
        let slot = music.gapless
        guard let prepared = slot.prepared, gaplessNextURL == prepared.url, slot.scheduledHost != nil || prepared.engine.canStartAtHostTime else {
            cancelPreparedTrack()
            return false
        }
        if let scheduled = slot.scheduledHost { slot.lastSkew = CMClockGetTime(CMClockGetHostTimeClock()).seconds - scheduled.seconds } else { slot.lastSkew = nil }
        slot.lastJoin = slot.scheduledHost != nil ? "gapless" : "gapless (late start)"
        slot.joins += 1
        slot.adopting = true
        let ending = engine
        openingByItself { openNext() }
        if let ending, engine === ending {
            // Nothing could be opened (every other entry is gone): the queued engine must not stay behind.
            slot.adopting = false
            cancelPreparedTrack()
            return false
        }
        return true
    }

    /// Crossfade: at the start of the overlap the window switches to the next track; the old engine keeps playing underneath and fades out.
    private func beginCrossfade() {
        let slot = music.gapless
        slot.fadeStart = nil
        guard let engine, let prepared = slot.prepared, slot.scheduledHost != nil, gaplessNextURL == prepared.url, isPlaying, !isScrubbing else {
            cancelPreparedTrack()
            return
        }
        let old = engine
        let reached = fadeInGain
        let oldURL = url
        let xf = crossfade(from: engine, into: prepared)
        slot.adopting = true
        crossfadeOut = old
        // The fade counts from here: opening the next song takes a moment, and the old one's end would be that much late.
        let began = Date()
        openingByItself { openNext() }
        crossfadeOut = nil
        if self.engine === old {
            // Nothing could be opened (every other entry is gone): the song on screen goes on to its end.
            slot.adopting = false
            cancelPreparedTrack()
            return
        }
        slot.lastJoin = "crossfade \(xf < 1 ? String(format: "%.1f", xf) : String(Int(xf.rounded()))) s"
        slot.joins += 1
        if let oldURL {
            preferences.savePosition(nil, for: oldURL)
            LibraryHistory.shared.noteFinished(oldURL)
        }
        runFade(old: old, seconds: xf, gain: reached, began: began)
    }

    private func runFade(old engineToFade: any PlaybackEngine, seconds: Double, gain: Float, began: Date) {
        let slot = music.gapless
        let old = FadingEngine(engineToFade)
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); old.engine.shutdown(); return }
                let fades = self.music.gapless.fades
                guard let fade = fades.first(where: { $0.old === old }) else { timer.invalidate(); return }
                // While the new song's open is still on its way there is nothing "not playing" yet: the old one fades on.
                let arriving = self.engine == nil && self.status == .loading
                if !self.isPlaying, !arriving { self.finishFade(); return }
                if fade.progress >= 1 { self.finishFade(old); return }
                let level = Float(self.volume * self.sleepFade)
                old.engine.volume = level * fade.gain * Float(cos(fade.progress * .pi / 2))
                // Only the newest fade has the song on screen coming in.
                if fades.last?.old === old { self.engine?.volume = self.handOverVolume }
            }
        }
        slot.comingIn = (began, seconds)
        slot.fades.append(GaplessSlot.Fade(old: old, began: began, seconds: seconds, gain: gain, timer: timer))
    }

    /// Ends the running crossfades now (or one of them): each outgoing engine is closed, and with none left the song on screen has the
    /// viewer's volume.
    func finishFade(_ only: FadingEngine? = nil) {
        let slot = music.gapless
        let ending = slot.fades.filter { only == nil || $0.old === only }
        guard !ending.isEmpty else { return }
        slot.fades.removeAll { fade in ending.contains { $0.old === fade.old } }
        for fade in ending {
            fade.timer?.invalidate()
            fade.old.engine.delegate = nil
            fade.old.engine.shutdown()
        }
        if slot.fades.isEmpty { engine?.volume = handOverVolume }
    }

    /// How far the song on screen has come in: 1 unless a fade is running.
    private var fadeInGain: Float {
        guard !music.gapless.fades.isEmpty, let coming = music.gapless.comingIn, coming.seconds > 0 else { return 1 }
        return Float(sin(min(1, max(0, Date().timeIntervalSince(coming.began) / coming.seconds)) * .pi / 2))
    }

    /// The volume of the song on screen: the viewer's (with the sleep timer's fade), or what the running crossfade has reached.
    var handOverVolume: Float { Float(volume * sleepFade) * fadeInGain }

    /// Closes an engine that `open` took over but that never reached the window (another open or a close came first).
    func dropAdoptedTrack() {
        guard let adopted = music.gapless.adopted else { return }
        music.gapless.adopted = nil
        adopted.engine.delegate = nil
        adopted.engine.shutdown()
    }

    /// A pause while the next song's open is still on its way: the queued engine is stopped too, and the outgoing song with it.
    func pauseHandOver() {
        guard engine == nil else { return }
        music.gapless.adopted?.engine.pause()
        finishFade()
    }

    /// Every engine of this window that is not the one on screen: the outgoing song, the queued one, the one being taken over.
    var handOverEngines: [any PlaybackEngine] {
        let slot = music.gapless
        return slot.fades.map(\.old.engine) + [slot.prepared?.engine, slot.adopted?.engine].compactMap { $0 }
    }

    /// `open` asks for the prepared track's probe result when this is the hand-over; any other open drops the preparation.
    func takePreparedOpen(for url: URL) -> (demuxer: Demuxer, info: MediaInfo)? {
        let slot = music.gapless
        defer { slot.adopting = false }
        dropAdoptedTrack()
        guard slot.adopting, let prepared = slot.prepared, prepared.url == url else {
            cancelPreparedTrack()
            return nil
        }
        slot.prepared = nil
        slot.scheduledHost = nil
        slot.adopted = prepared
        return (prepared.demuxer, prepared.info)
    }
}

/// Carries the fading engine into the timer's closure (everything touches it on the main thread).
final class FadingEngine: @unchecked Sendable {
    let engine: any PlaybackEngine
    init(_ engine: any PlaybackEngine) { self.engine = engine }
}
