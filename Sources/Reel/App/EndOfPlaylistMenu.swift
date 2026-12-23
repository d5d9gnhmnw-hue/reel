import SwiftUI

/// Playback ▸ At End of Playlist ▸ Do Nothing, Sleep the Mac, Quit Reel. The checkmark shows the choice; it is not saved and spends itself once.
struct EndOfPlaylistMenu: View {
    let model: PlayerModel?
    var body: some View {
        let end = EndOfPlaylistAction.shared
        Menu("At End of Playlist") {
            ForEach(EndOfPlaylistAction.Action.allCases, id: \.self) { action in
                Toggle(action.title, isOn: Binding(get: { end.action == action }, set: { if $0 { end.choose(action) } }))
                    .disabled(model?.hasMedia != true)
            }
        }
        .disabled(model?.hasMedia != true && !end.isChosen)
        .help(MenuReasons.when(model?.hasMedia != true && !end.isChosen, MenuReasons.noVideo) + "What Reel does when the last video has played, after a 30-second notice with Cancel. Not remembered after you quit")
    }
}
