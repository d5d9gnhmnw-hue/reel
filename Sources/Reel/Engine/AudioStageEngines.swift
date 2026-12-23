import AVFoundation
import Foundation

/// The extended engine's side of the audio stage. It decodes up to a couple of seconds ahead of the clock, so a changed setting (equalizer,
/// stereo mode, normalization, pass-through) reaches the speakers only after the sound already queued. Once the changes stop (a slider
/// being dragged makes many), the audio restarts at the current position like it does for an audio delay change: at most every half second.
extension HybridEngine: AudioStageEngine {
    func audioStageDidChange() {
        let controls = enhancementBox.stage
        controls.pendingRestart?.cancel()
        guard canRestartAudio else { return }
        let now = Date()
        if controls.firstPending == nil { controls.firstPending = now }
        let wait = max(0, min(0.15, 0.5 - now.timeIntervalSince(controls.firstPending ?? now)))
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.enhancementBox.stage.firstPending = nil
                guard self.canRestartAudio else { return }
                self.restartWithCurrentSelection()
            }
        }
        controls.pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    func setAudioOutputDevice(uid: String?) {
        enhancementBox.stage.outputDeviceUID = uid
        let current = audioRenderer.audioOutputDeviceUniqueID
        guard current != uid else { return }
        if let uid {
            audioRenderer.audioOutputDeviceUniqueID = uid
        } else if canRestartAudio {
            // The renderer takes no nil device (it raises); a fresh one follows the system default. The audio restarts from the clock.
            restartWithCurrentSelection(freshRenderer: true)
        } else {
            replaceAudioRenderer()
        }
    }

    func updatePitchAlgorithm() {
        let audioOnly = info?.streams.contains { $0.kind == .video && !$0.isAttachedPicture } != true
        let wanted = AudioPitchPolicy.algorithm(rate: rate, audioOnly: audioOnly)
        if audioRenderer.audioTimePitchAlgorithm != wanted { audioRenderer.audioTimePitchAlgorithm = wanted }
    }
}

/// The native engine's side: the tap reads the settings for every buffer, so only the mix has to exist (see refreshAudioMix).
extension NativeEngine: AudioStageEngine {
    func audioStageDidChange() { refreshAudioMix() }

    func setAudioOutputDevice(uid: String?) {
        enhancementBox.stage.outputDeviceUID = uid
        if player.audioOutputDeviceUniqueID != uid { player.audioOutputDeviceUniqueID = uid }
    }

    func updatePitchAlgorithm() {
        let audioOnly = info?.streams.contains { $0.kind == .video && !$0.isAttachedPicture } != true
        let wanted = AudioPitchPolicy.algorithm(rate: rate, audioOnly: audioOnly)
        if let item, item.audioTimePitchAlgorithm != wanted { item.audioTimePitchAlgorithm = wanted }
    }
}
