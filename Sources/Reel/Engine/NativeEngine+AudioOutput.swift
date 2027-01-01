import AVFoundation
import Foundation

/// Surround sound in the native engine. AVPlayer chooses the layout itself: discrete channels on a multichannel
/// device, spatialized on headphones and the built-in speakers (when the viewer's Spatial Audio setting allows it),
/// folded down otherwise.
extension NativeEngine {
    /// Multichannel content may be spatialized, on top of whatever the item already allows (for video its default is
    /// mono, stereo and multichannel); nothing is taken away and stereo is not forced into it.
    static func allowSpatialization(on item: AVPlayerItem) {
        item.allowedAudioSpatializationFormats.formUnion(.multichannel)
    }

    var audioOutputSummary: String? {
        guard let a = info?.audioStreams.first else { return nil }
        let layout = a.channelLayout ?? "\(a.channels) ch"
        return "\(layout) → AVPlayer chooses the output layout"
    }

    var audioDeviceSummary: String { AudioOutputDevices.chosenSummary(uid: enhancementBox.stage.outputDeviceUID) ?? SpatializationText.routeLine(AudioOutputRoute.current()) }
    var audioSpatialSummary: String { SpatializationText.allowedLine(item?.allowedAudioSpatializationFormats ?? .multichannel) }

    // MARK: Night Mode and Dialogue Boost

    /// AVPlayer cannot be handed processed PCM, so a tap sits on the item's audio tracks while a switch is on; with both off
    /// there is no audio mix at all and playback is exactly what it was.
    func setAudioEnhancement(night: Bool, dialogue: Bool) {
        guard night != enhancementBox.nightMode || dialogue != enhancementBox.dialogueBoost else { return }
        enhancementBox.nightMode = night
        enhancementBox.dialogueBoost = dialogue
        refreshAudioMix()
    }

    var audioEnhancementReport: String {
        let readout = enhancementBox.readout
        let night = AudioEnhancementText.night(on: enhancementBox.nightMode, readout: readout) ?? "Off"
        let dialogue = AudioEnhancementText.dialogue(on: enhancementBox.dialogueBoost, readout: readout) ?? "Off"
        let boost = AudioEnhancementText.volumeBoost(requested: enhancementBox.volumeBoost, readout: readout) ?? "Off"
        return "audio enhance: night mode: \(night) · dialogue boost: \(dialogue) · volume boost: \(boost) · tap installed: \(hasEnhancementTap ? "yes" : "no")"
    }

    var audioEnhancementReadout: AudioEnhancementBox.Readout { enhancementBox.readout }

    /// Installs or removes the audio mix to match the switches. The taps read the switches themselves for every buffer, so
    /// turning the other switch on or off needs no new mix.
    func refreshAudioMix() {
        guard let item else { return }
        enhancementGeneration += 1
        let generation = enhancementGeneration
        guard enhancementBox.isActive else {
            // Taking the tap off a playing item stops it for a tenth of a second and putting it on again once more: it stays as long as the film plays (with nothing to do it touches no sample).
            // Passing through it has to go at once: with a tap the system decodes the sound.
            if item.audioMix != nil, !isPlaying || enhancementBox.stage.passThrough { setAudioMix(nil, on: item) }
            setEnhancementUnavailable(nil)
            return
        }
        guard item.audioMix == nil else { return }
        let asset = asset, box = enhancementBox
        Task { [weak self, weak item] in
            let mix = await AudioDynamicsTap.makeMix(for: asset, box: box)
            await MainActor.run {
                guard let self, let item, self.item === item, self.enhancementGeneration == generation, box.isActive, item.audioMix == nil else { return }
                if let mix { self.setAudioMix(mix, on: item) }
                // No tap could be made: a stream (HLS) hands the system's player no audio track to tap, or there is no sound at all.
                self.setEnhancementUnavailable(mix == nil ? Self.unavailableText(for: asset.url, features: self.audioFeaturesInUse) : nil)
            }
        }
    }

    /// A jump interrupts the sound anyway: a tap that has nothing to do goes with it (every jump with one takes a quarter of a second longer, and Dolby Atmos is decoded to plain surround for it).
    func letIdleTapGo() {
        if let item, item.audioMix != nil, !enhancementBox.isActive { item.audioMix = nil }
    }

    private func setAudioMix(_ mix: AVAudioMix?, on item: AVPlayerItem) {
        let place = item.currentTime()
        item.audioMix = mix
        holdPlace(of: item, at: place)
    }

    /// Every audio feature that is switched on and works inside the tap: the ones that cannot be applied when no tap can be made (the sound of a
    /// stream the system will not hand over, or a video with no sound). Volume Boost counts above 100 %.
    var audioFeaturesInUse: [String] {
        let stage = enhancementBox.stage.snapshot
        var names: [String] = []
        if enhancementBox.nightMode { names.append("Night Mode") }
        if enhancementBox.dialogueBoost { names.append("Dialogue Boost") }
        if enhancementBox.volumeBoost > 1 { names.append("Volume Boost") }
        if stage.eqActive { names.append("Equalizer") }
        if stage.stereoMode != .stereo { names.append("Stereo Mode") }
        if stage.normalizeOn { names.append("Normalize Volume") }
        return names
    }

    /// "Night Mode and Equalizer cannot be applied to this video": names every feature that is on (all six when none is, for a general line).
    static func unavailableText(for url: URL, features: [String]? = nil) -> String {
        let names = (features?.isEmpty ?? true) ? Self.allAudioFeatures : features!
        let list = names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1] : names[0]
        return "\(list) cannot be applied to " + (url.isFileURL ? "this video" : "streaming video")
    }

    nonisolated static let allAudioFeatures = ["Night Mode", "Dialogue Boost", "Volume Boost", "Equalizer", "Stereo Mode", "Normalize Volume"]

    private func setEnhancementUnavailable(_ reason: String?) {
        guard reason != enhancementUnavailableReason else { return }
        enhancementUnavailableReason = reason
        delegate?.engineAudioEnhancementAvailabilityDidChange(self)
    }

    var audioEnhancementUnavailableReason: String? { enhancementUnavailableReason }

    /// An audio mix with taps is on the item (for tests and the statistics).
    var hasEnhancementTap: Bool { item?.audioMix != nil }
}
