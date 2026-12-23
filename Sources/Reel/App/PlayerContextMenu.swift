import SwiftUI

/// The right-click (and Control-click) menu on the picture: the menu bar's own items (same words, state and reasons), short, without shortcuts.
struct PlayerContextMenuItems: View {
    let model: PlayerModel

    var body: some View {
        // A song has no picture: the picture's own items are not offered.
        let audio = model.isAudioOnly
        PlayPauseMenuItem(model: model)
            .disabled(!model.canPlayPause)
        Divider()
        Menu("Audio Track") { AudioTrackItems(model: model) }
            .disabled(model.audioTracks.isEmpty)
        if !audio || !model.subtitleTracks.isEmpty {
            Menu("Subtitles") {
                SubtitleTrackItems(model: model)
                Divider()
                LoadSubtitleMenuItem(model: model)
                SubtitleSearchMenuItems(model: model)
            }
        }
        Menu("Speed") { SpeedMenuItems(model: model, keys: false) }
            .disabled(!model.hasTimeline)
        if !audio { AspectRatioMenu(model: model) }
        Divider()
        FullScreenMenuItem(model: model, keys: false)
        if !audio { PictureInPictureMenuItem(model: model, keys: false) }
        FloatOnTopMenuItem(manager: WindowManager.shared, keys: false)
        Divider()
        if !audio {
            SaveFrameMenuItem(model: model, keys: false)
            CopyFrameMenuItem(model: model, keys: false)
            Divider()
        }
        PlaylistViewMenuItem(model: model, keys: false)
        StatisticsMenuItem(model: model, keys: false)
        MediaInfoMenuItem(model: model, keys: false)
        ShowInFinderMenuItem(model: model, keys: false)
    }
}

/// An invisible layer over the picture, under the control bar, panels and pills, that carries the menu. It is SwiftUI's own context menu, so
/// right-click and Control-click open it while clicks, window drags and the double-click for full screen go on as before.
struct PlayerContextMenuArea: View {
    let model: PlayerModel

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .contextMenu { PlayerContextMenuItems(model: model) }
    }
}
