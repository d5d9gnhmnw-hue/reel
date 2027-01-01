import AppKit
import Foundation

/// The titles of menu items whose wording changes with the state (Play / Pause, Show / Hide …), kept in one place so the menu bar and the
/// Keyboard Shortcuts window (which lists every shortcut by a name that never flips) cannot drift apart.
enum MenuTitles {
    /// The key that chose the command is still held and sends itself again: what switches between two states does so once a press.
    @MainActor static var isHeldKey: Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }   // (isARepeat raises an exception for other events)
        return event.isARepeat
    }

    /// Pairs of titles that are one command in two states: (shown while it is off, shown while it is on), and the name the shortcut list uses.
    struct Flip {
        let off: String
        let on: String
        let stable: String
    }

    static let playPause = Flip(off: "Play", on: "Pause", stable: "Play or Pause")
    static let playlist = Flip(off: "Show Playlist", on: "Hide Playlist", stable: "Show or Hide Playlist")
    static let lyrics = Flip(off: "Show Lyrics", on: "Hide Lyrics", stable: "Show or Hide Lyrics")
    static let transcript = Flip(off: "Show Transcript", on: "Hide Transcript", stable: "Show or Hide Transcript")
    static let statistics = Flip(off: "Show Playback Statistics", on: "Hide Playback Statistics", stable: "Show or Hide Playback Statistics")
    static let fullScreen = Flip(off: "Enter Full Screen", on: "Exit Full Screen", stable: "Enter or Exit Full Screen")

    static let record = Flip(off: "Start Recording", on: "Stop Recording", stable: "Start or Stop Recording")

    /// (Not among `flips`: it is in the menu bar only while `PlexFeature.isShown`.)
    static let sidebar = Flip(off: "Show Sidebar", on: "Hide Sidebar", stable: "Show or Hide Sidebar")

    static let flips: [Flip] = [playPause, playlist, transcript, lyrics, statistics, fullScreen, record]

    static func title(_ flip: Flip, isOn: Bool) -> String { isOn ? flip.on : flip.off }

    /// Skip Back / Forward carry the interval from Settings ("Skip Back 10 s"); the shortcut list names the action only.
    static func skipBack(_ seconds: Double) -> String { "Skip Back \(Int(seconds)) s" }
    static func skipForward(_ seconds: Double) -> String { "Skip Forward \(Int(seconds)) s" }

    /// The same for an item of the menu `menu`. Nothing flips in the menu of the server: its "Play" does not pause.
    static func stableName(of title: String, in menu: String) -> String { menu == PlexFeature.shortName ? title : stableName(of: title) }

    /// The name a shortcut list gives a menu item: a flipping pair becomes its stable name, a skip interval is dropped.
    static func stableName(of title: String) -> String {
        if let flip = (flips + [sidebar]).first(where: { $0.off == title || $0.on == title }) { return flip.stable }
        for prefix in ["Skip Back", "Skip Forward"] where title.hasPrefix(prefix + " ") && title.hasSuffix(" s") {
            let middle = title.dropFirst(prefix.count + 1).dropLast(2)
            if !middle.isEmpty, middle.allSatisfy(\.isNumber) { return prefix }
        }
        // "Delay for Bluetooth Speaker: +0.15 s" names the output device and the value; the shortcut belongs to the submenu, whatever it shows now.
        if title.hasPrefix("Delay for "), title.range(of: #": [-+]?\d"#, options: .regularExpression) != nil { return "Delay for This Output" }
        return title
    }
}

/// The short reasons a menu item is off. Shown as the item's tooltip (an item cannot be clicked while it is off, but its tooltip still
/// appears); the Subtitles and Audio items that already carry a line of text keep it.
enum MenuReasons {
    static let noVideo = "Open a video first"
    static let failed = "This video could not be opened"
    static let lastChapter = "This is the last chapter"
    static let noChapters = "This video has no chapters"
    static let noBookmarks = "This video has no bookmarks yet"
    static let noBookmarkHere = "No bookmark at this point in the video"
    static let noSkipMarker = "No intro, recap or credits here"
    static let noPlaylist = "Open several files, or a file with others beside it, to use the playlist"
    static let noLoop = "No A–B loop is set"
    static let noFrameStep = "Frame stepping is not available for this video"
    static let noTranscript = "Nothing to search yet"
    static let noPicture = "This video has no picture to resize"
    static let noPictureInPicture = "Picture in Picture is not available for this video"
    static let noPictureInPictureLive = "Picture in Picture is not available for a camera, capture device or screen"
    static let miniPlayerSize = "The Mini Video Player is resized by dragging its edge"
    static let noPictureInPictureMusic = "Picture in Picture needs a picture; music has none"
    static let noMiniVideoMusic = "A song has the Mini Player below"
    static let noLocalFile = "Only a file on this Mac can be shown in Finder"
    static let noSubtitleTracks = "This video has no subtitle tracks"
    static let oneAudioTrack = "This video has only one audio track"
    static let busy = "Finish what is open first"
    static let noPlexWindow = "Open the \(PlexFeature.name) window first"
    /// Recording, converting, clipping and copying: a server's owner can forbid downloads, and each of them would open the film a second time.
    static let fromPlex = "Not available for a video from your server"

    /// `reason` while `isOff`, otherwise empty (an empty tooltip shows nothing).
    static func when(_ isOff: Bool, _ reason: String) -> String { isOff ? reason : "" }
}

/// SwiftUI shows `.help` as a tooltip for the commands in a menu's first level but not for the ones inside a submenu (Bookmarks, A–B Loop, Speed,
/// Sleep Timer…): their menu items have no tooltip at all. Just before a menu is shown, a disabled command in a submenu gets its reason here.
@MainActor
enum MenuToolTips {
    private static var installed = false

    /// The reason a disabled command inside a submenu is off, nil when it is not one of the known cases.
    static func reason(for title: String, inMenus path: [String], model: PlayerModel?) -> String? {
        if let airPlay = AirPlayMenuReasons.reason(for: title, model: model) { return airPlay }
        if let own = ownReason(for: title, model: model) { return own }
        guard let model, model.hasMedia else { return MenuReasons.noVideo }
        if model.isFailed { return MenuReasons.failed }
        if path.contains("Bookmarks") {
            switch title {
            case "Next Bookmark", "Previous Bookmark", "Export Bookmarks…", "Remove All Bookmarks…": return model.bookmarks.isEmpty ? MenuReasons.noBookmarks : MenuReasons.busy
            case "Remove Bookmark": return model.bookmarkAtPlayhead == nil ? MenuReasons.noBookmarkHere : MenuReasons.busy
            default: return model.bookmarksUnavailableReason ?? MenuReasons.busy
            }
        }
        if path.contains("Projection") { return model.projectionDisabledReason(for: title) ?? MenuReasons.busy }
        if title == "Clear A–B Loop" { return model.abLoop.isEmpty ? MenuReasons.noLoop : MenuReasons.busy }
        if model.isPresentingSheet || model.transcript.searchHasFocus { return MenuReasons.busy }
        return nil
    }

    /// Commands in a submenu that are off for a reason of their own (recording, the playlist, chapters, the transcript search, exporting).
    private static func ownReason(for title: String, model: PlayerModel?) -> String? {
        switch title {
        case "Stop Background Recordings": return BackgroundRecordings.shared.isActive ? MenuReasons.busy : noBackgroundRecording
        case "Show Last Recording": return RecordingRegistry.shared.lastRecording == nil ? nothingRecorded : MenuReasons.busy
        default: break
        }
        guard let model, model.hasMedia else { return nil }
        switch title {
        case "Start Recording": return RecordingRegistry.shared.unavailableReason(for: model) ?? MenuReasons.busy
        case "Keep the Last 30 Seconds of This Stream": return model.fromSourceReason ?? (model.url?.isFileURL == false ? MenuReasons.busy : notAStream)
        case "Record from 30 Seconds Ago": return keepFirst
        case "Previous Chapter": return model.chapters.isEmpty ? MenuReasons.noChapters : MenuReasons.busy
        case "Next Chapter": return model.chapters.isEmpty ? MenuReasons.noChapters : model.isInLastChapter ? MenuReasons.lastChapter : MenuReasons.busy
        case "Play Next", "Add to Queue": return model.queueUnavailableReason ?? MenuReasons.busy
        case "Clear": return model.playlist.count < 2 ? MenuReasons.noPlaylist : MenuReasons.busy
        case "Find Next", "Find Previous": return model.transcript.matches.isEmpty ? searchFirst : MenuReasons.busy
        case "Export Clip…": return model.fromSourceReason
        case "Extract Audio…": return model.fromSourceReason ?? (model.audioTracks.isEmpty ? noSound : MenuReasons.busy)
        case "Animated GIF…": return model.gifExportReason ?? MenuReasons.busy
        case "Convert Playlist…": return model.playlist.items.filter(\.isFileURL).count < 2 ? shortPlaylist : MenuReasons.busy
        default: return nil
        }
    }

    private static let noBackgroundRecording = "No network stream is being recorded in the background"
    private static let nothingRecorded = "Nothing has been recorded yet"
    private static let notAStream = "Only a network stream can be kept this way"
    private static let keepFirst = "Choose Keep the Last 30 Seconds of This Stream first"
    private static let searchFirst = "Search the transcript first"
    private static let noSound = "This video has no sound"
    private static let shortPlaylist = "The playlist needs two or more files on this Mac"

    private static let known: Set<String> = AirPlayMenuReasons.known.union([MenuReasons.noVideo, MenuReasons.noBookmarks, MenuReasons.noBookmarkHere, MenuReasons.noLoop, MenuReasons.busy,
                                             "Bookmarks need a file on this Mac or a web address", "Getting ready…", noBackgroundRecording, nothingRecorded, notAStream, keepFirst,
                                             searchFirst, noSound, shortPlaylist, MenuReasons.noChapters, MenuReasons.noPlaylist, MenuReasons.fromPlex])

    /// Walks the submenus of `menu`: a disabled command gets its reason, one that is enabled again loses a reason this file set.
    static func apply(to menu: NSMenu?, model: PlayerModel?) {
        guard let menu else { return }
        func walk(_ menu: NSMenu, path: [String]) {
            for item in menu.items where !item.isSeparatorItem {
                if let sub = item.submenu { walk(sub, path: path + [item.title]); continue }
                guard path.count >= 2 else { continue }     // the first level of each menu is SwiftUI's own
                if item.isEnabled {
                    if let tip = item.toolTip, known.contains(tip) { item.toolTip = nil }
                } else if item.toolTip?.isEmpty ?? true || known.contains(item.toolTip ?? "") {
                    // A reason this file set earlier is replaced by the one that is true now (the item may be off for another reason by now,
                    // or the file may be gone); help text of the item's own is never touched.
                    let now = reason(for: item.title, inMenus: path, model: model)
                    if item.toolTip != now { item.toolTip = now }
                }
            }
        }
        for top in menu.items { if let sub = top.submenu { walk(sub, path: [top.title]) } }
    }

    /// Fills the reasons in just before any menu of the menu bar opens.
    static func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                NSApp.mainMenu?.update()
                apply(to: NSApp.mainMenu, model: WindowManager.shared.current)
            }
        }
    }
}
