import SwiftUI

/// Audio ▸ Music ▸ Gapless Playback, Crossfade, Shuffle Whole Albums. Settings that apply to the next hand-over, not to a window. (A submenu of the
/// Audio menu: the Playback menu is already as tall as a 13-inch screen allows.)
struct MusicPlaybackMenuItems: View {
    let model: PlayerModel?
    @Bindable private var music = MusicPreferences.shared

    init(model: PlayerModel?) { self.model = model }

    var body: some View {
        let hasMedia = model?.hasMedia == true
        let reason = MenuReasons.when(!hasMedia, MenuReasons.noVideo)
        Divider()
        Menu("Music") {
            Toggle("Gapless Playback", isOn: $music.gapless)
                .disabled(!hasMedia)
                .help(hasMedia ? "The next song starts the instant one ends" : reason)
            Menu("Crossfade") {
                ForEach(MusicPreferences.crossfadeSteps, id: \.self) { seconds in
                    Button(action: { music.crossfade = seconds }) {
                        let title = seconds == 0 ? "Off" : "\(Int(seconds)) Seconds"
                        if music.crossfade == seconds { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            }
            .disabled(!hasMedia)
            .help(hasMedia ? "Overlap the end of one song with the start of the next" : reason)
            Toggle("Shuffle Whole Albums", isOn: Binding(get: { music.shuffleByAlbum }, set: { on in
                music.shuffleByAlbum = on
                model?.applyAlbumShuffle()
            }))
            .disabled(!hasMedia)
            .help(hasMedia ? "With Shuffle on, play whole albums in track order" : reason)
        }
    }
}

/// View ▸ Show Lyrics, with the other panels.
struct LyricsViewMenuItem: View {
    let model: PlayerModel?

    var body: some View {
        let audio = model?.isAudioOnly == true
        let hasLyrics = model?.music.hasLyrics == true
        Button(MenuTitles.title(MenuTitles.lyrics, isOn: model?.music.showsLyrics == true)) { model?.toggleLyrics() }
            .disabled(!hasLyrics)
            .help(MenuReasons.when(!hasLyrics, audio ? "This song has no lyrics" : "Open a song first"))
    }
}

/// View ▸ Mini Player, Standard Music Window, with the other window shapes.
struct MusicViewMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        let audio = model?.isAudioOnly == true
        Button("Mini Player") { model?.setMiniPlayerSize() }
            .disabled(!audio)
            .help(MenuReasons.when(!audio, "Open a song first"))
        Button("Standard Music Window") { model?.setStandardMusicSize() }
            .disabled(!audio)
            .help(MenuReasons.when(!audio, "Open a song first"))
    }
}
