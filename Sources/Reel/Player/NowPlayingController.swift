import AppKit
import Foundation
import MediaPlayer

/// A transport command from outside the app: media keys, AirPods, Control Center, the Lock Screen.
enum RemoteCommand: Equatable {
    case play, pause, toggle, nextTrack, previousTrack
    case skipForward, skipBackward
    case position(Double)
    case rate(Float)
}

/// Where the Now Playing card is published. The system one is `MPNowPlayingInfoCenter`; tests use a recording fake so
/// nothing ever reaches the real system center.
@MainActor
protocol NowPlayingPublishing: AnyObject {
    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState)
    func clear()
}

/// Where remote commands arrive. The system one is `MPRemoteCommandCenter`.
@MainActor
protocol RemoteCommandSurface: AnyObject {
    /// Installs the handlers once; every command goes to `handler`.
    func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus)
    /// Which commands the front player can act on right now, and the one skip interval to offer.
    func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float])
}

@MainActor
final class SystemNowPlaying: NowPlayingPublishing {
    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = state
    }

    func clear() {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }
}

@MainActor
final class SystemRemoteCommands: RemoteCommandSurface {
    private var installed = false

    func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) {
        guard !installed else { return }
        installed = true
        let center = MPRemoteCommandCenter.shared()
        // The system calls these on the main thread.
        func route(_ command: @escaping (MPRemoteCommandEvent) -> RemoteCommand?) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
            { event in
                guard let mapped = command(event) else { return .commandFailed }
                return MainActor.assumeIsolated { handler(mapped) }
            }
        }
        for command in [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand, center.skipForwardCommand,
                        center.skipBackwardCommand, center.changePlaybackPositionCommand, center.changePlaybackRateCommand] {
            command.isEnabled = true
        }
        center.playCommand.addTarget(handler: route { _ in .play })
        center.pauseCommand.addTarget(handler: route { _ in .pause })
        center.togglePlayPauseCommand.addTarget(handler: route { _ in .toggle })
        center.nextTrackCommand.addTarget(handler: route { _ in .nextTrack })
        center.previousTrackCommand.addTarget(handler: route { _ in .previousTrack })
        center.skipForwardCommand.addTarget(handler: route { _ in .skipForward })
        center.skipBackwardCommand.addTarget(handler: route { _ in .skipBackward })
        center.changePlaybackPositionCommand.addTarget(handler: route { ($0 as? MPChangePlaybackPositionCommandEvent).map { .position($0.positionTime) } })
        center.changePlaybackRateCommand.addTarget(handler: route { ($0 as? MPChangePlaybackRateCommandEvent).map { .rate($0.playbackRate) } })
    }

    func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) {
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        center.nextTrackCommand.isEnabled = canNext
        center.previousTrackCommand.isEnabled = canPrevious
        center.changePlaybackRateCommand.supportedPlaybackRates = rates.map { NSNumber(value: $0) }
    }
}

/// Stands in for both while tests and debug flags run, so they never touch the system's Now Playing state.
@MainActor
final class NullNowPlaying: NowPlayingPublishing, RemoteCommandSurface {
    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) {}
    func clear() {}
    func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) {}
    func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) {}
}

/// Media keys, the Control Center / Lock Screen Now Playing card and AirPods controls. One player window owns them at a
/// time: the one that most recently played. Closing it clears the card.
@MainActor
final class NowPlayingController {
    static let shared: NowPlayingController = {
        if StateIsolation.isActive { let null = NullNowPlaying(); return NowPlayingController(center: null, commands: null) }
        return NowPlayingController(center: SystemNowPlaying(), commands: SystemRemoteCommands())
    }()

    private let center: NowPlayingPublishing
    private let commands: RemoteCommandSurface
    private(set) weak var owner: PlayerModel?
    private var artwork: MPMediaItemArtwork?
    private var artworkURL: URL?
    private var artworkTask: Task<Void, Never>?
    private var wakeListener: UUID?
    /// The windows last seen playing, so that only starting to play (not every refresh of a window that keeps playing) takes ownership.
    private var seenPlaying = Set<ObjectIdentifier>()
    /// The windows with a file, the one that played last at the end: when the owner is closed, the keys go to the next one. Held weakly.
    private var known: [WeakModel] = []
    private struct WeakModel { weak var model: PlayerModel? }

    init(center: NowPlayingPublishing, commands: RemoteCommandSurface) {
        self.center = center
        self.commands = commands
        commands.install { [weak self] command in self?.handle(command) ?? .noActionableNowPlayingItem }
        wakeListener = WorkspaceEventHub.shared.add(didWake: { [weak self] in
            // The system's own clock kept running through sleep; say where the player really is.
            if let owner = self?.owner { self?.update(for: owner) }
        })
    }

    isolated deinit { if let wakeListener { WorkspaceEventHub.shared.remove(wakeListener) } }

    /// A window opened a file: it owns Now Playing if no other window does.
    func attach(_ model: PlayerModel) {
        if owner == nil || owner === model { owner = model }
        if !known.contains(where: { $0.model === model }) { known.insert(WeakModel(model: model), at: 0) }
        update(for: model)
    }

    private func remember(_ model: PlayerModel) {
        if known.last?.model === model { return }
        known.removeAll { $0.model == nil || $0.model === model }
        known.append(WeakModel(model: model))
    }

    func detach(_ model: PlayerModel) {
        seenPlaying.remove(ObjectIdentifier(model))
        known.removeAll { $0.model == nil || $0.model === model }
        guard owner === model else { return }
        owner = nil
        artworkTask?.cancel()
        artwork = nil
        artworkURL = nil
        center.clear()
        // A film that stands in another window: Play on the keyboard goes on with it (without an owner the system would open Music).
        let next = known.last { $0.model?.isPlaying == true && $0.model?.hasMedia == true } ?? known.last { $0.model?.hasMedia == true }
        if let model = next?.model { owner = model; update(for: model) }
    }

    /// Publishes `model`'s state when it owns Now Playing. A window that starts playing takes ownership; a window that was
    /// already playing keeps what it has (two windows playing at once must not take the card from each other every second),
    /// unless nobody owns it.
    func update(for model: PlayerModel) {
        // The window was closed out (the playing video was taken off the list): the card must not keep showing it. A window in the middle of
        // opening the next file has no engine for a moment too, but its status is loading, so it keeps the card.
        if owner === model, !model.hasMedia, model.status == .empty { detach(model); return }
        let id = ObjectIdentifier(model)
        let playing = model.isPlaying && model.hasMedia
        let justStarted = playing && !seenPlaying.contains(id)
        if playing { seenPlaying.insert(id) } else { seenPlaying.remove(id) }
        if playing, owner !== model, justStarted || owner == nil { owner = model }
        guard owner === model, model.hasMedia else { return }
        remember(model)
        commands.configure(skipInterval: model.preferences.skipInterval, canNext: model.canOpenNext, canPrevious: model.canOpenPrevious, rates: PlayerModel.rateSteps)
        center.publish(Self.info(for: model, artwork: artworkURL == model.url ? artwork : nil), state: model.isPlaying ? .playing : .paused)
        loadArtworkIfNeeded(for: model)
    }

    /// The card's contents. Elapsed time is clamped into the file; the rate is zero while paused so the system's own
    /// clock for the card stops with the picture.
    static func info(for model: PlayerModel, artwork: MPMediaItemArtwork?) -> [String: Any] {
        let duration = model.duration.isFinite ? max(0, model.duration) : 0
        let elapsed = model.displayTime.isFinite ? max(0, duration > 0 ? min(model.displayTime, duration) : model.displayTime) : 0
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: model.title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            // A film that waits for its drive or server stands, and so does the system's clock for it.
            MPNowPlayingInfoPropertyPlaybackRate: model.isPlaying && (model.engine as? HybridEngine)?.isWaitingForSource != true ? Double(model.rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: (model.isAudioOnly ? MPNowPlayingInfoMediaType.audio : .video).rawValue,
        ]
        if let url = model.url, !url.isSourceItem { info[MPNowPlayingInfoPropertyAssetURL] = url }
        if let index = model.currentChapterIndex, model.chapters.indices.contains(index) {
            info[MPMediaItemPropertyArtist] = model.chapters[index].displayTitle(index: index)
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        if model.isAudioOnly { MusicNowPlaying.apply(to: &info, model: model) }
        return info
    }

    /// One small frame from about a tenth into the file, made off the main thread (local video files only).
    private func loadArtworkIfNeeded(for model: PlayerModel) {
        if let source = model.sourceProvider, let url = model.url { return loadArtwork(of: url, from: source, for: model) }
        guard let url = model.url, url.isFileURL, !model.isAudioOnly, model.duration > 0, artworkURL != url,
              let kind = model.engineKind, !StateIsolation.isActive else { return }
        artworkURL = url
        artwork = nil
        artworkTask?.cancel()
        let info = model.info, seconds = model.duration * 0.1
        artworkTask = Task { [weak self, weak model] in
            guard let frame = try? await FrameExporter.thumbnail(url: url, info: info, engine: kind, seconds: seconds), !Task.isCancelled else { return }
            let image = NSImage(cgImage: frame.image, size: NSSize(width: frame.image.width, height: frame.image.height))
            let made = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            guard let self, let model, self.owner === model, self.artworkURL == url else { return }
            self.artwork = made
            self.update(for: model)
        }
    }

    /// The picture of a title comes from its source.
    private func loadArtwork(of url: URL, from source: any SourceItemProvider, for model: PlayerModel) {
        guard artworkURL != url, model.duration > 0 else { return }
        artworkURL = url
        artwork = nil
        artworkTask?.cancel()
        artworkTask = Task { [weak self, weak model] in
            guard let picture = await source.artwork(url), !Task.isCancelled, let self, let model, self.owner === model, self.artworkURL == url else { return }
            let image = NSImage(cgImage: picture, size: NSSize(width: picture.width, height: picture.height))
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.update(for: model)
        }
    }

    /// Runs a command on the owning window. Returns what the system should tell the caller.
    func handle(_ command: RemoteCommand) -> MPRemoteCommandHandlerStatus {
        let transport = switch command { case .play, .pause, .toggle: true; default: false }
        guard let model = owner, transport ? model.canPlayPause : model.hasMedia else { return .noActionableNowPlayingItem }
        switch command {
        case .play: model.play()
        case .pause: model.pause()
        case .toggle: model.togglePlayPause()
        case .nextTrack:
            guard model.canOpenNext else { return .noActionableNowPlayingItem }
            model.openNext()
        case .previousTrack:
            guard model.canOpenPrevious else { return .noActionableNowPlayingItem }
            model.openPrevious()
        case .skipForward: model.skipForward()
        case .skipBackward: model.skipBackward()
        case .position(let seconds):
            guard seconds.isFinite else { return .commandFailed }
            model.seek(to: seconds)
        case .rate(let rate):
            guard rate.isFinite, rate > 0 else { return .commandFailed }
            model.rate = rate
        }
        update(for: model)
        return .success
    }
}
