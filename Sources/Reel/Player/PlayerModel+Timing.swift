import Foundation

/// Subtitle delay and audio delay for the window's video: stepping, display text, per-video memory.
///
/// Sign convention for both: positive = later. A subtitle delay of +0.3 s shows each cue 0.3 s after its stated time;
/// an audio delay of +0.05 s plays the sound 0.05 s after the picture it belongs to.
extension PlayerModel {
    static let subtitleStep = 0.1
    static let audioStep = 0.05
    /// Subtitles can be moved by up to a minute either way; audio by the engine's limit.
    static let subtitleDelayLimit = 60.0
    /// How far a disc's own subtitles can come forward when the disc is in a drive: what the one reader is ahead of the picture.
    static let driveSubtitleLead = 2.0
    static let driveSubtitleText = "Subtitles of a disc in a drive can be at most 2 s earlier"

    // MARK: Text for the menu and the on-screen message

    static func delayText(_ seconds: Double, decimals: Int) -> String {
        let value = abs(seconds) < 0.0005 ? 0 : seconds
        let number = String(format: "%.\(decimals)f", abs(value))
        return (value > 0 ? "+" : value < 0 ? "-" : "") + number + " s"
    }

    static func subtitleDelayText(_ seconds: Double) -> String { "Subtitle Delay: " + delayText(seconds, decimals: 1) }
    static func audioDelayText(_ seconds: Double) -> String { "Audio Delay: " + delayText(seconds, decimals: 2) }

    /// Values are kept on their step grid so repeated presses never drift (0.1 + 0.1 + 0.1 is not 0.3 in floating point).
    static func snapped(_ seconds: Double, step: Double) -> Double {
        // Rounded to milliseconds as well: 7 × 0.1 is 0.7000000000000001, which would show up in stored values.
        ((seconds / step).rounded() * step * 1000).rounded() / 1000
    }

    var subtitleDelayMenuText: String { Self.subtitleDelayText(subtitleDelay) }
    var audioDelayMenuText: String { Self.audioDelayText(audioDelay) }

    // MARK: What can be shifted

    /// Why the subtitle delay cannot apply to what is on screen, or nil when it can.
    /// The native engine hands built-in subtitle tracks to AVFoundation, which draws them with its own timing;
    /// subtitle files and everything in the extended engine are drawn by Reel and shift exactly.
    var subtitleDelayUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        if engineKind == .native, activeExternalSubtitleID == nil, selectedEmbeddedSubtitleID != nil, engine?.embeddedSubtitles == nil {
            return "Built-in subtitles are drawn by AVFoundation here; load the file instead"
        }
        return nil
    }

    /// Why there is no audio delay, or nil when there is one.
    /// Only the extended engine times its own audio buffers. AVPlayer offers no supported way to move audio against video.
    var audioDelayUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        if engine is HybridEngine { return nil }
        return "AVPlayer has no audio delay; use the Extended engine (Settings)"
    }

    // MARK: Changing

    func nudgeSubtitleDelay(by steps: Int) {
        setSubtitleDelay(subtitleDelay + Double(steps) * Self.subtitleStep)
    }

    func nudgeAudioDelay(by steps: Int) {
        setAudioDelay(audioDelay + Double(steps) * Self.audioStep)
    }

    func resetSubtitleDelay() { setSubtitleDelay(0) }
    func resetAudioDelay() { setAudioDelay(0) }

    func setSubtitleDelay(_ seconds: Double) {
        if let reason = subtitleDelayUnavailableReason {
            flash(symbol: "captions.bubble", text: reason)
            return
        }
        var value = min(max(Self.snapped(seconds, step: Self.subtitleStep), -Self.subtitleDelayLimit), Self.subtitleDelayLimit)
        let onDrive = discStream?.source.isInDrive == true && activeExternalSubtitleID == nil && selectedEmbeddedSubtitleID != nil
        let limited = onDrive && value < -Self.driveSubtitleLead
        if limited { value = -Self.driveSubtitleLead }
        subtitleDelay = value
        (engine as? HybridEngine)?.subtitleLookahead = max(0, -value)
        refreshCues(at: currentTime)
        flash(symbol: "captions.bubble", text: limited ? Self.driveSubtitleText : Self.subtitleDelayText(value))
        rememberTiming(subtitle: true)
    }

    func setAudioDelay(_ seconds: Double) {
        if let reason = audioDelayUnavailableReason {
            flash(symbol: "speaker.wave.2", text: reason)
            return
        }
        let value = Self.snapped(AudioDelayBox.clamped(seconds), step: Self.audioStep)
        audioDelay = value
        flash(symbol: "speaker.wave.2", text: Self.audioDelayText(value))
        rememberTiming(subtitle: false)
        // The engine restarts its audio at the current position when the delay changes; wait until the
        // key stops repeating so holding the shortcut costs one restart, not twenty.
        audioDelayTask?.cancel()
        audioDelayTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.applyAudioDelayToEngine()
        }
    }

    /// Pushes the current audio delay into the engine now.
    func applyAudioDelayToEngine() {
        (engine as? HybridEngine)?.audioDelay = totalAudioDelay
    }

    /// What the engine is given: this video's delay and the output device's.
    /// Only the extended engine can delay sound; the system player plays with none, so nothing is claimed for it.
    var totalAudioDelay: Double { engine is NativeEngine ? 0 : AudioDelayBox.clamped(audioDelay + deviceAudioDelay) }

    // MARK: Per-video memory and reset

    /// A new video starts from what was remembered for it, or from no delay at all.
    func loadRememberedTiming(_ remembered: RememberedTracks?) {
        audioDelayTask?.cancel()
        // The file's own value wins; with none (and no deliberate return to zero) the last episode's applies.
        let carriedSubtitle = SeriesCarry.value(own: remembered?.subtitleDelay, field: "subtitleDelay", remembered: remembered, series: seriesCarry?.subtitleDelay)
        let carriedAudio = SeriesCarry.value(own: remembered?.audioDelay, field: "audioDelay", remembered: remembered, series: seriesCarry?.audioDelay)
        subtitleDelay = Self.usableSubtitleDelay(remembered?.subtitleDelay ?? carriedSubtitle)
        audioDelay = AudioDelayBox.clamped(remembered?.audioDelay ?? carriedAudio ?? 0)
        if (remembered?.subtitleDelay == nil && subtitleDelay != 0) || (remembered?.audioDelay == nil && audioDelay != 0) { seriesCarried.settings = true }
    }

    /// A remembered value from a hand-edited file stays within what the menu offers; NaN and infinity mean no delay.
    static func usableSubtitleDelay(_ seconds: Double?) -> Double {
        guard let seconds, seconds.isFinite else { return 0 }
        return min(max(seconds, -subtitleDelayLimit), subtitleDelayLimit)
    }

    /// Called as an engine starts: the extended engine gets the remembered audio delay before it loads (no restart
    /// needed); the native engine cannot delay audio, so nothing is applied and nothing remembered is overwritten.
    func applyTiming(to engine: any PlaybackEngine) {
        if let hybrid = engine as? HybridEngine {
            // A native engine that gave up (fallback to this one) zeroed the delay; the remembered value is still the user's.
            if audioDelay == 0, let remembered = rememberedForFile?.audioDelay ?? SeriesCarry.value(own: nil, field: "audioDelay", remembered: rememberedForFile, series: seriesCarry?.audioDelay) {
                audioDelay = AudioDelayBox.clamped(remembered)
            }
            hybrid.audioDelay = AudioDelayBox.clamped(audioDelay + deviceAudioDelay)
            hybrid.subtitleLookahead = max(0, -subtitleDelay)
        } else {
            audioDelay = 0
        }
    }

    func rememberTiming(subtitle: Bool) {
        guard preferences.rememberTracks, let url else { return }
        let value = subtitle ? subtitleDelay : audioDelay
        // The correction made for this file's own subtitles has a shift of its own and is never part of the delay, so only the viewer's delay is carried.
        let carried = value
        recordSeries { if subtitle { $0.subtitleDelay = carried } else { $0.audioDelay = value } }
        // Nothing to store for a video that never had a delay (with the series memory on, a return to zero is a choice to keep).
        if value == 0, preferences.rememberedTracks(for: url) == nil, !seriesActive { return }
        preferences.updateRememberedTracks(for: url) { entry in
            if subtitle { entry.subtitleDelay = value == 0 ? nil : value } else { entry.audioDelay = value == 0 ? nil : value }
            entry.setReset(subtitle ? "subtitleDelay" : "audioDelay", value == 0)
        }
        rememberedForFile = preferences.rememberedTracks(for: url)
    }
}
