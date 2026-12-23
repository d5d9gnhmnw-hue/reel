import AppIntents
import Foundation
import UniformTypeIdentifiers

// Shortcuts, Siri and Spotlight actions. Each one is a thin wrapper: it calls `ExternalControl`, which makes the same `PlayerModel` call the menu
// does, on the front player window, and says plainly when nothing is open (the intent throws that message, so Shortcuts shows it).

/// An error whose text Shortcuts and Siri show as is.
struct ReelIntentError: Error, CustomLocalizedStringResourceConvertible {
    let text: String
    var localizedStringResource: LocalizedStringResource { "\(text)" }
}

@MainActor
private func finish(_ outcome: ControlOutcome) throws -> some IntentResult & ProvidesDialog {
    guard outcome.succeeded else { throw ReelIntentError(text: outcome.message) }
    let dialog: IntentDialog = "\(outcome.message)"
    return .result(dialog: dialog)
}

// MARK: - Open

struct OpenInReelIntent: AppIntent {
    static let title: LocalizedStringResource = "Open File or Address in Reel"
    static let description = IntentDescription("Plays a video or audio file, or a web or stream address, in Reel.")
    static let openAppWhenRun = false

    @Parameter(title: "File", supportedContentTypes: [.movie, .audio, .data])
    var file: IntentFile?

    @Parameter(title: "Address or Path", description: "A web or stream address, or the full path of a file.")
    var address: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$file) or \(\.$address) in Reel")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let control = ExternalControl.shared
        if let file {
            guard let url = file.fileURL else {
                throw ReelIntentError(text: "Reel needs a file on disk. Save the file first, then open it.")
            }
            return try finish(control.open(file: url, via: .shortcuts))
        }
        if let address, !address.isEmpty { return try finish(control.open(address, policy: .automation, via: .shortcuts)) }
        throw ReelIntentError(text: "Choose a file or enter an address to open.")
    }
}

// MARK: - Transport

enum PlayPauseAction: String, AppEnum {
    case toggle, play, pause
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Play or Pause"
    static let caseDisplayRepresentations: [PlayPauseAction: DisplayRepresentation] = [
        .toggle: "Toggle", .play: "Play", .pause: "Pause",
    ]
}

struct PlayPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Play or Pause Reel"
    static let description = IntentDescription("Plays, pauses or toggles the video in the front Reel window.")
    static let openAppWhenRun = false

    @Parameter(title: "Action", default: .toggle)
    var action: PlayPauseAction

    static var parameterSummary: some ParameterSummary { Summary("\(\.$action) in Reel") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let control = ExternalControl.shared
        switch action {
        case .toggle: return try finish(control.playPause(via: .shortcuts))
        case .play: return try finish(control.play(via: .shortcuts))
        case .pause: return try finish(control.pause(via: .shortcuts))
        }
    }
}

struct SeekToTimeIntent: AppIntent {
    static let title: LocalizedStringResource = "Seek to Time in Reel"
    static let description = IntentDescription("Jumps to a time in the video: 1:23:45, 90 seconds, or +30 and -30 from where it is.")
    static let openAppWhenRun = false

    @Parameter(title: "Time", description: "For example 1:23:45, 83:45, 90, 1h23m, +30 or -1:00.")
    var time: String

    static var parameterSummary: some ParameterSummary { Summary("Go to \(\.$time) in Reel") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try finish(ExternalControl.shared.seek(toText: time, via: .shortcuts))
    }
}

struct SkipForwardIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Forward in Reel"
    static let description = IntentDescription("Skips ahead by the Skip Interval from Settings, or by the seconds you give.")
    static let openAppWhenRun = false

    @Parameter(title: "Seconds", description: "Leave empty for the interval in Settings.", inclusiveRange: (1, 36000))
    var seconds: Int?

    static var parameterSummary: some ParameterSummary { Summary("Skip forward \(\.$seconds) seconds in Reel") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let control = ExternalControl.shared
        if let seconds { return try finish(control.skip(by: Double(seconds), via: .shortcuts)) }
        return try finish(control.skip(forward: true, via: .shortcuts))
    }
}

struct SkipBackIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Back in Reel"
    static let description = IntentDescription("Skips back by the Skip Interval from Settings, or by the seconds you give.")
    static let openAppWhenRun = false

    @Parameter(title: "Seconds", description: "Leave empty for the interval in Settings.", inclusiveRange: (1, 36000))
    var seconds: Int?

    static var parameterSummary: some ParameterSummary { Summary("Skip back \(\.$seconds) seconds in Reel") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let control = ExternalControl.shared
        if let seconds { return try finish(control.skip(by: -Double(seconds), via: .shortcuts)) }
        return try finish(control.skip(forward: false, via: .shortcuts))
    }
}

struct NextItemIntent: AppIntent {
    static let title: LocalizedStringResource = "Next in Reel"
    static let description = IntentDescription("Plays the next item of the playlist, or the next file in the folder.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try finish(ExternalControl.shared.playlistStep(forward: true, via: .shortcuts))
    }
}

struct PreviousItemIntent: AppIntent {
    static let title: LocalizedStringResource = "Previous in Reel"
    static let description = IntentDescription("Plays the previous item of the playlist, or the previous file in the folder.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try finish(ExternalControl.shared.playlistStep(forward: false, via: .shortcuts))
    }
}

// MARK: - Sound, speed, window

struct SetVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Reel Volume"
    static let description = IntentDescription("Sets the volume of the front Reel window, from 0 to 200 percent.")
    static let openAppWhenRun = false

    @Parameter(title: "Volume", description: "Percent: 100 is normal, up to 200.", inclusiveRange: (0, 200))
    var percent: Int

    static var parameterSummary: some ParameterSummary { Summary("Set Reel volume to \(\.$percent) percent") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try finish(ExternalControl.shared.setVolume(percent: Double(percent), via: .shortcuts))
    }
}

struct SetPlaybackSpeedIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Reel Playback Speed"
    static let description = IntentDescription("Sets the speed of the front Reel window, from 0.25 to 4 times.")
    static let openAppWhenRun = false

    @Parameter(title: "Speed", description: "1 is normal speed.", default: 1, inclusiveRange: (0.25, 4))
    var speed: Double

    static var parameterSummary: some ParameterSummary { Summary("Set Reel speed to \(\.$speed) times") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try finish(ExternalControl.shared.setRate(speed, via: .shortcuts))
    }
}

struct ToggleFullScreenIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Reel Full Screen"
    static let description = IntentDescription("Enters or leaves full screen in the front Reel window.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try finish(ExternalControl.shared.setFullScreen(nil, via: .shortcuts))
    }
}

// MARK: - Playlist

struct AddToPlaylistIntent: AppIntent {
    static let title: LocalizedStringResource = "Add to Reel Playlist"
    static let description = IntentDescription("Adds files to the playlist of the front Reel window. With nothing playing, the first one starts.")
    static let openAppWhenRun = false

    @Parameter(title: "Files", supportedContentTypes: [.movie, .audio, .data])
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary { Summary("Add \(\.$files) to the Reel playlist") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let paths = files.compactMap { $0.fileURL?.path }
        guard !paths.isEmpty else { throw ReelIntentError(text: "Reel needs files on disk. Save them first, then add them.") }
        return try finish(ExternalControl.shared.addToPlaylist(paths, via: .shortcuts))
    }
}

// MARK: - Snapshot

struct TakeSnapshotIntent: AppIntent {
    static let title: LocalizedStringResource = "Take Snapshot in Reel"
    static let description = IntentDescription("Saves the current picture as a PNG image and returns the image file.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        .result(value: try await Self.snapshotFile())
    }

    /// The snapshot as a file for Shortcuts (separate from `perform` so a test can run it without the App Intents runtime).
    @MainActor
    static func snapshotFile() async throws -> IntentFile {
        // The file goes to a private scratch folder; the action returns it and Shortcuts decides what to do with it.
        // A folder of its own per snapshot: two snapshots of the same moment (a Shortcut that runs twice) must not collide, and nothing is ever overwritten.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Reel Snapshots", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let title = ExternalControl.shared.playing()?.title ?? "Snapshot"
        let name = FrameExporter.fileName(title: title, seconds: ExternalControl.shared.playing()?.displayTime ?? 0, ext: "png")
        let (outcome, url) = await ExternalControl.shared.takeSnapshot(to: folder.appendingPathComponent(name), via: .shortcuts)
        guard outcome.succeeded, let url else { throw ReelIntentError(text: outcome.message) }
        var file = IntentFile(fileURL: url, filename: url.lastPathComponent, type: .png)
        file.removedOnCompletion = true
        return file
    }
}

// MARK: - Now playing

/// What is playing, for Shortcuts to read. A stream shows its title or host, never its address.
struct NowPlayingEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Now Playing in Reel"
    static let defaultQuery = NowPlayingQuery()

    var id: String

    @Property(title: "Title") var title: String
    @Property(title: "Position (seconds)") var position: Double
    @Property(title: "Duration (seconds)") var duration: Double
    @Property(title: "Is Playing") var isPlaying: Bool
    @Property(title: "File") var fileURL: URL?

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }

    init(id: String, snapshot: NowPlayingSnapshot) {
        self.id = id
        title = snapshot.title
        position = snapshot.position
        duration = snapshot.duration
        isPlaying = snapshot.isPlaying
        fileURL = snapshot.fileURL
    }
}

struct NowPlayingQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [NowPlayingEntity] {
        try await suggestedEntities().filter { identifiers.contains($0.id) }
    }

    @MainActor
    func suggestedEntities() async throws -> [NowPlayingEntity] {
        guard let model = ExternalControl.shared.playing() else { return [] }
        return [NowPlayingEntity(id: model.id.uuidString, snapshot: ExternalControl.snapshot(of: model))]
    }
}

struct GetNowPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Now Playing in Reel"
    static let description = IntentDescription("Returns the title, position, duration and file of what the front Reel window is playing.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<NowPlayingEntity> {
        let control = ExternalControl.shared
        guard let model = control.playing() else {
            control.record("now playing", via: .shortcuts, .nothingOpen)
            throw ReelIntentError(text: ControlOutcome.nothingOpenMessage)
        }
        control.record("now playing", via: .shortcuts, .done("Read what is playing."))
        return .result(value: NowPlayingEntity(id: model.id.uuidString, snapshot: ExternalControl.snapshot(of: model)))
    }
}

// MARK: - Shortcuts app and Siri

struct ReelShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayPauseIntent(), phrases: ["Play or pause \(.applicationName)", "Pause \(.applicationName)", "Resume \(.applicationName)"],
                    shortTitle: "Play or Pause", systemImageName: "playpause.fill")
        AppShortcut(intent: SkipForwardIntent(), phrases: ["Skip forward in \(.applicationName)"], shortTitle: "Skip Forward", systemImageName: "goforward")
        AppShortcut(intent: SkipBackIntent(), phrases: ["Skip back in \(.applicationName)"], shortTitle: "Skip Back", systemImageName: "gobackward")
        AppShortcut(intent: NextItemIntent(), phrases: ["Next in \(.applicationName)"], shortTitle: "Next", systemImageName: "forward.end.fill")
        AppShortcut(intent: PreviousItemIntent(), phrases: ["Previous in \(.applicationName)"], shortTitle: "Previous", systemImageName: "backward.end.fill")
        AppShortcut(intent: TakeSnapshotIntent(), phrases: ["Take a snapshot in \(.applicationName)"], shortTitle: "Take Snapshot", systemImageName: "camera.viewfinder")
        AppShortcut(intent: ToggleFullScreenIntent(), phrases: ["Toggle full screen in \(.applicationName)"], shortTitle: "Full Screen", systemImageName: "arrow.up.left.and.arrow.down.right")
        AppShortcut(intent: GetNowPlayingIntent(), phrases: ["What is playing in \(.applicationName)"], shortTitle: "Now Playing", systemImageName: "music.note.tv")
        AppShortcut(intent: SetVolumeIntent(), phrases: ["Set the volume in \(.applicationName)"], shortTitle: "Set Volume", systemImageName: "speaker.wave.2.fill")
        AppShortcut(intent: OpenInReelIntent(), phrases: ["Open a video in \(.applicationName)"], shortTitle: "Open", systemImageName: "folder")
    }
}

/// The intents this build carries, for `--control-report` and the tests.
enum ReelIntentCatalog {
    static let titles: [String] = [
        "Open File or Address in Reel", "Play or Pause Reel", "Seek to Time in Reel", "Skip Forward in Reel", "Skip Back in Reel",
        "Next in Reel", "Previous in Reel", "Set Reel Volume", "Set Reel Playback Speed", "Take Snapshot in Reel",
        "Get Now Playing in Reel", "Add to Reel Playlist", "Toggle Reel Full Screen",
    ]
    static let shortcutPhraseCount = ReelShortcuts.appShortcuts.count
}
