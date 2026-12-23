import Foundation

/// Night Mode and Dialogue Boost for the window's video: the two global switches (Audio menu, Settings), what they do to the
/// current track, and the notes the menu shows.
extension PlayerModel {
    var nightMode: Bool { preferences.nightMode }
    var dialogueBoost: Bool { preferences.dialogueBoost }

    /// The audio stream the window is playing (the engines number their tracks differently), when the file's info knows it.
    var selectedAudioStream: StreamInfo? {
        guard let streams = info?.audioStreams, !streams.isEmpty else { return nil }
        if let id = selectedAudioTrackID {
            if id.hasPrefix("s:"), let index = Int(id.dropFirst(2)), let stream = streams.first(where: { $0.index == index }) { return stream }
            if id.hasPrefix("a"), let position = Int(id.dropFirst(1)), streams.indices.contains(position) { return streams[position] }
        }
        return streams.first(where: \.isDefault) ?? streams.first
    }

    /// Whether the playing track has a center channel to raise: nil when that is not known yet (no media, no audio).
    var selectedAudioHasCenter: Bool? {
        guard let stream = selectedAudioStream else { return nil }
        return Self.layoutHasCenter(channels: stream.channels, layout: stream.channelLayout)
    }

    /// 3.0, 4.0, 5.0, 5.1, 6.1, 7.1 … have a center; mono and stereo do not (FFmpeg names "mono" and "stereo"; "2.1" has none).
    static func layoutHasCenter(channels: Int, layout: String?) -> Bool {
        guard channels >= 3 else { return false }
        guard let layout = layout?.lowercased(), !layout.isEmpty else { return true }
        if layout == "2.1" || layout == "quad" || layout == "quad(side)" || layout.hasPrefix("2.1") { return false }
        return true
    }

    /// The note under Dialogue Boost in the Audio menu, nil when the boost has something to raise (or nothing is open).
    var dialogueBoostNote: String? {
        guard hasMedia, selectedAudioHasCenter == false else { return nil }
        return "This track has no center channel, so there is nothing to raise"
    }

    /// Why Night Mode and Dialogue Boost cannot work on what is open, nil when they can.
    var audioEnhancementUnavailableReason: String? {
        guard hasMedia else { return "Open a video first" }
        if info?.audioStreams.isEmpty == true { return "This file has no sound" }
        return enhancementEngineNote
    }

    func setNightMode(_ on: Bool) {
        preferences.nightMode = on
        applyAudioEnhancementToEveryWindow()
        flash(symbol: "moon.stars", text: on ? "Night Mode On" : "Night Mode Off")
    }

    func setDialogueBoost(_ on: Bool) {
        preferences.dialogueBoost = on
        applyAudioEnhancementToEveryWindow()
        var text = on ? "Dialogue Boost On" : "Dialogue Boost Off"
        if on, dialogueBoostNote != nil { text += " (no center channel)" }
        flash(symbol: "person.wave.2", text: text)
    }

    /// The two switches are for every video: the other windows follow at once, like this one.
    private func applyAudioEnhancementToEveryWindow() {
        applyAudioEnhancement()
        WindowManager.shared.applyAudioEnhancement()
    }

    func applyAudioEnhancement() {
        for target in [engine].compactMap({ $0 }) + handOverEngines { target.setAudioEnhancement(night: preferences.nightMode, dialogue: preferences.dialogueBoost) }
    }
}
