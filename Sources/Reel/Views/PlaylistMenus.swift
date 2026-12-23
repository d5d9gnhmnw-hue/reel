import SwiftUI

/// View ▸ Show Playlist (⇧⌘L).
struct PlaylistViewMenuItem: View {
    let model: PlayerModel?
    /// The right-click menu shows no shortcut.
    var keys = true

    var body: some View {
        Button(MenuTitles.title(MenuTitles.playlist, isOn: model?.showsPlaylist == true)) { model?.togglePlaylist() }
            .menuKey(keys, "l", [.command, .shift])
            .disabled(model == nil)
            .help(MenuReasons.when(model == nil, MenuReasons.noVideo))
    }
}

/// Shuffle and Repeat for the Playback menu.
struct PlaylistPlaybackMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        Toggle("Shuffle", isOn: Binding(get: { model?.playlist.isShuffled ?? false }, set: { _ in model?.toggleShuffle() }))
            .disabled(model == nil)
            .help(MenuReasons.when(model == nil, MenuReasons.noVideo))
        Menu("Repeat") {
            ForEach(Playlist.RepeatMode.allCases, id: \.self) { mode in
                Toggle(PlayerModel.repeatLabel(mode), isOn: Binding(get: { model?.playlist.repeatMode == mode }, set: { _ in model?.playlist.repeatMode = mode }))
            }
        }
        .disabled(model == nil)
        .help(MenuReasons.when(model == nil, MenuReasons.noVideo))
        PlaylistToolsMenuItems(model: model)
    }
}

/// Playback ▸ Playlist: Play Next, Add to Queue, Stop After Current, Sort and Clear, under Shuffle and Repeat.
struct PlaylistToolsMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        let noVideo = model?.hasMedia != true
        let queueReason = model?.queueUnavailableReason ?? MenuReasons.noVideo
        let sortReason = model?.sortUnavailableReason ?? MenuReasons.noVideo
        Menu("Playlist") {
            Button("Play Next") { model?.playSelectionNext() }
                .disabled(model?.queueUnavailableReason != nil || model == nil)
                .help(model?.queueUnavailableReason == nil && model != nil ? "" : queueReason)
            Button("Add to Queue") { model?.addSelectionToQueue() }
                .disabled(model?.queueUnavailableReason != nil || model == nil)
                .help(model?.queueUnavailableReason == nil && model != nil ? "" : queueReason)
            Toggle("Stop After Current", isOn: Binding(get: { model?.stopsAfterCurrent ?? false }, set: { _ in model?.toggleStopAfterCurrent() }))
                .disabled(noVideo)
                .help(MenuReasons.when(noVideo, MenuReasons.noVideo))
            Divider()
            Menu("Sort") {
                ForEach(PlaylistSort.allCases) { sort in
                    Button(sort.rawValue) { model?.sortPlaylist(sort) }
                        .disabled(model?.sortUnavailableReason != nil || model == nil)
                }
                Divider()
                Button("Undo Sort") { model?.undoPlaylistSort() }
                    .disabled(model?.canUndoSort != true)
            }
            .disabled(model?.sortUnavailableReason != nil || model == nil)
            .help(model?.sortUnavailableReason == nil && model != nil ? "" : sortReason)
            Button("Clear") { model?.clearPlaylist() }
                .disabled(noVideo || (model?.playlist.count ?? 0) < 2)
                .help(MenuReasons.when(noVideo || (model?.playlist.count ?? 0) < 2, noVideo ? MenuReasons.noVideo : MenuReasons.noPlaylist))
        }
    }
}

/// View ▸ Show Transcript (⌥⌘T).
struct TranscriptViewMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        Button(MenuTitles.title(MenuTitles.transcript, isOn: model?.showsTranscript == true)) { model?.toggleTranscript() }
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(model == nil)
            .help(MenuReasons.when(model == nil, MenuReasons.noVideo))
    }
}

/// Edit ▸ Find: the transcript's search, Find in Transcript (⌘F), Find Next (⌘G), Find Previous (⇧⌘G).
struct TranscriptFindMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        Button("Find in Transcript…") { model?.findInTranscript() }
            .keyboardShortcut("f")
            .disabled(model?.hasMedia != true)
            .help(MenuReasons.when(model?.hasMedia != true, MenuReasons.noVideo))
        Button("Find Next") { model?.seekToNextTranscriptMatch(forward: true) }
            .keyboardShortcut("g")
            .disabled(model?.hasMedia != true || (model?.transcript.matches.isEmpty ?? true))
            .help(MenuReasons.when(model?.hasMedia != true || (model?.transcript.matches.isEmpty ?? true), model?.hasMedia == true ? "Search the transcript first" : MenuReasons.noVideo))
        Button("Find Previous") { model?.seekToNextTranscriptMatch(forward: false) }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(model?.hasMedia != true || (model?.transcript.matches.isEmpty ?? true))
            .help(MenuReasons.when(model?.hasMedia != true || (model?.transcript.matches.isEmpty ?? true), model?.hasMedia == true ? "Search the transcript first" : MenuReasons.noVideo))
    }
}
