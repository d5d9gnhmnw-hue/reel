import AVFoundation
import AudioToolbox
import Foundation

/// How multichannel sound leaves the extended engine, and how that is reported.
///
/// What the renderer is handed: PCM keeps the source's channels (a layout tag, in that tag's channel order; see
/// SurroundLayout) unless "Downmix surround audio to stereo" is on or the layout is more than the renderer takes (then
/// 7.1 or stereo, folded with ITU coefficients and peak-limited); Dolby Digital and Digital Plus go as compressed
/// packets under their own layout tag. The system does the rest per output: discrete channels on a multichannel device
/// (an HDMI receiver), spatialization on headphones and the built-in speakers when the viewer's Spatial Audio setting
/// allows it, a downmix otherwise. The route change handler restarts the audio from the clock so the hardware is set up
/// again from the format of the first new buffer.
extension HybridEngine {
    /// Multichannel content may be spatialized. This is the renderer's own default; it is stated here so the choice is
    /// visible and tested. Mono and stereo are left to the system (never forced into spatialization).
    func configureAudioOutput(_ renderer: AVSampleBufferAudioRenderer) {
        renderer.allowedAudioSpatializationFormats = .multichannel
        if let uid = enhancementBox.stage.outputDeviceUID { renderer.audioOutputDeviceUniqueID = uid }
    }

    /// "5.1(side) → PCM float 6 ch · MPEG 5.1 A", "5.1 → Dolby Digital 5.1 · system decoder · MPEG 5.1 A", nil without audio.
    var audioOutputSummary: String? {
        guard let decoder = audioDecoder else { return nil }
        if let pcm = decoder as? AudioDecoder { return pcm.outputReport?.line }
        if let dolby = decoder as? DolbyPassthroughDecoder {
            guard let format = dolby.detectedFormat else { return nil }
            let tag = format.layoutTag.map { SurroundLayout.tagName($0) } ?? "unknown"
            return "\(format.layoutName) → \(format.codec == .ac3 ? "AC-3" : "E-AC-3") packets · system decoder · \(tag)"
        }
        return nil
    }

    /// The output device, and what the renderer allows the system to do with surround content.
    var audioDeviceSummary: String { AudioOutputDevices.chosenSummary(uid: enhancementBox.stage.outputDeviceUID) ?? SpatializationText.routeLine(AudioOutputRoute.current()) }
    var audioSpatialSummary: String { SpatializationText.allowedLine(audioRenderer.allowedAudioSpatializationFormats) }

    /// The `--decode-test` line.
    var audioOutputReport: String {
        var text = "audio out: \(audioOutputSummary ?? "no audio") · output: \(audioDeviceSummary) · spatial audio: \(audioSpatialSummary)"
        let stats = statistics()
        if let info = stats.audioInfo { text += "\naudio info: \(info) · \(stats.audioHandling ?? "")" + (stats.audioDownmix.map { " · downmix: \($0)" } ?? "") }
        text += "\n" + audioEnhancementReport
        return text
    }

    /// "night mode: On · gain −7.2 dB now · dialogue boost: On · center +5 dB" (Off when a switch is off).
    var audioEnhancementReport: String {
        let readout = audioEnhancementReadout
        let night = AudioEnhancementText.night(on: enhancementBox.nightMode, readout: readout) ?? "Off"
        let dialogue = AudioEnhancementText.dialogue(on: enhancementBox.dialogueBoost, readout: readout) ?? "Off"
        let boost = AudioEnhancementText.volumeBoost(requested: enhancementBox.volumeBoost, readout: readout) ?? "Off"
        return "audio enhance: night mode: \(night) · dialogue boost: \(dialogue) · volume boost: \(boost)"
    }
}
