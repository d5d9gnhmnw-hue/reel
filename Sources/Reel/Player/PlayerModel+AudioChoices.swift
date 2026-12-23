import Foundation

/// Audio ▸ Downmix (per video, remembered with the file) and the audio delay of the output device (per device, whatever is playing).
extension PlayerModel {
    // MARK: Downmix

    /// Why there is no downmix choice for what is on screen, or nil when there is one.
    var downmixUnavailableReason: String? {
        guard hasMedia else { return MenuReasons.noVideo }
        guard engine is HybridEngine else { return "AVPlayer folds surround sound itself; use the Extended engine (Settings)" }
        if passingThrough { return Self.passThroughReason }
        if let channels = selectedAudioStream?.channels, channels <= 2 { return "This audio track has no surround channels to fold" }
        return nil
    }

    func setDownmixMode(_ mode: DownmixMode) {
        if let reason = downmixUnavailableReason {
            flash(symbol: "speaker.wave.2", text: reason)
            return
        }
        guard mode != downmixMode else { return }
        downmixMode = mode
        (engine as? HybridEngine)?.downmixMode = mode
        flash(symbol: "speaker.wave.2", text: "Downmix: \(mode.title)")
        rememberDownmix()
    }

    func rememberDownmix() {
        guard preferences.rememberTracks, let url else { return }
        if downmixMode == .automatic, preferences.rememberedTracks(for: url) == nil { return }
        let raw = downmixMode == .automatic ? nil : downmixMode.rawValue
        preferences.updateRememberedTracks(for: url) { $0.downmix = raw }
        rememberedForFile = preferences.rememberedTracks(for: url)
    }

    func loadRememberedDownmix(_ remembered: RememberedTracks?) {
        downmixMode = remembered?.downmix.flatMap(DownmixMode.init(rawValue:)) ?? .automatic
    }

    func applyDownmix(to engine: any PlaybackEngine) {
        (engine as? HybridEngine)?.downmixMode = downmixMode
    }

    // MARK: Delay of the output device

    var outputDeviceName: String? { audioStage.currentDevice?.name }

    /// Called whenever the output device may have changed (and as a window's engine starts): the delay kept for that device replaces the old one.
    func adoptOutputDeviceDelay(for device: AudioOutputDevice?) {
        let value = preferences.audio.deviceDelay(for: device?.uid)
        guard value != deviceAudioDelay else { return }
        deviceAudioDelay = value
        applyAudioDelayToEngine()
    }

    var deviceDelayUnavailableReason: String? {
        if let reason = audioDelayUnavailableReason { return reason }
        if audioStage.currentDevice == nil { return "No audio output is connected" }
        return nil
    }

    static func deviceDelayText(_ seconds: Double, device: String?) -> String {
        "Delay for \(device ?? "This Output"): " + delayText(seconds, decimals: 2)
    }

    var deviceDelayMenuText: String { Self.deviceDelayText(deviceAudioDelay, device: outputDeviceName) }

    func nudgeDeviceDelay(by steps: Int) { setDeviceDelay(deviceAudioDelay + Double(steps) * Self.audioStep) }
    func resetDeviceDelay() { setDeviceDelay(0) }

    func setDeviceDelay(_ seconds: Double) {
        if let reason = deviceDelayUnavailableReason {
            flash(symbol: "speaker.wave.2", text: reason)
            return
        }
        guard let uid = audioStage.currentDevice?.uid else { return }
        let value = Self.snapped(AudioDelayBox.clamped(seconds), step: Self.audioStep)
        preferences.audio.setDeviceDelay(value, for: uid)
        deviceAudioDelay = preferences.audio.deviceDelay(for: uid)
        flash(symbol: "speaker.wave.2", text: Self.deviceDelayText(deviceAudioDelay, device: outputDeviceName))
        audioDelayTask?.cancel()
        audioDelayTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.applyAudioDelayToEngine()
        }
    }

    /// The statistics row: both delays and the sum the engine uses ("video +0.20 s · Bluetooth Speaker +0.15 s = +0.35 s"). Nil when neither is set.
    var audioDelayStatistics: String? {
        guard !(engine is NativeEngine), audioDelay != 0 || deviceAudioDelay != 0 else { return nil }
        let name = outputDeviceName ?? "output"
        return "video \(Self.delayText(audioDelay, decimals: 2)) · \(name) \(Self.delayText(deviceAudioDelay, decimals: 2)) = \(Self.delayText(totalAudioDelay, decimals: 2))"
    }
}
