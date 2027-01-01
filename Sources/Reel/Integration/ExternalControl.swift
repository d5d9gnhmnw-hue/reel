import AppKit
import Foundation
import Observation

/// What an outside caller (a Shortcuts action, an AppleScript command, a `reel://` link, the Services menu) gets back.
enum ControlOutcome: Equatable {
    case done(String)
    /// No player window holds a video.
    case nothingOpen
    /// Not possible right now or not allowed; the text says why in plain words.
    case refused(String)

    var succeeded: Bool { if case .done = self { return true } else { return false } }

    static let nothingOpenMessage = "Nothing is open in Reel. Open a video first."

    var message: String {
        switch self {
        case .done(let text): return text
        case .nothingOpen: return Self.nothingOpenMessage
        case .refused(let why): return why
        }
    }
}

/// The part of the playing item an outside caller may see. Never an address with a login or token: a stream shows its title or host only.
struct NowPlayingSnapshot: Equatable {
    var title: String
    var position: Double
    var duration: Double
    var isPlaying: Bool
    var rate: Double
    /// Percent, 0 to 200.
    var volumePercent: Int
    var isMuted: Bool
    /// The file on this Mac; nil for a stream or a capture device.
    var fileURL: URL?
    var isStream: Bool
}

/// The one set of operations every outside door uses. Each one goes through the same `PlayerModel` call the menu does (guards included), acts on
/// the front player window, and says plainly when nothing is open. Counts what happened (never names or addresses) for the statistics panel
/// and `--control-report`.
@MainActor
@Observable
final class ExternalControl {
    static let shared = ExternalControl()

    enum Channel: String, CaseIterable {
        case shortcuts = "Shortcuts", script = "AppleScript", link = "link", service = "Services menu"
    }

    /// The window an outside command acts on: the front player, else the last one opened. Replaced in tests.
    @ObservationIgnored var frontModel: () -> PlayerModel? = {
        let manager = WindowManager.shared
        return manager.current ?? manager.controllers.last?.model
    }
    /// What opening does (the same call a Finder double-click makes). Replaced in tests.
    @ObservationIgnored var openTargets: ([URL]) -> Void = { WindowManager.shared.open($0) }
    /// Opens one item and starts it at a time (a `reel://` link with `t=`, or a continued activity). Replaced in tests.
    @ObservationIgnored var openAtTime: (URL, Double) -> Void = { url, seconds in
        let manager = WindowManager.shared
        let model = manager.windowForOpening()
        model.openAddress(url)
        // The saved place is not gone to first; this is the start asked for, held to the file's length once it is known.
        model.startAtTheBeginning()
        model.fallbackSeek = seconds
    }
    /// Opens a station playlist a link names, at a time if there is one. Replaced in tests.
    @ObservationIgnored var openStationList: (URL, Double?) -> Void = { url, seconds in
        let model = WindowManager.shared.windowForOpening()
        model.openNetworkStream(url, fromLink: true)
        if let seconds { model.fallbackSeek = seconds }
    }
    /// Folders a link may open from, besides the fixed ones. Replaced in tests.
    @ObservationIgnored var extraTrustedFolders: () -> [URL] = { OpenRequest.recentFolders }
    @ObservationIgnored var home: String = NSHomeDirectory()

    private(set) var counts: [Channel: Int] = [:]
    private(set) var refusals = 0
    private(set) var lastCommand: String?
    private(set) var lastRefusal: String?

    // MARK: - Bookkeeping

    @discardableResult
    func record(_ command: String, via channel: Channel, _ outcome: ControlOutcome) -> ControlOutcome {
        counts[channel, default: 0] += 1
        lastCommand = command
        if !outcome.succeeded { refusals += 1; lastRefusal = "\(command): \(outcome.message)" }
        return outcome
    }

    /// One line for the statistics panel; nil until something outside has acted.
    var statisticsText: String? {
        let total = counts.values.reduce(0, +)
        guard total > 0 else { return nil }
        let parts = Channel.allCases.compactMap { c in counts[c].map { "\($0) \(c.rawValue)" } }
        var text = "\(total) command\(total == 1 ? "" : "s") · " + parts.joined(separator: ", ")
        if refusals > 0 { text += " · \(refusals) refused" }
        return text
    }

    func resetCounts() { counts = [:]; refusals = 0; lastCommand = nil; lastRefusal = nil }

    // MARK: - Target

    /// The front window when it holds a video.
    func playing(whileOpening: Bool = false) -> PlayerModel? {
        guard let model = frontModel(), whileOpening ? model.canPlayPause : model.hasMedia else { return nil }
        return model
    }

    /// `whileOpening`: Play and Pause, which a window takes before its file or address is open.
    private func withPlayer(_ command: String, via channel: Channel, on target: PlayerModel? = nil, whileOpening: Bool = false,
                            _ body: (PlayerModel) -> ControlOutcome) -> ControlOutcome {
        guard let model = target ?? playing(whileOpening: whileOpening), whileOpening ? model.canPlayPause : model.hasMedia else { return record(command, via: channel, .nothingOpen) }
        return record(command, via: channel, body(model))
    }

    private func needsTimeline(_ model: PlayerModel) -> ControlOutcome? {
        model.hasTimeline ? nil : .refused(model.isFailed ? MenuReasons.failed + "." : "This is a live source; it has no timeline.")
    }

    // MARK: - Opening

    func open(_ text: String, policy: OpenRequest.Policy, via channel: Channel) -> ControlOutcome {
        let home = home, extra = policy == .link ? extraTrustedFolders() : []
        return decide("open", via: channel, file: OpenRequest.path(in: text), { OpenRequest.resolve(text, policy: policy, home: home, extraTrustedFolders: extra) }) { target in
            self.openTargets([target.url])
            return .done(target.url.isFileURL ? "Opening the file in Reel." : "Opening the address in Reel.")
        }
    }

    /// Checks a request in the background (`check`) and carries it out (`go`). `file`: the path it names, nil for an address, about which no drive is asked.
    /// With a drive that takes its time the answer is that Reel is on it; the check still comes before anything opens, and a refusal shows in the window.
    func decide<T>(_ command: String, via channel: Channel, file: String?, _ check: @escaping @Sendable () -> Result<T, OpenRequest.Refusal>,
                   _ go: @escaping (T) -> ControlOutcome) -> ControlOutcome {
        func finish(_ result: Result<T, OpenRequest.Refusal>) -> ControlOutcome {
            switch result {
            case .failure(let refusal): return record(command, via: channel, .refused(refusal.reason))
            case .success(let found): return record(command, via: channel, go(found))
            }
        }
        // Nobody hands a link's sentence back, so the window says it; a script or a shortcut gets it as its answer.
        func shown(_ outcome: ControlOutcome) -> ControlOutcome {
            if !outcome.succeeded, channel == .link { tell(outcome.message) }
            return outcome
        }
        guard let file else { return shown(finish(check())) }
        let answer = DriveQuestions.ask(about: file, check)
        if let result = answer.now() { return shown(finish(result)) }
        Task {
            let outcome = finish(await answer.later(within: DriveQuestions.limit) ?? .failure(.init(reason: ResilienceWording.driveSilent)))
            if !outcome.succeeded { self.tell(outcome.message) }
        }
        return .done("Waiting for the drive, then opening in Reel.")
    }

    private func tell(_ message: String) {
        let model = frontModel() ?? WindowManager.shared.newWindow().model
        model.windowController?.window?.makeKeyAndOrderFront(nil)   // it may be in the Dock or behind
        model.flash(symbol: "exclamationmark.triangle", text: message, duration: 4)
    }

    func open(file url: URL, via channel: Channel) -> ControlOutcome {
        guard url.isFileURL else { return record("open", via: channel, .refused("That is not a file on this Mac.")) }
        return open(url.path, policy: .automation, via: channel)
    }

    // MARK: - Transport (each is the call the Playback menu makes)

    /// Play and Pause are idempotent on purpose: two scripts (or one that runs twice) must end in the state they asked for, which a toggle
    /// guarded by the last-known state cannot promise while the engine's answer is still on its way.
    func play(via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("play", via: channel, on: target, whileOpening: true) { model in
            // The same restart the Space bar gives at the end of a file.
            if model.hasTimeline, model.duration > 0, model.currentTime >= model.duration - 0.05 { model.seek(to: 0) }
            model.play()
            return .done("Playing.")
        }
    }

    func pause(via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("pause", via: channel, on: target, whileOpening: true) { model in
            // Also cancels a play that is still waiting for the file to load.
            model.pauseForSleep()
            return .done("Paused.")
        }
    }

    func playPause(via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("play/pause", via: channel, on: target, whileOpening: true) { model in
            let wasPlaying = model.playIsWanted
            model.togglePlayPause()
            return .done(wasPlaying ? "Paused." : "Playing.")
        }
    }

    /// Stop: pause and return to the start. The window and the video stay (closing the window is the window's own command).
    func stop(via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("stop", via: channel, on: target) { model in
            if model.playIsWanted { model.togglePlayPause() }
            if model.hasTimeline { model.seek(to: 0) }
            return .done("Stopped at the start.")
        }
    }

    func seek(to seconds: Double, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("seek", via: channel, on: target) { model in
            if let no = needsTimeline(model) { return no }
            guard seconds.isFinite, seconds >= 0, seconds <= TimeFormatting.maximumSeconds else { return .refused("That is not a time in the video.") }
            if model.duration > 0, seconds > model.duration + 0.5 { return .refused("That is past the end of the video.") }
            model.seek(to: seconds)
            return .done("Moved to \(TimeFormatting.clock(min(seconds, max(model.duration, 0)))).")
        }
    }

    /// "1:23:45", "90", "+30", "-1:00": what Go to Time understands.
    func seek(toText text: String, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        guard let parsed = TimeExpression.parse(text) else {
            return record("seek", via: channel, (target ?? playing()) == nil ? .nothingOpen : .refused("Reel does not understand that time. Try 1:23:45, 90 or +30."))
        }
        switch parsed {
        case .absolute(let seconds): return seek(to: seconds, via: channel, on: target)
        case .relative(let delta): return skip(by: delta, via: channel, on: target)
        }
    }

    /// Jumps by `seconds` (negative = back), held to the file.
    func skip(by seconds: Double, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("skip", via: channel, on: target) { model in
            if let no = needsTimeline(model) { return no }
            guard seconds.isFinite, abs(seconds) <= TimeFormatting.maximumSeconds else { return .refused("That is not a length of time.") }
            model.seek(by: seconds)
            return .done("Moved \(seconds < 0 ? "back" : "forward") \(Int(abs(seconds).rounded())) seconds.")
        }
    }

    /// The Skip Forward / Skip Back keys: the interval from Settings.
    func skip(forward: Bool, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer(forward ? "skip forward" : "skip back", via: channel, on: target) { model in
            if let no = needsTimeline(model) { return no }
            if forward { model.skipForward() } else { model.skipBackward() }
            return .done("Skipped \(forward ? "forward" : "back") \(Int(model.preferences.skipInterval)) seconds.")
        }
    }

    func step(forward: Bool, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer(forward ? "next frame" : "previous frame", via: channel, on: target) { model in
            guard model.canStepFrames else { return .refused("Frame stepping is not available for this video.") }
            model.stepFrame(forward: forward)
            return .done(forward ? "Stepped to the next frame." : "Stepped to the previous frame.")
        }
    }

    func playlistStep(forward: Bool, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer(forward ? "next" : "previous", via: channel, on: target) { model in
            if forward {
                guard model.canOpenNext else { return .refused("There is no next item.") }
                model.openNext()
            } else {
                guard model.canOpenPrevious else { return .refused("There is no previous item.") }
                model.openPrevious()
            }
            return .done(forward ? "Playing the next item." : "Playing the previous item.")
        }
    }

    // MARK: - Sound and speed

    /// 0 to 200 percent, like the volume slider.
    func setVolume(percent: Double, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("volume", via: channel, on: target) { model in
            guard percent.isFinite, percent >= 0, percent <= PlayerModel.maxVolume * 100 else {
                return .refused("The volume goes from 0 to \(Int(PlayerModel.maxVolume * 100)) percent.")
            }
            if model.passingThrough { return .refused("The receiver sets the volume while the sound passes through.") }
            model.volume = min(PlayerModel.clampedVolume(percent / 100), model.volumeCeiling)
            return .done("Volume \(PlayerModel.volumeText(model.effectiveVolume)).")
        }
    }

    func setMuted(_ muted: Bool, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer(muted ? "mute" : "unmute", via: channel, on: target) { model in
            if model.isMuted != muted { model.toggleMute() }
            return .done(muted ? "Muted." : "Sound on.")
        }
    }

    /// 0.25 to 4 times; any value in between is allowed (the menu offers steps, the engines take the rest).
    static let rateRange: ClosedRange<Double> = 0.25...4

    /// The mini player (View ▸ Mini Video Player) on or off; nil toggles. Refused in full screen and for a video with no picture, as the menu is.
    func setMiniPlayer(_ on: Bool?, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("mini player", via: channel, on: target) { model in
            guard let controller = model.windowController else { return .refused("This window cannot become the mini player.") }
            if let on, on == controller.isMini { return .done(on ? "Already the mini player." : "Already a normal window.") }
            guard controller.canToggleMini else { return .refused(model.isFullScreen ? "Leave full screen first." : "This video has no picture for the mini player.") }
            let wasMini = controller.isMini
            controller.toggleMiniPlayer()
            return .done(wasMini ? "Back to a normal window." : "Now the mini player.")
        }
    }

    func setRate(_ rate: Double, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("speed", via: channel, on: target) { model in
            if let no = needsTimeline(model) { return no }
            guard rate.isFinite, Self.rateRange.contains(rate) else { return .refused("Speed goes from 0.25 to 4 times.") }
            model.rate = Float(rate)
            return .done("Speed \(PlayerModel.rateLabel(model.rate)).")
        }
    }

    func setFullScreen(_ on: Bool?, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("full screen", via: channel, on: target) { model in
            guard let controller = model.windowController else { return .refused("This window cannot go full screen.") }
            if let on, on == model.isFullScreen { return .done(on ? "Already full screen." : "Already out of full screen.") }
            let wasFullScreen = model.isFullScreen
            controller.toggleFullScreen()
            return .done(wasFullScreen ? "Leaving full screen." : "Entering full screen.")
        }
    }

    // MARK: - Tracks

    /// Picks the audio track with this title (case does not matter).
    func chooseAudioTrack(named name: String, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("audio track", via: channel, on: target) { model in
            guard let track = model.audioTracks.first(where: { $0.title.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .refused("This video has no audio track with that title.")
            }
            model.selectAudioTrack(track.id)
            return .done("Audio track chosen.")
        }
    }

    /// Picks the subtitle track with this title, or turns subtitles off with "Off".
    func chooseSubtitleTrack(named name: String, via channel: Channel, on target: PlayerModel? = nil) -> ControlOutcome {
        withPlayer("subtitle track", via: channel, on: target) { model in
            if name.caseInsensitiveCompare("Off") == .orderedSame { model.selectSubtitleTrack(nil); return .done("Subtitles off.") }
            guard let track = model.subtitleTracks.first(where: { $0.title.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .refused("This video has no subtitle track with that title.")
            }
            model.selectSubtitleTrack(track.id)
            return .done("Subtitle track chosen.")
        }
    }

    // MARK: - Playlist

    func addToPlaylist(_ texts: [String], via channel: Channel) -> ControlOutcome {
        guard let model = frontModel() else { return record("add to playlist", via: channel, .nothingOpen) }
        let home = home
        return decide("add to playlist", via: channel, file: texts.lazy.compactMap(OpenRequest.path).first, { () -> Result<[URL], OpenRequest.Refusal> in
            var files: [URL] = []
            var refusal: OpenRequest.Refusal?
            for text in texts.prefix(500) {
                switch OpenRequest.resolve(text, policy: .automation, home: home) {
                case .success(let target): files.append(target.url)
                case .failure(let why): refusal = refusal ?? why
                }
            }
            return files.isEmpty ? .failure(refusal ?? .init(reason: "Nothing to add.")) : .success(files)
        }) { files in
            model.addToPlaylist(files)
            let skipped = texts.count - files.count
            return .done("Added \(files.count) item\(files.count == 1 ? "" : "s") to the playlist." + (skipped > 0 ? " \(skipped) could not be added." : ""))
        }
    }

    // MARK: - Looking

    func nowPlaying() -> NowPlayingSnapshot? {
        guard let model = playing() else { return nil }
        return Self.snapshot(of: model)
    }

    static func snapshot(of model: PlayerModel) -> NowPlayingSnapshot {
        let url = model.url
        let isFile = url?.isFileURL == true
        return NowPlayingSnapshot(title: displayTitle(url: url, title: model.title, isLive: model.live != nil), position: model.displayTime, duration: model.duration,
                                  isPlaying: model.isPlaying, rate: Double(model.rate), volumePercent: Int((model.effectiveVolume * 100).rounded()), isMuted: model.isMuted,
                                  fileURL: isFile ? url : nil, isStream: url != nil && !isFile)
    }

    /// What an outside caller sees as the title: a file's or live source's own title; for a network stream the station title the stream announced, else only
    /// the host. The address itself (path, login, token) is never part of it.
    static func displayTitle(url: URL?, title: String, isLive: Bool) -> String {
        guard !isLive, let url, !url.isFileURL, !url.isSourceItem else { return title }
        return PlayerModel.streamTitle(for: url) ?? url.host ?? "Network stream"
    }

    // MARK: - Snapshot

    /// Saves the current frame as a PNG (turned, flipped and cropped like the window shows it, as Save Current Frame does) and returns its file.
    /// `destination` nil = the Pictures folder. Never overwrites; never writes outside the home folder or a mounted volume.
    func takeSnapshot(to destination: URL?, via channel: Channel, on target: PlayerModel? = nil) async -> (ControlOutcome, URL?) {
        guard let model = target ?? playing(), model.hasMedia else { return (record("snapshot", via: channel, .nothingOpen), nil) }
        guard model.canExportFrame, !model.isAudioOnly, let source = model.url else {
            return (record("snapshot", via: channel, .refused("A snapshot needs a video from a file on this Mac.")), nil)
        }
        let target: URL
        switch SnapshotDestination.resolve(destination, title: model.title, seconds: model.displayTime, home: home) {
        case .failure(let refusal): return (record("snapshot", via: channel, .refused(refusal.reason)), nil)
        case .success(let url): target = url
        }
        let time = model.displayTime, info = model.info, kind = model.engineKind
        do {
            // The same picture Save Current Frame writes: while a 360 or 3D picture is projected, the view the window shows.
            let frame = try await model.frameForExport(url: source, info: info, engine: kind, seconds: time, wantsHDRData: false)
            guard let data = FrameExporter.pngData(model.shownFrame(frame)) else {
                return (record("snapshot", via: channel, .refused("Could not make the picture.")), nil)
            }
            try SnapshotDestination.write(data, to: target)
            return (record("snapshot", via: channel, .done("Saved a snapshot.")), target)
        } catch {
            return (record("snapshot", via: channel, .refused("Could not save the snapshot. Check that the folder can be written to.")), nil)
        }
    }
}

/// Where a snapshot from outside may go: the same freedom the Save panel gives, minus the ways a script could do damage. A PNG, in a folder that
/// exists under the home folder (not in Library, not in a hidden folder) or on a mounted volume, never over an existing file.
enum SnapshotDestination {
    static func resolve(_ requested: URL?, title: String, seconds: Double, home: String) -> Result<URL, OpenRequest.Refusal> {
        let homeURL = URL(fileURLWithPath: home)
        guard let requested else {
            let pictures = homeURL.appendingPathComponent("Pictures", isDirectory: true)
            return unique(pictures.appendingPathComponent(FrameExporter.fileName(title: title, seconds: seconds, ext: "png")))
        }
        guard requested.isFileURL else { return .failure(.init(reason: "A snapshot can only be saved to a file on this Mac.")) }
        let path = requested.path
        guard path.utf8.count <= 1024, !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(.init(reason: "That file name is not accepted."))
        }
        var url = requested.standardizedFileURL
        guard url.pathExtension.lowercased() == "png" else { return .failure(.init(reason: "Snapshots are saved as PNG files. End the name with .png.")) }
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(.init(reason: "That folder does not exist."))
        }
        let parts = folder.pathComponents
        let homeParts = homeURL.resolvingSymlinksInPath().pathComponents
        let underHome = parts.count >= homeParts.count && Array(parts.prefix(homeParts.count)) == homeParts && homeParts.count >= 3
        let onVolume = parts.count > 2 && parts[1] == "Volumes"
        let temporary = folder.path.hasPrefix(URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path)
        guard underHome || onVolume || temporary else { return .failure(.init(reason: "Snapshots can only be saved in your home folder or on a mounted disk.")) }
        if underHome, parts.count > homeParts.count, parts[homeParts.count] == "Library" { return .failure(.init(reason: "Snapshots cannot be saved in the Library folder.")) }
        if parts.dropFirst(underHome ? homeParts.count : 0).contains(where: { $0.hasPrefix(".") && $0 != "/" }) {
            return .failure(.init(reason: "Snapshots cannot be saved in a hidden folder."))
        }
        url = folder.appendingPathComponent(url.lastPathComponent)
        // lstat: a symbolic link at the target would send the write elsewhere.
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil || FileManager.default.fileExists(atPath: url.path) {
            return .failure(.init(reason: "A file with that name already exists. Choose another name."))
        }
        return .success(url)
    }

    private static func unique(_ url: URL) -> Result<URL, OpenRequest.Refusal> {
        var candidate = url
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) || (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil {
            let base = url.deletingPathExtension().lastPathComponent
            candidate = url.deletingLastPathComponent().appendingPathComponent("\(base) \(n).png")
            n += 1
            if n > 1000 { return .failure(.init(reason: "Could not find a free file name.")) }
        }
        return .success(candidate)
    }

    /// Writes a hidden file next to the target, then moves it into place only if nothing is there (a symbolic link counts as something): a failure
    /// leaves no partial file, and nothing is ever replaced.
    static func write(_ data: Data, to url: URL,
                      renameExclusive: (String, String) -> Int32 = { renamex_np($0, $1, UInt32(RENAME_EXCL)) }) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".reel-snapshot-\(UUID().uuidString.prefix(8)).tmp")
        do {
            try data.write(to: temporary, options: .withoutOverwriting)
            if renameExclusive(temporary.path, url.path) != 0 {
                // exFAT and FAT32 do not know this kind of rename. The system's move does not go over an existing file either.
                guard errno == ENOTSUP else { throw CocoaError(.fileWriteFileExists) }
                try FileManager.default.moveItem(at: temporary, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
