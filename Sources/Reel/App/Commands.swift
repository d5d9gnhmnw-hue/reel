import AppKit
import SwiftUI

/// The menu bar. Items act on the front window's player.
struct ReelCommands: Commands {
    let manager: WindowManager
    @Bindable private var recents = RecentFiles.shared

    private var model: PlayerModel? { manager.current }
    private var hasMedia: Bool { model?.hasMedia ?? false }
    /// A file with a timeline (a live source has none).
    private var hasTimeline: Bool { model?.hasTimeline ?? false }
    private func timelineReason(_ off: Bool) -> String { MenuReasons.when(off, model?.isFailed == true ? MenuReasons.failed : hasMedia ? MenuReasons.liveSource : MenuReasons.noVideo) }
    /// Plain-letter shortcuts stay out of the way while a text field has focus.
    private var keysFree: Bool { !(model?.isPresentingSheet ?? false) && !(model?.transcript.searchHasFocus ?? false) }
    /// The playlist has keyboard focus: Up and Down move its selection instead of changing the volume.
    private var listKeysOwned: Bool { (model?.listPanel.listHasFocus ?? false) || (model?.transcript.listHasFocus ?? false) }
    /// A focused button presses itself on Space; a focused slider uses the arrow keys. The matching shortcuts step aside
    /// so one key press never does two things.
    private var spaceOwned: Bool { model?.controlOwnsSpace ?? false }
    private var arrowsOwned: Bool { model?.controlOwnsArrows ?? false }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if let updates = UpdateController.shared { UpdateMenuItem(updates: updates) }
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { SettingsWindow.show() }
                .keyboardShortcut(",")
        }

        CommandGroup(replacing: .newItem) {
            Button("New Window") { manager.newWindow() }
                .keyboardShortcut("n")
            Button("Open…") { manager.showOpenPanel() }
                .keyboardShortcut("o")
            Button("Open URL…") { manager.showOpenURLSheet() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Open Disc…") { manager.showOpenDiscPanel() }
                .help("Opens an Audio CD, Video CD, DVD or Blu-ray, or a folder that holds one")
            Menu("Open Recent") {
                ForEach(recents.existingURLs, id: \.self) { url in
                    Button(url.lastPathComponent) { manager.open([url]) }
                }
                if !recents.existingURLs.isEmpty {
                    Divider()
                    Button("Clear Menu") { recents.clear() }
                }
            }
            Menu("Open Other") {
                Button("From Clipboard") { manager.openFromClipboard() }
                    .help("Opens a file path or a web or RTSP address that is on the clipboard")
                Button("Playlist File…") { manager.showOpenPlaylistPanel() }
                    .help("Opens an M3U, M3U8, PLS or XSPF file")
                Button("Podcast Feed…") { PodcastWindow.show() }
                Button("Browse Network…") { NetworkBrowserWindow.show() }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                if PlexFeature.isShown { PlexWindowMenuItem(title: PlexFeature.name + "…", hasShortcut: false) }
                Button("Capture Device…") { manager.showCaptureSheet() }
                let discs = RecentDiscsMenu.shared.entries
                Menu("Recent Discs") {
                    ForEach(discs) { disc in
                        Button(RecentDiscs.menuText(disc, resume: disc.lastTitleURL.flatMap { (model?.preferences ?? Preferences.shared).savedPosition(for: $0) })) { manager.open([disc.url]) }
                    }
                }
                .disabled(discs.isEmpty)
                .help(MenuReasons.when(discs.isEmpty, "No disc has been opened yet"))
            }
        }

        // "Close" is the system's own item of this group: it stays at the top of the second part of the menu.
        CommandGroup(after: .saveItem) {
            SaveFrameMenuItem(model: model, keys: true)
            Button("Save Playlist As…") { manager.showSavePlaylistPanel() }
                .disabled(model?.playlist.items.isEmpty ?? true)
                .help(MenuReasons.when(model?.playlist.items.isEmpty ?? true, hasMedia ? MenuReasons.noPlaylist : MenuReasons.noVideo))
            Divider()
            ExportFileMenuItems(model: model)
            Divider()
            ShowInFinderMenuItem(model: model, keys: true)
            MediaInfoMenuItem(model: model, keys: true)
            EditDetailsMenuItem(model: model)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            CopyFrameMenuItem(model: model, keys: true)
            Menu("Find") {
                TranscriptFindMenuItems(model: model)
            }
        }

        CommandMenu("Playback") {
            Group {
                PlayPauseMenuItem(model: model)
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(!(model?.canPlayPause ?? false) || !keysFree || spaceOwned)
                Button(MenuTitles.skipBack(Preferences.shared.skipInterval)) { model?.skipBackward() }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(!hasTimeline || !keysFree || arrowsOwned)
                    .help(timelineReason(!hasTimeline))
                Button(MenuTitles.skipForward(Preferences.shared.skipInterval)) { model?.skipForward() }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(!hasTimeline || !keysFree || arrowsOwned)
                    .help(timelineReason(!hasTimeline))
                Button("Skip Back 1 Minute") { model?.seek(by: -60) }
                    .keyboardShortcut(.leftArrow, modifiers: [.option])
                    .disabled(!hasTimeline)
                    .help(timelineReason(!hasTimeline))
                Button("Skip Forward 1 Minute") { model?.seek(by: 60) }
                    .keyboardShortcut(.rightArrow, modifiers: [.option])
                    .disabled(!hasTimeline)
                    .help(timelineReason(!hasTimeline))
                Button("Previous Frame") { model?.stepFrame(forward: false) }
                    .keyboardShortcut(",", modifiers: [])
                    .disabled(!(model?.canStepFrames ?? false) || !keysFree)
                    .help(MenuReasons.when(!(model?.canStepFrames ?? false), model?.isFailed == true ? MenuReasons.failed : hasMedia ? MenuReasons.noFrameStep : MenuReasons.noVideo))
                Button("Next Frame") { model?.stepFrame(forward: true) }
                    .keyboardShortcut(".", modifiers: [])
                    .disabled(!(model?.canStepFrames ?? false) || !keysFree)
                    .help(MenuReasons.when(!(model?.canStepFrames ?? false), model?.isFailed == true ? MenuReasons.failed : hasMedia ? MenuReasons.noFrameStep : MenuReasons.noVideo))
                Button("Go to Time…") { model?.showsGoToTime = true }
                    .keyboardShortcut("j", modifiers: [.command])
                    .disabled(!hasTimeline || !keysFree)
                    .help(timelineReason(!hasTimeline))
                FollowMenuItems(model: model, keysFree: keysFree)
            }
            Divider()
            Group {
                ChaptersMenu(model: model)
                Button("Skip Intro, Recap or Credits") { model?.skipMarkerFromMenu() }
                    .keyboardShortcut("k", modifiers: [])
                    .disabled(model?.skipOffer == nil || !keysFree)
                    .help(MenuReasons.when(model?.skipOffer == nil, hasMedia ? MenuReasons.noSkipMarker : MenuReasons.noVideo))
                BookmarksMenu(model: model, keysFree: keysFree)
            }
            Divider()
            Group {
                Menu("Speed") { SpeedMenuItems(model: model, keys: true) }
                    .disabled(!hasTimeline || !keysFree)
                    .help(timelineReason(!hasTimeline))
                Toggle("Loop", isOn: Binding(get: { model?.loopEnabled ?? false }, set: { _ in model?.toggleLoop() }))
                    .keyboardShortcut("l", modifiers: [.command])
                    .disabled(!hasTimeline)
                    .help(timelineReason(!hasTimeline))
                Menu("A–B Loop") {
                    Button("Set Loop Start (A)") { model?.setLoopStart() }
                        .keyboardShortcut("[", modifiers: [.command])
                        .disabled(!hasTimeline)
                    Button("Set Loop End (B)") { model?.setLoopEnd() }
                        .keyboardShortcut("]", modifiers: [.command])
                        .disabled(!hasTimeline)
                    Button("Clear A–B Loop") { model?.clearLoop() }
                        .keyboardShortcut("\\", modifiers: [.command])
                        .disabled(model?.abLoop.isEmpty ?? true)
                        .help(MenuReasons.when(model?.abLoop.isEmpty ?? true, hasMedia ? MenuReasons.noLoop : MenuReasons.noVideo))
                }
                .disabled(!hasTimeline)
                .help(timelineReason(!hasTimeline))
                SleepTimerMenu(model: model)
            }
            Divider()
            Group {
                Button("Previous in Playlist") { model?.openPrevious() }
                    .keyboardShortcut(.leftArrow, modifiers: [.command])
                    .disabled(!(model?.canOpenPrevious ?? false))
                    .help(MenuReasons.when(!(model?.canOpenPrevious ?? false), hasMedia ? MenuReasons.noPlaylist : MenuReasons.noVideo))
                Button("Next in Playlist") { model?.openNext() }
                    .keyboardShortcut(.rightArrow, modifiers: [.command])
                    .disabled(!(model?.canOpenNext ?? false))
                    .help(MenuReasons.when(!(model?.canOpenNext ?? false), hasMedia ? MenuReasons.noPlaylist : MenuReasons.noVideo))
                PlaylistPlaybackMenuItems(model: model)
            }
            Divider()
            RecordingMenu(model: model, keysFree: keysFree)
            Divider()
            DiscMenu(model: model)
            Divider()
            AirPlayMenuItems(model: model)
            StreamMenuItems(model: model, keysFree: keysFree)
        }

        CommandMenu("Video") {
            VideoMenuItems(model: model, keysFree: keysFree)
        }

        CommandMenu("Audio") {
            Group {
                Button("Volume Up") { model?.adjustVolume(by: 0.05) }
                    .keyboardShortcut(.upArrow, modifiers: [])
                    .disabled(!hasMedia || !keysFree || listKeysOwned || arrowsOwned || model?.passingThrough == true)
                    .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo) + MenuReasons.when(model?.passingThrough == true, PlayerModel.passThroughReason))
                Button("Volume Down") { model?.adjustVolume(by: -0.05) }
                    .keyboardShortcut(.downArrow, modifiers: [])
                    .disabled(!hasMedia || !keysFree || listKeysOwned || arrowsOwned || model?.passingThrough == true)
                    .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo) + MenuReasons.when(model?.passingThrough == true, PlayerModel.passThroughReason))
                Toggle("Mute", isOn: Binding(get: { model?.isMuted ?? false }, set: { _ in if !MenuTitles.isHeldKey { model?.toggleMute() } }))
                    .keyboardShortcut("m", modifiers: [])
                    .disabled(!hasMedia || !keysFree)
                    .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo))
            }
            Divider()
            if let model, !model.audioTracks.isEmpty {
                AudioTrackItems(model: model)
            }
            Button("Next Audio Track") { model?.cycleAudio() }
                .keyboardShortcut("a", modifiers: [])
                .disabled((model?.audioTracks.count ?? 0) < 2 || !keysFree)
                .help(MenuReasons.when((model?.audioTracks.count ?? 0) < 2, hasMedia ? MenuReasons.oneAudioTrack : MenuReasons.noVideo))
            AudioTimingMenuItems(model: model, keysFree: keysFree)
            AudioEnhancementMenuItems(model: model, keysFree: keysFree)
            AudioStageMenuItems(model: model, keysFree: keysFree)
            MusicPlaybackMenuItems(model: model)
        }

        // The tracks first, then the files to load, the delay, the tools and last how text is read.
        CommandMenu("Subtitles") {
            SubtitleTrackItems(model: model)
            Divider()
            Button("Next Subtitle Track") { model?.cycleSubtitles() }
                .keyboardShortcut("s", modifiers: [])
                .disabled((model?.subtitleTracks.isEmpty ?? true) || !keysFree)
                .help(MenuReasons.when(model?.subtitleTracks.isEmpty ?? true, hasMedia ? MenuReasons.noSubtitleTracks : MenuReasons.noVideo))
            SecondSubtitleMenu(model: model)
            Divider()
            LoadSubtitleMenuItem(model: model)
                .keyboardShortcut("l", modifiers: [.command, .option])
            SubtitleSearchMenuItems(model: model)
            SubtitleTimingMenuItems(model: model, keysFree: keysFree)
            SubtitleSizeMenuItems(model: model, keysFree: keysFree)
            GeneratedSubtitlesMenuItems(model: model)
            TranslatedSubtitlesMenuItems(model: model)
            SyncSubtitlesMenuItems(model: model)
            CaptionExportMenuItems(model: model)
            TextEncodingMenu(model: model)
        }

        if PlexFeature.isShown { CommandMenu(PlexFeature.shortName) { PlexMenuItems() } }

        // Reel's own windows, where Mac apps list theirs: before Bring All to Front.
        CommandGroup(after: .windowSize) {
            LibraryMenuItem()
            if PlexFeature.isShown { PlexWindowMenuItem() }
            ConversionsMenuItem()
        }

        // The system's own item can only say that there is no help book.
        CommandGroup(replacing: .help) {
            Button("Reel Help") { ReelHelpWindow.show() }
                .keyboardShortcut("?", modifiers: [.command])
            Button("What's New in Reel") { WhatsNewWindow.show() }
            Button("Acknowledgments") { AcknowledgmentsWindow.show() }
            Button("Keyboard Shortcuts") { KeyboardShortcutsWindow.show() }
                .keyboardShortcut("/", modifiers: [.command])
            Divider()
            Button("HDR Test Pattern") { HDRPatternWindow.show() }
            HelpToolsMenuItems(model: model)
        }

        // Enter Full Screen is the last item, as in every Mac app.
        CommandGroup(after: .sidebar) {
            Group {
                PlaylistViewMenuItem(model: model)
                TranscriptViewMenuItems(model: model)
                LyricsViewMenuItem(model: model)
                StatisticsMenuItem(model: model, keys: true)
            }
            Divider()
            Group {
                WindowSizeMenuItems(model: model)
                FramingViewMenuItems(model: model)
            }
            Divider()
            Group {
                FloatOnTopMenuItem(manager: manager, keys: true)
                // Named apart from the music window preset below ("Mini Player" in MusicViewMenuItems), which the shortcut editor already knows by that name.
                Toggle("Mini Video Player", isOn: Binding(get: { model?.isMiniPlayer == true }, set: { _ in if !MenuTitles.isHeldKey { model?.windowController?.toggleMiniPlayer() } }))
                    .keyboardShortcut("m", modifiers: [.command, .control])
                    .disabled(!(model?.windowController?.canToggleMini ?? false))
                    .help(MenuReasons.when(!(model?.windowController?.canToggleMini ?? false), hasMedia ? (model?.isAudioOnly == true ? MenuReasons.noMiniVideoMusic : MenuReasons.noPicture) : MenuReasons.noVideo))
                MusicViewMenuItems(model: model)
                PictureInPictureMenuItem(model: model, keys: true)
            }
            Divider()
            if PlexFeature.isShown { PlexSidebarMenuItem() }
            FullScreenMenuItem(model: model, keys: true)
                .disabled((model == nil && PlexHouse.inFront == nil) || !keysFree)
        }
    }
}

// MARK: - Items the menu bar and the right-click menu on the picture both use
//
// `keys` is true in the menu bar only: the menu bar shows and answers to shortcuts, the right-click menu shows none (as Mac context menus do),
// and a shortcut the owner changed applies to the menu bar alone.

extension View {
    /// The shortcut, in the menu bar only.
    func menuKey(_ keys: Bool, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command) -> some View {
        keyboardShortcut(keys ? KeyboardShortcut(key, modifiers: modifiers) : nil)
    }
}

struct PlayPauseMenuItem: View {
    let model: PlayerModel?

    var body: some View {
        Button(MenuTitles.title(MenuTitles.playPause, isOn: model?.playIsWanted == true)) { if !MenuTitles.isHeldKey { model?.togglePlayPause() } }
            .help(MenuReasons.when(!(model?.canPlayPause ?? false), MenuReasons.noVideo))
    }
}

struct AudioTrackItems: View {
    let model: PlayerModel

    var body: some View {
        ForEach(model.audioTracks) { track in
            Button(action: { model.selectAudioTrack(track.id) }) {
                if model.selectedAudioTrackID == track.id { Label(track.title, systemImage: "checkmark") } else { Text(track.title) }
            }
        }
    }
}

/// Off, every subtitle track, and why the one shown by itself is shown.
struct SubtitleTrackItems: View {
    let model: PlayerModel?

    var body: some View {
        let hasMedia = model?.hasMedia ?? false
        Button(action: { model?.selectSubtitleTrack(nil) }) {
            if model?.selectedSubtitleTrackID == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
        }
        .disabled(!hasMedia)
        .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo))
        if let model {
            ForEach(model.subtitleTracks) { track in
                Button(action: { model.selectSubtitleTrack(track.id) }) {
                    if model.selectedSubtitleTrackID == track.id { Label(track.title, systemImage: "checkmark") } else { Text(track.title) }
                }
                .disabled(track.disabledReason != nil)
                .help(track.disabledReason ?? "")
            }
        }
        if let why = model?.subtitleWhyLine { Text(why) }
        if model?.folderRefusal != nil { Text(PlayerModel.folderIsClosedMenuLine) }
    }
}

struct LoadSubtitleMenuItem: View {
    let model: PlayerModel?

    var body: some View {
        let hasMedia = model?.hasMedia ?? false
        let failed = model?.isFailed ?? false
        Button("Load Subtitle File…") { WindowManager.shared.showSubtitlePanel(for: model) }
            .disabled(!hasMedia || failed)
            .help(MenuReasons.when(failed, MenuReasons.failed) + MenuReasons.when(!hasMedia, MenuReasons.noVideo))
    }
}

/// Faster, Slower, Normal Speed and the steps.
struct SpeedMenuItems: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        Button("Faster") { model?.increaseRate() }.menuKey(keys, "]", [])
        Button("Slower") { model?.decreaseRate() }.menuKey(keys, "[", [])
        Button("Normal Speed") { model?.resetRate() }.menuKey(keys, "\\", [])
        Divider()
        ForEach(PlayerModel.rateSteps, id: \.self) { rate in
            Button(action: { model?.rate = rate }) {
                if model?.rate == rate { Label(PlayerModel.rateLabel(rate), systemImage: "checkmark") } else { Text(PlayerModel.rateLabel(rate)) }
            }
        }
    }
}

/// Playback ▸ Chapters: Previous and Next, then the chapter list.
struct ChaptersMenu: View {
    let model: PlayerModel?

    var body: some View {
        let none = model?.chapters.isEmpty ?? true
        let reason = MenuReasons.when(none, model?.hasMedia == true ? MenuReasons.noChapters : MenuReasons.noVideo)
        Menu("Chapters") {
            Button("Previous Chapter") { model?.previousChapter() }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
                .disabled(none)
                .help(reason)
            Button("Next Chapter") { model?.nextChapter() }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
                .disabled(none || model?.isInLastChapter == true)
                .help(model?.isInLastChapter == true ? MenuReasons.lastChapter : reason)
            if let model, !model.chapters.isEmpty {
                Divider()
                ForEach(Array(model.chapters.enumerated()), id: \.offset) { index, chapter in
                    Button(action: { model.jumpToChapter(index) }) {
                        if model.currentChapterIndex == index {
                            Label(chapter.displayTitle(index: index), systemImage: "checkmark")
                        } else {
                            Text(chapter.displayTitle(index: index))
                        }
                    }
                }
            }
        }
        .disabled(none)
        .help(reason)
    }
}

struct WindowSizeMenuItems: View {
    let model: PlayerModel?

    private var usable: Bool { model?.canUseSizeCommands ?? false }
    private var reason: String {
        MenuReasons.when(!usable, model?.isMiniPlayer == true ? MenuReasons.miniPlayerSize : model?.hasMedia == true ? MenuReasons.noPicture : MenuReasons.noVideo)
    }

    var body: some View {
        // ⌘1 is Playback Statistics; Half Size took ⇧⌘2 (Double Size is ⌘2).
        Button("Half Size") { model?.windowController?.setScale(0.5) }
            .keyboardShortcut("2", modifiers: [.command, .shift])
            .disabled(!usable)
            .help(reason)
        Button("Actual Size") { model?.windowController?.setScale(1) }
            .keyboardShortcut("0")
            .disabled(!usable)
            .help(reason)
        Button("Double Size") { model?.windowController?.setScale(2) }
            .keyboardShortcut("2")
            .disabled(!usable)
            .help(reason)
        Button("Fit to Screen") { model?.windowController?.fitToScreen() }
            .keyboardShortcut("3")
            .disabled(!usable)
            .help(reason)
    }
}

struct StatisticsMenuItem: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        Button(MenuTitles.title(MenuTitles.statistics, isOn: PlexHouse.inFront?.showsStatistics ?? (model?.showsStatistics == true))) {
            if let own = NSApp.keyWindow as? any ShowsOwnStatistics { own.showsStatistics.toggle() } else { model?.toggleStatistics() }
        }
            .menuKey(keys, "1")
            .disabled(model == nil && PlexHouse.inFront == nil)
            .help(MenuReasons.when(model == nil && PlexHouse.inFront == nil, MenuReasons.noVideo))
    }
}

/// Plain F in the menu; ⌃⌘F and the Globe key with F work too (PlayerWindowController).
struct FullScreenMenuItem: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        let own = keys ? PlexHouse.inFront : nil
        Button(MenuTitles.title(MenuTitles.fullScreen, isOn: own?.facts.isFullScreen ?? (model?.isFullScreen == true))) {
            if MenuTitles.isHeldKey { return }
            if let own { own.toggleFullScreen(nil) } else { model?.windowController?.toggleFullScreen() }
        }
            .menuKey(keys, "f", [])
            .help(MenuReasons.when(model == nil && own == nil, MenuReasons.noVideo))
    }
}

struct FloatOnTopMenuItem: View {
    let manager: WindowManager
    let keys: Bool

    var body: some View {
        Toggle("Float on Top", isOn: Binding(get: { Preferences.shared.floatOnTop }, set: { value in
            Preferences.shared.floatOnTop = value
            manager.controllers.forEach { $0.applyFloatOnTop() }
        }))
        .menuKey(keys, "t", [.command, .control])
    }
}

struct PictureInPictureMenuItem: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        let usable = model?.canPictureInPicture ?? false
        Button("Picture in Picture") { model?.windowController?.pictureInPicture.toggle() }
            .menuKey(keys, "p", [.command, .control])
            .disabled(!usable)
            .help(MenuReasons.when(!usable, model?.hasMedia == true ? (model?.isAudioOnly == true ? MenuReasons.noPictureInPictureMusic : model?.isLive == true ? MenuReasons.noPictureInPictureLive : MenuReasons.noPictureInPicture) : MenuReasons.noVideo))
    }
}

struct SaveFrameMenuItem: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        let usable = model?.canExportFrame ?? false
        Button("Save Current Frame As…") { model?.saveCurrentFrame() }
            .menuKey(keys, "s")
            .disabled(!usable)
            .help(MenuReasons.when(!usable, MenuReasons.noVideo))
    }
}

struct CopyFrameMenuItem: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        let usable = model?.canExportFrame ?? false
        Button("Copy Current Frame") { model?.copyCurrentFrame() }
            .menuKey(keys, "c", [.command, .option])
            .disabled(!usable)
            .help(MenuReasons.when(!usable, MenuReasons.noVideo))
    }
}

struct ShowInFinderMenuItem: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        let local = model?.url?.isFileURL == true
        Button("Show in Finder") {
            if let url = model?.url, url.isFileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .menuKey(keys, "r", [.command, .shift])
        .disabled(!local)
        .help(MenuReasons.when(!local, model?.hasMedia == true ? MenuReasons.noLocalFile : MenuReasons.noVideo))
    }
}

struct MediaInfoMenuItem: View {
    let model: PlayerModel?
    let keys: Bool

    var body: some View {
        let usable = model?.hasTimeline ?? false
        Button("Media Info") { model?.showsMediaInfo.toggle() }
            .menuKey(keys, "i")
            .disabled(!usable)
            .help(MenuReasons.when(!usable, model?.hasMedia == true ? MenuReasons.liveSource : MenuReasons.noVideo))
    }
}

/// Playback ▸ Bookmarks: every bookmark command in one place. Add, Add with Name, Next, Previous and Remove first (with their keys), then the
/// list in time order ("0:42:10 - Name"; choosing one jumps there), then Export and Remove All. No checkmarks (a bookmark is not a state),
/// no pictures (the system draws menu pictures at icon size, too small to show a frame).
struct BookmarksMenu: View {
    let model: PlayerModel?
    let keysFree: Bool

    private var hasMedia: Bool { model?.hasTimeline ?? false }
    private var noBookmarks: Bool { model?.bookmarks.isEmpty ?? true }

    var body: some View {
        Menu("Bookmarks") {
            Button("Add Bookmark") { model?.addBookmark() }
                .keyboardShortcut("d", modifiers: [.command])
                .disabled(!hasMedia || !keysFree || !(model?.canBookmark ?? false))
                .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo))
            Button("Add Bookmark with Name…") { model?.askForBookmarkName() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!hasMedia || !keysFree || !(model?.canBookmark ?? false))
                .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo))
            Divider()
            Button("Next Bookmark") { model?.nextBookmark() }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!hasMedia || !keysFree || noBookmarks)
                .help(MenuReasons.when(!hasMedia || noBookmarks, hasMedia ? MenuReasons.noBookmarks : MenuReasons.noVideo))
            Button("Previous Bookmark") { model?.previousBookmark() }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!hasMedia || !keysFree || noBookmarks)
                .help(MenuReasons.when(!hasMedia || noBookmarks, hasMedia ? MenuReasons.noBookmarks : MenuReasons.noVideo))
            Button("Remove Bookmark") { model?.removeBookmarkAtPlayhead() }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(!hasMedia || !keysFree || model?.bookmarkAtPlayhead == nil)
                .help(MenuReasons.when(!hasMedia || model?.bookmarkAtPlayhead == nil, hasMedia ? MenuReasons.noBookmarkHere : MenuReasons.noVideo))
            if let model, !model.bookmarks.isEmpty {
                Divider()
                ForEach(model.bookmarks) { item in
                    Button(item.title) { model.jumpToBookmark(item) }
                }
            }
            Divider()
            Button("Export Bookmarks…") { model?.exportBookmarks() }
                .disabled(noBookmarks)
                .help(MenuReasons.when(noBookmarks, hasMedia ? MenuReasons.noBookmarks : MenuReasons.noVideo))
            Button("Remove All Bookmarks…") { model?.confirmRemoveAllBookmarks() }
                .disabled(noBookmarks || !keysFree)
                .help(MenuReasons.when(noBookmarks, hasMedia ? MenuReasons.noBookmarks : MenuReasons.noVideo))
        }
        .disabled(!hasMedia)
        .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo))
    }
}
