import Foundation
import SwiftUI

/// Sending the playing item to a DLNA renderer from one window. The stream is the existing one: it starts only when the owner presses the button
/// (random port, secret path, the chosen address), is the only thing the renderer is given, and stops when sending stops. No search runs and
/// nothing listens until then.
@MainActor
@Observable
final class DLNAWindowState {
    enum Phase: Equatable { case idle, connecting, playing }

    private(set) var devices: [DLNARenderer] = []
    var selectedID = ""
    private(set) var phase: Phase = .idle
    private(set) var failure: String?
    private(set) var playerText = ""
    private(set) var isPaused = false
    private(set) var isSearching = false
    private(set) var streamStart = 0.0
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private var isRestarting = false
    /// The TV has said "playing" about the address it has now.
    private var sawPlaying = false
    private var client: AVTransportClient?
    private var poller: Task<Void, Never>?
    private var startedTheStream = false
    private var generation = 0
    /// The TV last said it was playing, paused or loading.
    private var receiverBusy = false
    /// The stream held back while the TV is paused.
    private weak var heldStream: StreamSession?
    private func hold(_ stream: StreamSession?) {
        // A stream that has no piece yet is not held: it would never make the one the TV is waiting for.
        guard let stream, stream.store.segmentCount > 0 else { return }
        if heldStream !== stream { heldStream?.setHeld(false); heldStream = stream }
        stream.setHeld(true)
    }
    private func release() { heldStream?.setHeld(false); heldStream = nil }
    var receiverIsInTheStream: Bool { phase == .playing && receiverBusy }
    /// As for a Chromecast: the recording was read through while the TV plays it.
    func sourceLengthChanged(_ seconds: Double) {
        if isActive, duration > 0, seconds > 0 { duration = seconds }
    }
    /// Polls that failed one after another; the renderer is gone after `silenceLimit`.
    private var silent = 0
    static let silenceLimit = 3
    var pollInterval: Duration = .seconds(1)

    var selectedDevice: DLNARenderer? { devices.first { $0.id == selectedID } }
    var isActive: Bool { phase != .idle }
    var canSeek: Bool { phase == .playing && duration > 0 && !isRestarting }
    var deviceName: String { selectedDevice?.name ?? "the TV" }
    var positionText: String { duration > 0 ? "\(TimeFormatting.clock(position)) / \(TimeFormatting.clock(duration))" : (phase == .playing ? "Live" : "--:-- / --:--") }
    /// One line for the statistics panel while sending; no address, no secret.
    var statisticsText: String? { phase == .idle ? nil : "\(deviceName) · \(isPaused ? "paused" : phase == .connecting ? "connecting" : "playing")" }

    /// `discover` and `makeClient` are replaced in tests.
    var discover: () async -> [DLNARenderer] = { await DLNARenderer.discover() }
    var makeClient: (DLNARenderer) -> AVTransportClient = { AVTransportClient(controlURL: $0.controlURL, renderer: $0.location) }

    func search() async {
        guard !isSearching, !isActive else { return }
        isSearching = true
        defer { isSearching = false }
        apply(await discover())
    }

    func apply(_ list: [DLNARenderer]) {
        devices = list
        if !list.contains(where: { $0.id == selectedID }) { selectedID = list.first?.id ?? "" }
    }

    func send(model: PlayerModel) async {
        guard phase == .idle, let device = selectedDevice else { failure = devices.isEmpty ? "No TV found yet. Press Search." : nil; return }
        failure = nil
        let stream = model.streamState
        if model.live != nil { failure = "A live source cannot be sent to a TV yet."; return }
        if let choice = stream.choices.first(where: { $0.address == stream.selectedAddress }), choice.isLoopback {
            failure = "Share on your network address, not this Mac only, so the TV can reach the stream."
            return
        }
        guard !stream.cast.isActive else { failure = "Stop casting to the Chromecast first."; return }
        generation += 1
        let token = generation
        phase = .connecting
        silent = 0
        duration = model.hasTimeline ? model.duration : 0
        position = model.currentTime
        streamStart = model.currentTime
        if !stream.isActive {
            await stream.start(model: model)
            startedTheStream = stream.isActive
            guard stream.isActive else { if token == generation { phase = .idle; failure = stream.failure }; return }
        }
        playerText = "Preparing the stream for \(device.name)"
        var ready = false
        if token == generation, phase == .connecting { ready = await stream.firstPieceReady() }
        guard token == generation, phase == .connecting else { if startedTheStream, phase == .idle { startedTheStream = false; stream.stopSession() }; return }
        guard ready else { failure = stream.failure ?? "The stream did not start."; stop(streamState: stream); return }
        streamStart = stream.session?.startAt ?? streamStart
        position = streamStart
        guard let playlist = stream.session?.server.playlistURL else { phase = .idle; failure = "The stream did not start."; return }
        let client = makeClient(device)
        self.client = client
        do {
            try await client.setURI(playlist, title: model.url?.deletingPathExtension().lastPathComponent ?? "Reel")
            guard token == generation else { return }
            try await client.play()
            guard token == generation, phase == .connecting else { return }
            phase = .playing
            receiverBusy = true
            playerText = "Playing on \(device.name)"
            startPolling(token: token, stream: stream)
        } catch {
            guard token == generation else { return }
            failure = Self.message(error)
            stop(streamState: stream)
        }
    }

    static func message(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? "The TV did not accept the stream." }

    private func startPolling(token: Int, stream: StreamWindowState) {
        poller?.cancel()
        sawPlaying = false
        poller = Task { [weak self] in
            var stoppedPolls = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.pollInterval ?? .seconds(1))
                guard let self, token == self.generation, let client = self.client, self.phase == .playing else { return }
                do {
                    let restarting = self.isRestarting
                    let info = try await client.transportInfo()
                    let pos = try? await client.positionInfo()
                    guard token == self.generation, self.phase == .playing else { return }
                    self.silent = 0
                    // An answer from the middle of a move may be about either address.
                    let moved = restarting || self.isRestarting
                    if let t = pos?.position, !self.isRestarting { self.position = min(self.duration > 0 ? self.duration : .infinity, self.streamStart + t) }
                    switch info.state {
                    // Not while a new stream is being given to the TV: it still says "paused" about the old one.
                    case "PAUSED_PLAYBACK": self.receiverBusy = true; if !self.isRestarting { self.hold(stream.session) }
                    case "PLAYING": self.receiverBusy = true; self.release()
                    // Loading means it is waiting for pieces.
                    case "TRANSITIONING": self.receiverBusy = true; self.release()
                    case "STOPPED", "NO_MEDIA_PRESENT": self.receiverBusy = false; self.release()
                    default: break
                    }
                    switch info.state {
                    case "PLAYING": if !moved { self.sawPlaying = true }; stoppedPolls = 0; self.isPaused = false; self.playerText = "Playing on \(self.deviceName)"
                    case "PAUSED_PLAYBACK": self.isPaused = true; self.playerText = "Paused on \(self.deviceName)"
                    case "TRANSITIONING": stoppedPolls = 0; self.playerText = "Loading on \(self.deviceName)"
                    case "STOPPED", "NO_MEDIA_PRESENT":
                        if self.sawPlaying, !moved {
                            self.playerText = "Finished on \(self.deviceName)"
                            self.stop(streamState: stream)
                            return
                        }
                        // It took the address and then did not play it: a TV that cannot play this kind of stream.
                        if !self.sawPlaying, !moved {
                            stoppedPolls += 1
                            if stoppedPolls >= 10 || (stoppedPolls > 1 && info.status == "ERROR_OCCURRED") {
                                self.failure = "\(self.deviceName) did not play the stream."
                                self.stop(streamState: stream)
                                return
                            }
                        }
                    default: break
                    }
                } catch {
                    guard token == self.generation, self.phase == .playing else { return }
                    self.silent += 1
                    if self.silent >= Self.silenceLimit {
                        self.failure = "\(self.deviceName) stopped answering, so sending ended."
                        self.stop(streamState: stream)
                        return
                    }
                }
            }
        }
    }

    func togglePause() {
        guard let client, phase == .playing else { return }
        let pausing = !isPaused
        Task { [weak self] in
            do { if pausing { try await client.pause() } else { try await client.play() } }
            catch { self?.failure = Self.message(error) }
        }
    }

    /// Moves the TV to `seconds` of the file: one Seek inside what the stream still holds, otherwise a new stream from there.
    func seek(to seconds: Double, model: PlayerModel) async {
        guard canSeek, let client else { return }
        let target = min(max(0, seconds), max(0, duration - 0.5))
        let stream = model.streamState
        if let session = stream.session {
            let relative = target - streamStart
            if session.canSeekInside(relative) {
                position = target
                do { try await client.seek(to: relative) } catch { failure = Self.message(error) }
                return
            }
        }
        isRestarting = true
        defer { isRestarting = false }
        sawPlaying = false
        let token = generation
        position = target
        playerText = "Moving on \(deviceName)"
        stream.stopSession(keepingCast: true)
        await stream.start(model: model, startAt: target)
        var ready = false
        if stream.isActive, token == generation { ready = await stream.firstPieceReady() }
        guard token == generation, phase == .playing else { if token != generation, stream.isActive, phase == .idle { stream.stopSession(keepingCast: true) }; return }
        guard ready, stream.isActive, let playlist = stream.session?.server.playlistURL else { failure = stream.failure ?? "The stream did not restart."; stop(streamState: stream); return }
        streamStart = stream.session?.startAt ?? target
        do {
            try await client.setURI(playlist, title: model.url?.deletingPathExtension().lastPathComponent ?? "Reel")
            guard token == generation else { return }
            try await client.play()
        } catch { guard token == generation else { return }; failure = Self.message(error); stop(streamState: stream) }
    }

    /// Tells the TV to stop (once, best effort), closes the connection and, if sending turned the stream on, turns it off.
    func stop(streamState: StreamWindowState? = nil) {
        generation += 1
        poller?.cancel()
        poller = nil
        let client = self.client
        self.client = nil
        phase = .idle
        receiverBusy = false
        release()
        playerText = ""
        isPaused = false
        silent = 0
        if let client {
            client.requestTimeout = 2
            Task.detached { try? await client.stop(); client.close() }
        }
        if startedTheStream { startedTheStream = false; streamState?.stopSession() }
    }
}
