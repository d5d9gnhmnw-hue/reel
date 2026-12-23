import Foundation
import SwiftUI

/// Casting from one window: the devices found, the connection, and what the device reports. Starts the stream first (a Chromecast fetches it
/// over the network like any other viewer) and stops it again when casting stops.
@MainActor
@Observable
final class CastWindowState {
    enum Phase: Equatable { case idle, connecting, casting }

    private(set) var devices: [CastDevice] = []
    /// macOS keeps the local network from Reel (or its question is still open).
    var isNetworkRefused = false
    var selectedID = ""
    private(set) var phase: Phase = .idle
    private(set) var failure: String?
    private(set) var playerText = ""
    private(set) var isPaused = false
    var volume = 1.0
    /// Where the stream began in the file, where the Chromecast is now (file seconds), and how long the file is (0 for a live source: no timeline).
    private(set) var streamStart = 0.0
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private var isRestarting = false
    private var client: CastClient?
    private let discovery = CastDiscovery()
    private var startedTheStream = false
    /// The window's stream state: when casting ends for any reason (a refusal, a lost connection) the stream casting started goes with it.
    weak var owner: StreamWindowState?
    /// The file the Chromecast is playing (the window's file at first, then the queue's next ones) and what follows it.
    private(set) var castingURL: URL?
    private var queue: CastQueue?
    /// "Continue with the next playlist items" in the sheet.
    var continuesWithPlaylist = true
    /// What is on the receiver after this one, for the sheet ("Next: Episode 2.mkv"); empty when nothing follows.
    private(set) var upNextText = ""
    /// A plain sentence when the receiver model is known not to play the file as it is (the sheet shows it; the video is converted then).
    private(set) var compatibilityNote = ""
    /// Bumped on every stop and every advance, so a step that was waiting when casting stopped or moved on can tell and give up.
    private var generation = 0
    private var isAdvancing = false
    /// The receiver last said it was playing, paused or loading (not idle).
    private var receiverBusy = false
    /// The stream held back while the receiver is paused.
    private weak var heldStream: StreamSession?
    private func hold(_ on: Bool) {
        // A stream that has no piece yet is not held: it would never make the one the receiver is waiting for.
        if on { guard let session = owner?.session, session.store.segmentCount > 0 else { return }; heldStream = session; session.setHeld(true) } else { heldStream?.setHeld(false); heldStream = nil }
    }
    var receiverIsInTheStream: Bool { phase == .casting && receiverBusy }
    /// The stream learned more about its file's length (a recording whose clock jumps). A live source keeps having none.
    func sourceLengthChanged(_ seconds: Double) {
        if isActive, duration > 0, seconds > 0 { duration = seconds }
    }

    var selectedDevice: CastDevice? { devices.first { $0.id == selectedID } }
    var isActive: Bool { phase != .idle }
    /// The position can be moved while casting a file.
    var canSeek: Bool { phase == .casting && duration > 0 && !isRestarting && !isAdvancing }
    /// "1:05 / 42:10", or a plain reason when the source has no timeline.
    var positionText: String {
        duration > 0 ? "\(TimeFormatting.clock(position)) / \(TimeFormatting.clock(duration))" : (phase == .casting ? "Live" : "--:-- / --:--")
    }
    var deviceName: String { selectedDevice?.name ?? "Chromecast" }

    func startDiscovery() {
        discovery.onChange = { [weak self] list in Task { @MainActor in self?.apply(list) } }
        discovery.onRefusal = { [weak self] refused in Task { @MainActor in self?.isNetworkRefused = refused } }
        discovery.start()
    }

    func stopDiscovery() { discovery.stop() }

    func apply(_ list: [CastDevice]) {
        // A new search finds the devices one by one: the chosen one stays listed until the person picks another.
        if let own = selectedDevice, !list.contains(where: { $0.id == own.id }) { devices = list + [own]; return }
        devices = list
        if !list.contains(where: { $0.id == selectedID }) { selectedID = list.first?.id ?? "" }
    }

    /// `makeClient` is replaced in tests.
    var makeClient: (CastDevice) -> CastClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint)) }

    func cast(model: PlayerModel) async {
        guard phase == .idle, let device = selectedDevice else { failure = devices.isEmpty ? "No Chromecast found yet." : nil; return }
        failure = nil
        let stream = model.streamState
        if let choice = stream.choices.first(where: { $0.address == stream.selectedAddress }), choice.isLoopback {
            failure = "Share on your network address, not this Mac only, so the Chromecast can reach the stream."
            return
        }
        generation += 1
        compatibilityNote = ""
        stream.receiverProfile = nil
        if model.live == nil, let info = model.info, let profile = CastReceiverProfile.profile(model: device.model) {
            let verdict = profile.assess(info)
            if verdict.refuses { failure = verdict.warning; return }
            if let warning = verdict.warning { compatibilityNote = warning }
            stream.receiverProfile = profile
        }
        phase = .connecting
        let token = generation
        playerText = "Preparing the stream for \(device.name)"
        castingURL = model.live == nil ? model.url : nil
        queue = castingURL.map { CastQueue(first: $0, playlist: model.playlist) }
        playlistProvider = { [weak model] in model?.playlist ?? Playlist() }
        modelForQueue = model
        refreshUpNext()
        duration = model.live == nil && model.hasTimeline ? model.duration : 0
        position = model.currentTime
        streamStart = model.currentTime
        if !stream.isActive {
            await stream.start(model: model)
            startedTheStream = stream.isActive
            guard stream.isActive else { if token == generation { phase = .idle; failure = stream.failure; stream.receiverProfile = nil }; return }
        }
        let ready = await stream.firstPieceReady()
        // Stopped while the stream was being prepared.
        guard token == generation, phase == .connecting else {
            if startedTheStream, phase == .idle { startedTheStream = false; stream.stopSession() }
            return
        }
        guard ready else { failure = stream.failure ?? "The stream did not start."; stop(streamState: stream); return }
        streamStart = stream.session?.startAt ?? streamStart
        position = streamStart
        guard let playlist = stream.session?.server.playlistURL else { phase = .idle; failure = "The stream did not start."; return }
        let client = makeClient(device)
        self.client = client
        client.onUpdate = { [weak self] _, media, error in
            Task { @MainActor in self?.update(media: media, error: error) }
        }
        // Stop can be pressed during any of these waits: then nothing more is sent, nothing is shown and a cast started since is left alone.
        do {
            try await client.connect()
            guard token == generation else { client.close(); return }
            try await client.launch()
            guard token == generation else { client.stopAndClose(); return }
            // The slider starts where the device is, so that the first touch does not make it jump.
            if let level = client.receiver.volume { volume = level }
            try await client.load(url: playlist, live: true)
            guard token == generation else { client.close(); return }
            phase = .casting
            receiverBusy = true
            playerText = "Playing on \(device.name)"
        } catch {
            guard token == generation else { return }
            failure = error.localizedDescription
            stop()
        }
    }

    /// The warning for the chosen device and the open file, before anything is sent (the sheet shows it next to the Cast button).
    func previewNote(model: PlayerModel) -> String {
        if isNetworkRefused, devices.isEmpty { return "No Chromecast can be found while Reel is turned off in System Settings ▸ Privacy & Security ▸ Local Network." }
        if !compatibilityNote.isEmpty, isActive { return compatibilityNote }
        guard model.live == nil, let info = model.info, let device = selectedDevice, let profile = CastReceiverProfile.profile(model: device.model) else { return "" }
        return profile.assess(info).warning ?? ""
    }

    private var playlistProvider: () -> Playlist = { Playlist() }
    private weak var modelForQueue: PlayerModel?

    private func refreshUpNext() {
        guard continuesWithPlaylist, var copy = queue, let list = Optional(playlistProvider()) else { upNextText = ""; return }
        upNextText = copy.next(in: list).map { "Next: \($0.lastPathComponent)" } ?? ""
    }

    /// The receiver finished the file: send the next playlist item to it. Every wait re-checks that casting was not stopped (or moved on) meanwhile.
    func advanceQueue() async {
        guard phase == .casting, continuesWithPlaylist, !isAdvancing, !isRestarting, var q = queue, let model = modelForQueue, client != nil else { return }
        let token = generation
        guard var next = q.next(in: playlistProvider()) else { playerText = "Finished on \(deviceName)"; upNextText = ""; return }
        isAdvancing = true
        defer { isAdvancing = false }
        let stream = model.streamState
        var ready = false
        while true {
            playerText = "Loading \(next.lastPathComponent) on \(deviceName)"
            stream.stopSession(keepingCast: true)
            await stream.start(model: model, startAt: 0, file: next)
            if stream.isActive { ready = await stream.firstPieceReady() }
            // A file this receiver cannot play at all (a video on a speaker) is passed over.
            guard stream.refusedByReceiver, token == generation, phase == .casting else { break }
            guard let following = q.next(in: playlistProvider()) else { queue = q; playerText = "Finished on \(deviceName)"; upNextText = ""; return }
            next = following
        }
        guard token == generation, phase == .casting, let client else {
            // Casting stopped while the next stream was being made: nothing may keep running.
            if stream.isActive, phase == .idle { stream.stopSession(keepingCast: true) }
            return
        }
        guard ready, stream.isActive, let playlist = stream.session?.server.playlistURL else {
            failure = stream.failure ?? "The next stream did not start."
            stop(streamState: stream)
            return
        }
        queue = q
        compatibilityNote = stream.receiverNote
        castingURL = next
        streamStart = 0
        position = 0
        duration = stream.sourceDuration
        do {
            try await client.load(url: playlist, live: true)
            guard token == generation, phase == .casting else { return }
            playerText = "Playing on \(deviceName)"
            refreshUpNext()
        } catch {
            guard token == generation else { return }
            failure = error.localizedDescription
            stop(streamState: stream)
        }
    }

    private func update(media: CastMediaStatus, error: CastError?) {
        guard phase != .idle else { return }
        if let error { failure = error.localizedDescription; stop(); return }
        if let time = media.currentTime, media.state != .idle, !isRestarting { position = min(duration > 0 ? duration : .infinity, streamStart + max(0, time)) }
        switch media.state {
        case .paused: receiverBusy = true; if !isRestarting, !isAdvancing { hold(true) }
        case .playing, .buffering: receiverBusy = true; hold(false)
        case .idle: if media.idleReason != nil { receiverBusy = false; hold(false) }
        case .unknown: break
        }
        switch media.state {
        case .playing: isPaused = false; playerText = "Playing on \(deviceName)"
        case .paused: isPaused = true; playerText = "Paused on \(deviceName)"
        case .buffering: playerText = "Loading on \(deviceName)"
        case .idle:
            if media.idleReason == "ERROR", !isPaused, !isRestarting, !isAdvancing {
                failure = "\(deviceName) could not play this stream."
                stop()
                return
            }
            if media.idleReason != nil {
                playerText = "Finished on \(deviceName)"
                if media.idleReason == "FINISHED", continuesWithPlaylist, !isRestarting { Task { await advanceQueue() } }
            }
        case .unknown: break
        }
    }

    func togglePause() {
        // A receiver that gave up on a long pause has nothing to resume: the stream starts again where it was paused.
        if isPaused, !receiverBusy, canSeek, let model = modelForQueue {
            isPaused = false
            Task { await seek(to: position, model: model, newStream: true) }
            return
        }
        if isPaused { client?.play() } else { client?.pause() }
    }
    func setVolume(_ level: Double) { volume = level; client?.setVolume(level) }

    /// Moves the Chromecast to `seconds` of the file. A spot the stream still holds (the last 30 s or so it made) is one SEEK message; any other spot
    /// starts a new stream there and loads it, because a stream only has what it has made.
    func seek(to seconds: Double, model: PlayerModel, newStream: Bool = false) async {
        guard canSeek, let client else { return }
        let target = min(max(0, seconds), max(0, duration - 0.5))
        let stream = model.streamState
        if let session = stream.session {
            let relative = target - streamStart
            if !newStream, session.canSeekInside(relative) {
                position = target
                client.seek(to: relative)
                return
            }
        }
        isRestarting = true
        defer { isRestarting = false }
        position = target
        playerText = "Moving on \(deviceName)"
        stream.stopSession(keepingCast: true)
        let token = generation
        await stream.start(model: model, startAt: target, file: castingURL)
        var ready = false
        if stream.isActive, token == generation { ready = await stream.firstPieceReady() }
        guard token == generation, phase == .casting else {
            // Casting stopped while the new stream was being prepared: nothing may keep running.
            if token != generation, stream.isActive, phase == .idle { stream.stopSession(keepingCast: true) }
            return
        }
        guard ready, stream.isActive, let playlist = stream.session?.server.playlistURL else { failure = stream.failure ?? "The stream did not restart."; stop(); return }
        compatibilityNote = stream.receiverNote
        streamStart = stream.session?.startAt ?? target
        do { try await client.load(url: playlist, live: true) } catch { guard token == generation else { return }; failure = error.localizedDescription; stop() }
    }

    /// Stops the receiver app, closes the connection and, if casting turned the stream on, turns it off.
    func stop(streamState: StreamWindowState? = nil) {
        let client = self.client
        self.client = nil
        generation += 1
        queue = nil
        castingURL = nil
        upNextText = ""
        modelForQueue = nil
        phase = .idle
        (streamState ?? owner)?.receiverProfile = nil
        receiverBusy = false
        hold(false)
        playerText = ""
        isPaused = false
        client?.onUpdate = nil
        client?.stopAndClose()
        if startedTheStream { startedTheStream = false; (streamState ?? owner)?.stopSession() }
    }
}
