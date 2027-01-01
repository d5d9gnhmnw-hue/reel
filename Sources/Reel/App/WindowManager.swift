import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// Creates player windows and keeps track of the one in front for the menus.
@MainActor
@Observable
final class WindowManager {
    static let shared = WindowManager()

    private(set) var controllers: [PlayerWindowController] = []
    var current: PlayerModel?
    private var didRestorePlaylist = false

    /// Opens what the Finder, the open panel or a drop handed over. Subtitle
    /// files go to the front window; several media files become one playlist.
    /// What the files are is asked in the background: a drive that is awake answers at once, for another one a window shows the usual opening state.
    /// `failed`: the window whose Try Again asks for them once more; they open there.
    func open(_ urls: [URL], in failed: PlayerModel? = nil) {
        let urls = urls.map(\.ownAddress)
        guard let file = urls.first(where: \.isFileURL) else { carryOut(urls, OpenLook.of(urls), in: failed); return }
        let answer = DriveQuestions.ask(about: file.path) { OpenLook.of(urls) }
        if let look = answer.now() { carryOut(urls, look, in: failed); return }
        // Subtitles alone show nothing: the video they belong to is not known yet.
        guard let shown = urls.first(where: { !MediaTypes.isSubtitle($0) }) else { openSubtitlesOnly(urls, into: current); return }
        whenAnswered(answer, showing: shown, in: failed ?? windowForOpening(), again: { self.open(urls, in: $0) }) { self.carryOut(urls, $0, in: $1) }
    }

    /// `reserved`: the window that has shown the opening since the files were handed over.
    private func carryOut(_ urls: [URL], _ look: OpenLook, in reserved: PlayerModel? = nil) {
        var reserved = reserved
        func window() -> PlayerModel { defer { reserved = nil }; return reserved ?? windowForOpening() }
        /// For a list, which is read first and shows nothing until then.
        func emptyWindow() -> PlayerModel { reserved?.close(); return window() }
        defer { reserved?.close() }   // nothing opened in it
        // Playlist files (M3U, PLS, XSPF) open as lists; a stream description with the same extension (HLS) is told apart by its content and plays as a stream.
        let lists = look.lists
        // A whole album folder chosen, its list with it: the songs the list names play from the list, not a second time beside it.
        // Only when everything chosen sits in the list's folder; a film from elsewhere opened with a list still gets its window at once.
        if look.isAlbum {
            emptyWindow().openPlaylistFile(lists[0], droppedWith: urls.filter { $0 != lists[0] })
            return
        }
        if !lists.isEmpty {
            // Each list has a window of its own, so their number is limited like that of videos.
            lists.prefix(Self.maximumSeparateWindows).forEach { emptyWindow().openPlaylistFile($0) }
            if lists.count > Self.maximumSeparateWindows {
                current?.flash(symbol: "rectangle.stack", text: "Only the first \(Self.maximumSeparateWindows) of \(lists.count) playlists were opened", duration: 4)
            }
            let rest = urls.filter { url in !lists.contains(url) }
            if rest.isEmpty { return }
            return open(rest)
        }
        // An Audio CD or Video CD (a mounted volume or a folder with the disc's files) opens as an album of its tracks.
        if let disc = look.optical { openOptical(disc, in: window()); return }
        if look.media.isEmpty, look.emptyFolder, !urls.contains(where: MediaTypes.isSubtitle) {
            // At launch this is also what gives Reel its window. What the front window shows, or is still opening, stays.
            let model = reserved ?? current ?? windowForOpening()
            reserved?.close()
            reserved = nil
            model.flash(symbol: "exclamationmark.triangle", text: "There is nothing to play in this folder", duration: 3)
            return
        }
        if urls.count == 1, !urls[0].isFileURL, StreamResolver.needsResolving(urls[0]) { window().openNetworkStream(urls[0]); return }
        let media = look.media
        let subtitles = urls.filter(MediaTypes.isSubtitle)
        if look.isGone, let waiting = reserved {
            reserved = nil
            waiting.failLoad("The file was not found.", asked: FailedRequest { self.open(urls, in: $0) })
            return
        }
        if media.isEmpty {
            // The window that showed the opening is free again before the subtitles look for their film.
            reserved?.close()
            reserved = nil
            openSubtitlesOnly(subtitles, into: current)
            return
        }
        switch Self.openPlan(for: media, asPlaylist: look.fromFolder || Preferences.shared.openMultipleAsPlaylist) {
        case .playlist(let capped):
            let model = window()
            model.open(media[0], playlist: .explicit(media))
            subtitles.forEach { model.loadSubtitleFile($0) }
            if capped { model.noteOpenedAsPlaylistInsteadOfWindows(count: media.count) }
            noteEmptyFolders(look.skippedEmptyFolders, in: model)
        case .separateWindows:
            for (i, url) in media.enumerated() {
                let model = i == 0 ? window() : newWindow().model
                model.open(url)
                if i == 0 { subtitles.forEach { model.loadSubtitleFile($0) }; noteEmptyFolders(look.skippedEmptyFolders, in: model) }
            }
        }
    }

    /// A folder chosen beside other things held nothing: said on screen, so that it is not missed.
    private func noteEmptyFolders(_ count: Int, in model: PlayerModel) {
        guard count > 0 else { return }
        model.flash(symbol: "exclamationmark.triangle", text: count == 1 ? "One folder had nothing to play" : "\(count) folders had nothing to play", duration: 3)
    }

    /// The drive takes its time: `file` shows as being opened in `model` (nil: what plays there goes on), and `go` runs when the answer is there, unless
    /// something else was opened or the window was closed by then. A drive that never answers ends with a sentence in the window; `again` is what Try Again
    /// does there.
    func whenAnswered<T>(_ answer: DriveAnswer<T>, showing file: URL?, in model: PlayerModel, again: (@MainActor (PlayerModel) -> Void)? = nil,
                         _ go: @escaping (T, PlayerModel) -> Void) {
        if let file { model.open(file, word: .pending(answer)) }
        let ticket = model.newOpenRequest()
        Task { [weak model] in
            let look = await answer.later(within: DriveQuestions.limit)
            guard let model else { return }
            // What the window is shown opening stays wanted until something else really opens there, whatever was asked for in between
            // (subtitles, an empty list). Its wait goes with this answer only: a later request must not take it.
            let isLast = model.claimOpenRequest(ticket)
            let wait = model.driveWait?.question === answer ? model.takeDriveWait() : nil
            guard isLast || wait != nil else { return }
            guard let look else {
                if file != nil { model.failLoad(ResilienceWording.noAnswer, asked: again.map { FailedRequest(again: $0) }) } else { model.flash(symbol: "exclamationmark.triangle", text: ResilienceWording.noAnswer, duration: 4) }
                return
            }
            guard let wait else { go(look, model); return }
            let begin = { model.carryOn(after: wait) { _ in go(look, model) } }
            if isLast { begin() } else { model.openingByItself(begin) }   // the later request still counts when its answer comes
        }
    }

    /// Counts From Clipboard: a second one, chosen while the first still waits for the text, replaces it.
    var clipboardRound = 0

    /// Most windows one open or drop may create. More files than this go into one playlist instead, whatever the
    /// "Open several files as one playlist" setting says: nobody wants three hundred windows.
    static let maximumSeparateWindows = 10

    enum OpenPlan: Equatable {
        case separateWindows
        /// One window with a playlist; `cappedWindows` is true when the setting asked for separate windows and there were too many.
        case playlist(cappedWindows: Bool)
    }

    static func openPlan(for media: [URL], asPlaylist: Bool) -> OpenPlan {
        guard media.count > 1 else { return .separateWindows }
        if asPlaylist { return .playlist(cappedWindows: false) }
        // Songs are a queue, never a window each: the Library's Play on a few songs opens the Now Playing page with all of them.
        if media.allSatisfy({ MediaTypes.audio.contains($0.pathExtension.lowercased()) }) { return .playlist(cappedWindows: false) }
        return media.count > maximumSeparateWindows ? .playlist(cappedWindows: true) : .separateWindows
    }

    /// What opening subtitle files alone does.
    enum SubtitleOnlyOutcome: Equatable {
        /// A video is playing in the front window: the subtitles go there.
        case loadIntoCurrent
        /// Nothing is playing, but a video named like the first subtitle sits beside it: play that video, with the subtitles.
        case openVideo(URL, subtitles: [URL])
        /// Nothing is playing and nothing matches: say so.
        case explain(title: String, message: String)
    }

    nonisolated static func subtitleOnlyOutcome(for subtitles: [URL], windowHasMedia: Bool) -> SubtitleOnlyOutcome? {
        guard let first = subtitles.first else { return nil }
        if windowHasMedia { return .loadIntoCurrent }
        if subtitles.allSatisfy(MediaTypes.isUnreadableSubtitle) {
            return .explain(title: "Reel cannot read these subtitles",
                            message: "Reel cannot read TTML or DFXP subtitle files. SubRip (.srt), ASS and WebVTT files work.")
        }
        for subtitle in subtitles {
            if let video = matchingVideo(for: subtitle) {
                return .openVideo(video, subtitles: subtitles.filter { belongs($0, to: video) })
            }
        }
        let name = first.lastPathComponent
        let which = subtitles.count > 1 ? "These subtitle files need" : "\(name) needs"
        return .explain(title: "Open a video first",
                        message: "\(which) a video to go with. No video with a matching name sits next to \(subtitles.count > 1 ? "them" : "it"). Open a video, then choose Subtitles ▸ Load Subtitle File… or drop the subtitle file on the video's window.")
    }

    /// The video in the subtitle's folder that the subtitle belongs to by name ("Movie.en.srt" belongs to "Movie.mkv"). When
    /// several qualify ("Movie.mkv" and "Movie 2.mkv" never both do, but "Show.mkv" and "Show.en.mkv" can), the longest
    /// name wins as the most specific.
    nonisolated static func matchingVideo(for subtitle: URL) -> URL? {
        DriveQuestions.looking(at: subtitle)
        guard subtitle.isFileURL,
              let entries = try? FileManager.default.contentsOfDirectory(at: subtitle.deletingLastPathComponent(), includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return nil }
        let folder = subtitle.deletingLastPathComponent()
        let candidates = entries.filter { entry in
            MediaTypes.isMedia(entry) && (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true
                && belongs(subtitle, to: folder.appendingPathComponent(entry.lastPathComponent))
        }
        // Built from the subtitle's own folder, so the URL has the same form (/var or /private/var) as the one handed in.
        return candidates.map { folder.appendingPathComponent($0.lastPathComponent) }.sorted {
            let a = $0.deletingPathExtension().lastPathComponent, b = $1.deletingPathExtension().lastPathComponent
            return a.count != b.count ? a.count > b.count : a.localizedStandardCompare(b) == .orderedAscending
        }.first
    }

    /// Whether `subtitle` is named like `video` ("Movie.en.srt" for "Movie.mkv") and sits in the same folder.
    nonisolated static func belongs(_ subtitle: URL, to video: URL) -> Bool {
        guard subtitle.deletingLastPathComponent().resolvingSymlinksInPath() == video.deletingLastPathComponent().resolvingSymlinksInPath() else { return false }
        return SubtitleFile.siblings(of: video).contains { $0.lastPathComponent == subtitle.lastPathComponent }
    }

    /// Replaced in tests (the default shows a message).
    var explainSubtitleNeedsVideo: (_ title: String, _ message: String) -> Void = { title, message in
        ReelAlert.tell(title, message)
    }

    /// Subtitle files opened (File ▸ Open, a drop or a double-click in the Finder) without any video with them. `model` is the
    /// window the files were dropped on, or the front one.
    func openSubtitlesOnly(_ subtitles: [URL], into model: PlayerModel?) {
        if model?.hasMedia == true { subtitles.forEach { model?.loadSubtitleFile($0) }; return }
        guard let first = subtitles.first else { return }
        let playing = controllers.compactMap { $0.model.hasMedia ? $0.model.url : nil }
        let answer = DriveQuestions.ask(about: first.path) { () -> (SubtitleOnlyOutcome?, holder: URL?) in
            let outcome = Self.subtitleOnlyOutcome(for: subtitles, windowHasMedia: false)
            guard case .openVideo(let video, _)? = outcome else { return (outcome, nil) }
            return (outcome, playing.first { Self.isSameFile($0, video) })
        }
        if let (outcome, holder) = answer.now() { carryOut(outcome, subtitles, holder: holder, into: model); return }
        Task { [weak model] in
            guard let (outcome, holder) = await answer.later(within: DriveQuestions.limit) else {
                self.explainSubtitleNeedsVideo("Reel cannot reach these subtitles", ResilienceWording.driveSilent)
                return
            }
            self.carryOut(outcome, subtitles, holder: holder, into: model)
        }
    }

    /// `holder`: the video that belongs to the subtitles, when a window plays it already.
    private func carryOut(_ outcome: SubtitleOnlyOutcome?, _ subtitles: [URL], holder: URL?, into window: PlayerModel?) {
        var model = window
        // Another film was asked for there (it plays, or its drive has not answered yet): it stays, and the film of these subtitles gets a window of its own.
        if case .openVideo(let video, _)? = outcome, let window, window.url != video, !isFree(window) { model = nil }
        // A video that was opened there while the drive was asked takes them: it is their own, or no video beside them has their name.
        // So does one that is still being opened there, when no video beside them has their name: its drive may take a while to wake up.
        // (A window that waits for a playlist file is emptied when that has been read, and they would be gone without a word.)
        var isOpening = false
        if case .explain? = outcome, let model, model.status == .loading, let file = model.url, file.isFileURL, !PlaylistFormat.extensions.contains(file.pathExtension.lowercased()) {
            isOpening = !subtitles.allSatisfy(MediaTypes.isUnreadableSubtitle)
        }
        switch model?.hasMedia == true || isOpening ? .loadIntoCurrent : outcome {
        case nil:
            return
        case .loadIntoCurrent:
            subtitles.forEach { model?.loadSubtitleFile($0) }
        case .openVideo(let video, let matching):
            // The video is already open in a window: the subtitles join it (and it comes forward) instead of a second copy playing.
            if let holder = controllers.first(where: { $0.model.hasMedia && $0.model.url == holder }) {
                matching.forEach { holder.model.loadSubtitleFile($0) }
                holder.window?.makeKeyAndOrderFront(nil)
                current = holder.model
                return
            }
            let target = (model.flatMap { $0.hasMedia ? nil : $0 }) ?? windowForOpening()
            target.launchSession = nil
            target.open(video)
            matching.forEach { target.loadSubtitleFile($0) }
        case .explain(let title, let message):
            explainSubtitleNeedsVideo(title, message)
        }
    }

    nonisolated static func isSameFile(_ a: URL?, _ b: URL) -> Bool {
        guard let a, a.isFileURL, b.isFileURL else { return false }
        return a.resolvingSymlinksInPath().standardizedFileURL == b.resolvingSymlinksInPath().standardizedFileURL
    }

    /// A folder is never a video, whatever its name ends in ("Season 1.mkv" the folder).
    nonisolated static func isPlayableCandidate(_ url: URL) -> Bool {
        guard url.isFileURL else { return true }
        if looksAtDisc(url) { return true }
        var isDirectory: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    /// What a drop on a player window does: the media files to play and the subtitle files to load, or nil when the drop
    /// holds nothing Reel can use (which makes the window refuse it).
    nonisolated static func dropPlan(for urls: [URL], windowHasMedia: Bool) -> (media: [URL], subtitles: [URL], fromFolder: Bool)? {
        let mixed = foldersWithFiles(urls)
        var media = mixed?.media ?? urls.filter { SourceItems.provider(for: $0) != nil || (MediaTypes.isMedia($0) || DiscDetector.detect($0) != nil || OpticalMedia.detect($0) != nil) && isPlayableCandidate($0) }
        var fromFolder = mixed?.fromFolder ?? false
        if media.isEmpty { media = filesInFolders(urls); fromFolder = !media.isEmpty }
        // Like File ▸ Open: a plain file with an odd or missing extension counts when nothing recognizable came with it. Over something that
        // plays, a picture or a document let go by mistake does not: it would take the film and its list with it.
        if media.isEmpty { media = urls.filter { $0.isFileURL && isUnknownButPlausible($0) && !(windowHasMedia && isSurelyNotMedia($0)) } }
        let subtitles = urls.filter { MediaTypes.isSubtitle($0) }
        // Subtitles alone are accepted even when the window is empty: they play the video that goes with them or say what is missing.
        guard !media.isEmpty || !subtitles.isEmpty else { return nil }
        return (media, subtitles, fromFolder)
    }

    /// Several things chosen together, folders among them: each folder's media and each file, in the order given, as one list. Nil when there is
    /// no folder among several things, or nothing to play in all of them (the ordinary rules then say so). A disc folder stays one item.
    nonisolated static func foldersWithFiles(_ urls: [URL]) -> (media: [URL], fromFolder: Bool, emptyFolders: Int)? {
        guard urls.count > 1 else { return nil }
        var media: [URL] = [], folders = 0, found = 0, empty = 0
        for url in urls {
            if isFolder(url), !looksAtDisc(url) {
                folders += 1
                DriveQuestions.looking(at: url)
                let inside = PlaylistImport.expand([url])
                if inside.isEmpty { empty += 1 } else { found += 1 }
                media += inside
            } else {
                media += mediaURLs(in: [url], guessing: false)
            }
        }
        guard folders > 0, !media.isEmpty else { return nil }
        return (Playlist.unique(media), found > 0, empty)
    }

    /// The media in the folders among `urls`, subfolders included. Packages (an app, a library) are not folders here.
    nonisolated static func filesInFolders(_ urls: [URL]) -> [URL] {
        let folders = urls.filter(isFolder)
        return folders.isEmpty ? [] : PlaylistImport.expand(folders)
    }

    nonisolated static func isFolder(_ url: URL) -> Bool {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
        return values.isDirectory == true && values.isPackage != true
    }

    /// A picture, a text, a document or a MIDI file (notes, no sound) by its extension. ".bin" stays possible: it can be a Video CD image.
    nonisolated static func isSurelyNotMedia(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ext != "bin", let type = UTType(filenameExtension: ext) else { return false }
        return [UTType.image, .text, .pdf, .compositeContent, .archive, .midi].contains { type.conforms(to: $0) }
    }

    /// Files dropped on a player window: they play in it, subtitle files join them. False when there is nothing Reel can use (the drop is refused).
    /// The Finder wants its answer at once: with a drive that takes its time the drop is taken, and the window says later what came of it.
    func drop(_ urls: [URL], on model: PlayerModel) -> Bool {
        let urls = urls.map(\.ownAddress)
        guard let file = urls.first(where: \.isFileURL) else { return carryOut(DropLook.of(urls, windowHasMedia: model.canPlayPause), urls, on: model) }
        let busy = model.canPlayPause
        let answer = DriveQuestions.ask(about: file.path) { DropLook.of(urls, windowHasMedia: busy) }
        if let look = answer.now() {
            let taken = carryOut(look, urls, on: model)
            if !taken, busy { model.flash(symbol: "exclamationmark.triangle", text: "There is nothing to play in what was dropped", duration: 3) }
            return taken
        }
        // What plays is not given up for something that may turn out to be no video.
        let shown = urls.first { model.hasMedia ? MediaTypes.isMedia($0) : !MediaTypes.isSubtitle($0) }
        if shown != nil { model.launchSession = nil }   // before the wait, which may already open it
        let again: @MainActor (PlayerModel) -> Void = { model in
            if !self.drop(urls, on: model) { model.flash(symbol: "exclamationmark.triangle", text: "There is nothing to play in what was dropped", duration: 3) }
        }
        whenAnswered(answer, showing: shown, in: model, again: again) { look, model in
            if look.media.isEmpty, shown != nil { model.close() }
            if !self.carryOut(look, urls, on: model) { model.flash(symbol: "exclamationmark.triangle", text: "There is nothing to play in what was dropped", duration: 3) }
        }
        return true
    }

    private func carryOut(_ look: DropLook, _ urls: [URL], on model: PlayerModel) -> Bool {
        // Something new to watch ends a launch's options; a subtitle file alone does not.
        if look.list != nil || !look.media.isEmpty { model.launchSession = nil }
        if let list = look.list {
            model.openPlaylistFile(list, droppedWith: urls.filter { $0 != list && !MediaTypes.isSubtitle($0) })
            return true
        }
        let media = look.media, subtitles = look.subtitles
        guard !media.isEmpty || !subtitles.isEmpty else { return false }
        if !media.isEmpty {
            switch Self.openPlan(for: media, asPlaylist: look.fromFolder || Preferences.shared.openMultipleAsPlaylist) {
            case .playlist(let capped):
                model.open(media[0], playlist: .explicit(media))
                if capped { model.noteOpenedAsPlaylistInsteadOfWindows(count: media.count) }
            case .separateWindows:
                model.openAddress(media[0])
                if media.count > 1 { open(Array(media.dropFirst())) }
            }
        }
        if media.isEmpty, !model.hasMedia {
            openSubtitlesOnly(subtitles, into: model)
        } else {
            subtitles.forEach { model.loadSubtitleFile($0) }
        }
        return true
    }

    /// Settings ▸ Show playback statistics: windows already open follow the switch at once.
    func applyShowStatistics(_ on: Bool) { controllers.forEach { $0.model.showsStatistics = on } }

    /// Settings ▸ Night Mode / Dialogue Boost: windows already open follow the switches at once.
    func applyAudioEnhancement() { controllers.forEach { $0.model.applyAudioEnhancement() } }

    /// The disc checks `mediaURLs` makes (tests count them).
    nonisolated(unsafe) static var looksAtDisc: (URL) -> Bool = { DiscDetector.detect($0) != nil || OpticalMedia.detect($0) != nil }

    /// Known media and streams; files with odd extensions only count when nothing recognizable was handed over
    /// (so a cover picture or a text file dropped beside a video is not queued as media).
    nonisolated static func mediaURLs(in urls: [URL], guessing: Bool = true) -> [URL] {
        // A disc (a VIDEO_TS or BDMV folder, or a disc image) plays as one item.
        let known = urls.filter { url in
            // An ordinary media file needs one look: not a folder. The disc checks are for folders and disc images.
            if url.isFileURL { DriveQuestions.looking(at: url) }
            if url.isFileURL, MediaTypes.isMedia(url), !DiscDetector.imageExtensions.contains(url.pathExtension.lowercased()) {
                var isDirectory: ObjCBool = false
                if !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue) { return true }
            }
            return !url.isFileURL || looksAtDisc(url)
        }
        if !known.isEmpty || !guessing { return known }
        return urls.filter(isUnknownButPlausible)
    }

    nonisolated static func isUnknownButPlausible(_ url: URL) -> Bool {
        // Anything that is a regular file may be media with an odd extension; FFmpeg will tell.
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue && !MediaTypes.isSubtitle(url)
    }

    /// A front window without media takes the next file instead of spawning another.
    /// A window with nothing in it takes the next file: an empty one, or one that only shows a failed open (Open Another… on its card).
    static func isReusable(hasMedia: Bool, status: PlayerModel.Status) -> Bool {
        // A failed open can still hold the engine that gave up; the window shows only the card.
        if case .failed = status { return true }
        return !hasMedia && status == .empty
    }

    func reusableModel() -> PlayerModel? {
        if let current, isFree(current) { return current }
        return controllers.first { isFree($0.model) }?.model
    }

    /// A window whose playlist file is still being read is taken, although nothing shows in it yet.
    private func isFree(_ model: PlayerModel) -> Bool { !model.networkPlayback.isAwaitingList && Self.isReusable(hasMedia: model.hasMedia, status: model.status) }

    /// The window the next thing opens in: a free one, brought forward (it may be behind the one that plays, on another Space, or in the Dock), or a new one.
    func windowForOpening() -> PlayerModel {
        guard let model = reusableModel() else { return newWindow().model }
        model.windowController?.window?.makeKeyAndOrderFront(nil)
        model.launchSession = nil   // what comes now is not part of a command line's launch
        current = model
        return model
    }

    nonisolated static func liesBesideList(_ urls: [URL], _ list: URL) -> Bool {
        let folder = list.deletingLastPathComponent().standardizedFileURL.path + "/"
        return urls.allSatisfy { $0.isFileURL && $0.standardizedFileURL.path.hasPrefix(folder) }
    }

    @discardableResult
    func newWindow() -> PlayerWindowController {
        let controller = PlayerWindowController(model: PlayerModel())
        controllers.append(controller)
        if !didRestorePlaylist { didRestorePlaylist = true; controller.model.restoreSavedPlaylist() }
        controller.show()
        current = controller.model
        return controller
    }

    func openEmptyWindowIfNeeded() {
        if controllers.isEmpty, !(PlexFeature.isShown && PlexHouse.shared.hasWindow) { newWindow() }
    }

    /// Replaced in tests, where there is no updater.
    var playerWindowClosedForUpdates: @MainActor () -> Void = { UpdateController.shared?.playerWindowClosed() }

    func remove(_ controller: PlayerWindowController) {
        controllers.removeAll { $0 === controller }
        SleepTimer.shared.windowDidClose(controller.model)
        EndOfPlaylistAction.shared.windowDidClose(controller.model)
        if current === controller.model { current = controllers.last?.model }
        // On the next turn: the closing window has stopped its player by then.
        let closed = playerWindowClosedForUpdates
        DispatchQueue.main.async { closed() }
    }

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = MediaTypes.openPanelTypes
        panel.allowsOtherFileTypes = true
        panel.message = "Choose videos, music, folders, playlists, disc images or subtitles"
        panel.begin { [weak self] response in
            let accepted = response == .OK, urls = panel.urls
            MainActor.assumeIsolated { self?.openPanelFinished(accepted: accepted, urls: urls) }
        }
    }

    /// What the Open panel's answer does: Cancel (or nothing chosen) changes nothing, so a window that shows a failed open keeps its card.
    func openPanelFinished(accepted: Bool, urls: [URL]) {
        guard accepted, !urls.isEmpty else { return }
        open(urls)
    }

    /// Asks for one subtitle file and hands it over; nothing on Cancel. Replaced in tests.
    var chooseSubtitleFile: (@escaping @MainActor (URL) -> Void) -> Void = { chosen in
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = (MediaTypes.subtitles + ["txt"]).compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose a subtitle file"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { chosen(url) }
        }
    }

    /// `model` is the window the command was chosen in (the right-click menu works on a window that is not in front); the menu bar means the front one.
    func showSubtitlePanel(for model: PlayerModel? = nil) {
        guard let target = model ?? current, target.hasMedia else { return }
        // The panel stays open while the film goes on: the file chosen is for the film it was opened for.
        let askedFor = target.url
        chooseSubtitleFile { if target.stillPlays(askedFor) { target.loadSubtitleFile($0) } }
    }

    func showOpenURLSheet() {
        OpenStreamSheet.ask(clipboard: ClipboardText.general, model: current) { [self] choice in
            if choice.record {
                Task { @MainActor in
                    if let why = await BackgroundRecordings.shared.start(choice.url) { BackgroundRecordings.shared.tell("Cannot record", why) }
                }
                return
            }
            windowForOpening().openNetworkStream(choice.url)
        }
    }
}

/// What the files are that the Finder, the Open panel, the Library or a script handed over (looked at in the background, see DriveQuestions).
struct OpenLook {
    var lists: [URL]
    /// Everything lies in the folder of the one list among them.
    var isAlbum: Bool
    var optical: OpticalDisc?
    var media: [URL] = []
    /// The media were found in folders: they open as one list.
    var fromFolder = false
    /// A folder was handed over and holds nothing to play.
    var emptyFolder = false
    /// Nothing is there any more (a folder on a share that went away).
    var isGone = false
    /// Folders chosen together with files held nothing to play (the rest opens).
    var skippedEmptyFolders = 0

    static func of(_ urls: [URL]) -> OpenLook {
        let lists = urls.filter(PlaylistFile.isPlaylistFile)
        let isAlbum = lists.count == 1 && urls.count > 1 && !urls.contains(where: MediaTypes.isSubtitle) && WindowManager.liesBesideList(urls, lists[0])
        var look = OpenLook(lists: lists, isAlbum: isAlbum)
        guard lists.isEmpty else { return look }
        look.optical = urls.count == 1 ? OpticalMedia.detect(urls[0]) : nil
        guard look.optical == nil else { return look }
        if let mixed = WindowManager.foldersWithFiles(urls) {
            look.media = mixed.media
            look.fromFolder = mixed.fromFolder
            look.skippedEmptyFolders = mixed.emptyFolders
            return look
        }
        look.media = WindowManager.mediaURLs(in: urls, guessing: false)
        guard look.media.isEmpty else { return look }
        look.media = WindowManager.filesInFolders(urls)
        look.fromFolder = !look.media.isEmpty
        if look.media.isEmpty {
            look.media = urls.filter(WindowManager.isUnknownButPlausible)
            look.emptyFolder = look.media.isEmpty && urls.contains(where: WindowManager.isFolder)
            look.isGone = urls.allSatisfy { $0.isFileURL && !MediaTypes.isSubtitle($0) && !FileManager.default.fileExists(atPath: $0.path) }
        }
        return look
    }
}

/// The same for a drop on a player window.
struct DropLook {
    var list: URL?
    var media: [URL] = []
    var subtitles: [URL] = []
    var fromFolder = false

    static func of(_ urls: [URL], windowHasMedia: Bool = false) -> DropLook {
        if let list = urls.first(where: PlaylistFile.isPlaylistFile) { return DropLook(list: list) }
        guard let plan = WindowManager.dropPlan(for: urls, windowHasMedia: windowHasMedia) else { return DropLook() }
        return DropLook(media: plan.media, subtitles: plan.subtitles, fromFolder: plan.fromFolder)
    }
}
