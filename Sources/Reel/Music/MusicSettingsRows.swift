import SwiftUI

/// Settings ▸ Music: gapless, crossfade, whole-album shuffle and audiobook speed.
struct MusicSettingsRows: View {
    @Bindable var music: MusicPreferences

    var body: some View {
        Toggle("Gapless playback between songs", isOn: $music.gapless)
            .accessibilityLabel("Gapless playback between songs")
        Picker("Crossfade between songs", selection: $music.crossfade) {
            ForEach(MusicPreferences.crossfadeSteps, id: \.self) { seconds in
                Text(seconds == 0 ? "Off" : "\(Int(seconds)) seconds").tag(seconds)
            }
        }
        .hdrControl(words: true)
        .accessibilityLabel("Crossfade between songs")
        Toggle("Shuffle plays whole albums", isOn: $music.shuffleByAlbum)
            .accessibilityLabel("Shuffle plays whole albums")
            .onChange(of: music.shuffleByAlbum) { _, on in if on { WindowManager.shared.controllers.forEach { $0.model.applyAlbumShuffle() } } }   // the list that plays, as the menu does it
        Toggle("Audiobooks remember their own speed", isOn: $music.remembersBookSpeed)
            .accessibilityLabel("Audiobooks remember their own speed")
    }
}

/// Settings ▸ Audio ▸ Volume: which ReplayGain tag Normalize Volume takes (it is applied there and nowhere else; Music statistics only report it).
struct ReplayGainModeRow: View {
    @Bindable var music: MusicPreferences

    var body: some View {
        Picker("Volume leveling uses", selection: $music.replayGainMode) {
            ForEach(ReplayGainInfo.Mode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
        }
        .hdrControl(words: true)
        .accessibilityLabel("Volume leveling uses")
        .help(ReplayGainInfo.Mode.explanation)
    }
}
