import AppKit
import Foundation

extension WindowManager {
    /// Opens what `Reel [options] FILE…` asked for, in this running copy of Reel. Folders are listed off the main thread.
    /// `failed`: the window whose Try Again asks for it once more.
    func openFromCommandLine(_ options: LaunchOptions, in failed: PlayerModel? = nil) {
        Task { @MainActor in
            let languages = Preferences.shared.encodingLanguageHints
            // A folder may take long to list, so only the first look has a time limit.
            if let file = options.inputs.first(where: { !$0.contains("://") }) {
                let answer = DriveQuestions.ask(about: file) { () -> Bool in
                    DriveQuestions.looking(at: URL(filePath: file, directoryHint: .notDirectory))
                    return FileManager.default.fileExists(atPath: file)
                }
                if await answer.later(within: DriveQuestions.limit) == nil {
                    let model = failed ?? windowForOpening()
                    model.open(URL(filePath: file, directoryHint: .notDirectory), word: .pending(answer))
                    _ = model.takeDriveWait()
                    model.failLoad(ResilienceWording.noAnswer, asked: FailedRequest { self.openFromCommandLine(options, in: $0) })
                    return
                }
            }
            let plan = await LaunchPlan.load(options: options, languages: languages)
            PlaylistMetadata.shared.declare(plan.declared)
            performLaunch(plan, into: failed)
        }
    }

    /// The window the plan goes to: the front window when it is empty, otherwise a new one (or a new one always with `--new-window`).
    func performLaunch(_ plan: LaunchPlan, into target: PlayerModel? = nil) {
        let options = plan.options
        if plan.media.isEmpty {
            // Options without a video: an empty window to drop on, or subtitle files for the front window.
            if !plan.subtitles.isEmpty { openSubtitlesOnly(plan.subtitles, into: current); return }
            if !options.enqueue, controllers.isEmpty { newWindow() }
            if let problem = plan.listProblem { current?.flash(symbol: "exclamationmark.triangle", text: problem, duration: 4) }
            return
        }
        if options.enqueue, target == nil, let front = current, front.hasMedia {
            // Added to the end of the playlist of the window in front; nothing starts.
            front.insertIntoPlaylist(plan.media)
            let added = plan.media.count == 1 ? "Added to the playlist" : "Added \(plan.media.count) to the playlist"
            front.flash(symbol: "text.badge.plus", text: added + (plan.leftOut.map { ", " + $0 } ?? ""))
            return
        }
        let model = target ?? (options.newWindow ? newWindow().model : windowForOpening())
        let session = LaunchSession(options)
        model.launchSession = session

        var first = plan.media.first { !(plan.declared[$0]?.isMissing ?? false) } ?? plan.media[0]
        if options.shuffle, plan.media.count > 1 { first = plan.media.randomElement() ?? first }
        let list: Playlist? = plan.media.count > 1 || plan.fromPlaylistFile ? .explicit(plan.media) : nil
        if let list { model.open(first, playlist: list, autoplay: !options.paused) } else { model.openAddress(first, autoplay: !options.paused) }
        if options.repeatAll { model.playlist.repeatMode = .all }
        if options.shuffle { model.playlist.setShuffle(true) }
        if options.loop { model.loopEnabled = true }
        if let percent = options.volume {
            // For this launch only: the saved volume stays where it was.
            let saved = model.preferences.volume
            model.volume = percent / 100
            model.preferences.volume = saved
        }
        if let rate = options.rate {
            model.applyingSeriesRate = true
            model.rate = Float(rate)
            model.applyingSeriesRate = false
        }
        plan.subtitles.forEach { model.loadSubtitleFile($0) }
        if let note = plan.leftOut { model.flash(symbol: "list.bullet", text: "Playlist opened: " + note, duration: 3) }
    }
}

/// What a launch request resolves to once folders are listed: the media to play, the subtitle files to load.
struct LaunchPlan {
    let options: LaunchOptions
    let media: [URL]
    let subtitles: [URL]
    /// Titles and lengths the playlist files among the inputs give.
    var declared: [URL: PlaylistMetadata.Declared] = [:]
    var fromPlaylistFile = false
    /// Why a playlist file among the inputs gave nothing.
    var listProblem: String?
    /// What the playlist files among the inputs named and the window does not have.
    var leftOut: String?

    init(options: LaunchOptions, expanded: [URL]) {
        self.options = options
        media = WindowManager.mediaURLs(in: expanded)
        subtitles = expanded.filter(MediaTypes.isSubtitle).map { $0 } + options.subtitleFiles.map { URL(fileURLWithPath: $0) }
    }

    /// Folders are listed and playlist files read, away from the main thread. What a list names is taken as written, whatever its extension.
    /// `inputs` nil: those of the options.
    static func load(options: LaunchOptions, inputs: [URL]? = nil, languages: [String]) async -> LaunchPlan {
        await Task.detached(priority: .userInitiated) {
            let given = inputs ?? options.inputs.compactMap { url(for: $0) }
            return LaunchPlan(options: options, contents: PlaylistImport.contents(of: given, languages: languages))
        }.value
    }

    init(options: LaunchOptions, contents: PlaylistImport.DropContents) {
        self.options = options
        var media: [URL] = [], subtitles: [URL] = []
        for group in contents.groups {
            if group.fromPlaylistFile { media += group.urls; fromPlaylistFile = true; continue }
            media += WindowManager.mediaURLs(in: group.urls)
            subtitles += group.urls.filter(MediaTypes.isSubtitle)
        }
        self.media = Playlist.unique(media)
        self.subtitles = subtitles + options.subtitleFiles.map { URL(fileURLWithPath: $0) }
        declared = contents.declared
        leftOut = PlaylistImport.leftOut(missing: declared.values.filter(\.isMissing).count, blocked: contents.blocked, skippedLists: contents.skippedLists, truncated: contents.truncated)
        if contents.unreadableLists > 0 { listProblem = "The playlist could not be read" }
        else if contents.blocked > 0 { listProblem = "Nothing in this playlist can be played" }
        else if fromPlaylistFile, self.media.isEmpty { listProblem = "This playlist is empty" }
    }

    static func url(for input: String) -> URL? {
        input.contains("://") ? URL(string: input) : URL(fileURLWithPath: input)
    }
}
