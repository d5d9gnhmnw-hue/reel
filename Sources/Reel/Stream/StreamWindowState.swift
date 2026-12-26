import Foundation
import SwiftUI

/// Everything one window knows about its stream: off until the owner starts it, on only while `session` exists.
@MainActor
@Observable
final class StreamWindowState {
    enum Phase: Equatable {
        case off
        case starting
        case active
        /// The file ended; the last segments stay reachable for a short while.
        case finishing
    }

    private(set) var phase: Phase = .off
    private(set) var viewerText = "no viewers yet"
    private(set) var statusText = ""
    private(set) var failure: String?
    private(set) var addressText = ""
    private(set) var stats = StreamProductionStats()
    private(set) var session: StreamSession? {
        // The Mac stays awake while the stream is up, for a watcher at the web address as for a Chromecast or TV.
        didSet { awake = session == nil ? nil : (awake ?? KeepAwake.shared.hold()) }
    }
    @ObservationIgnored private var awake: KeepAwake.Token?
    private var watcher: Task<Void, Never>?
    /// Counts stops; a start that finds the count changed while it was waiting for the port was cancelled by the owner (or the window) and must not come up.
    private var stopCount = 0
    /// How long the stream stays up after a file's last segment (viewers still fetching the end).
    static let grace: TimeInterval = 20
    /// Tests shorten it.
    @ObservationIgnored var graceSeconds = StreamWindowState.grace
    /// A Chromecast or TV is playing or paused in this stream: it may still seek or resume, so a finished file's stream stays up. One that
    /// stopped or vanished does not count (its connection ends the cast, see CastWindowState and DLNAWindowState).
    var receiverIsInTheStream: Bool { cast.receiverIsInTheStream || dlna.receiverIsInTheStream }

    var isActive: Bool { phase != .off }

    /// "Streaming" statistics rows.
    var report: StreamStatistics? {
        guard let session, phase != .off else { return nil }
        return StreamStatistics(address: Self.masked(addressText), viewers: viewerText, mode: stats.mode, speed: stats.speed, segments: stats.segments,
                                bytes: stats.bytes, encoder: stats.encoderName, requests: session.server.counters.served,
                                encoderText: EncoderReport.forStream(plan: session.plan, live: session.liveProducer != nil, opened: stats.encoderName))
    }

    /// The address with its secret path part cut to four characters: for statistics and logs. The sheet itself shows the whole address (the owner hands it out).
    static func masked(_ address: String) -> String {
        let parts = address.components(separatedBy: "/")
        guard let s = parts.firstIndex(of: "s"), s + 1 < parts.count, parts[s + 1].count > 4 else { return address }
        var copy = parts
        copy[s + 1] = String(parts[s + 1].prefix(4)) + "…"
        return copy.joined(separator: "/")
    }

    /// Which half of the sheet is showing (Playback ▸ Cast to Chromecast… opens it on the second).
    var sheetMode: SheetMode = .network
    enum SheetMode: String, CaseIterable, Identifiable { case network = "Web Address", chromecast = "Chromecast", dlna = "TV (DLNA)"; var id: String { rawValue } }
    let cast = CastWindowState()
    let dlna = DLNAWindowState()

    init() { cast.owner = self }

    var choices: [NetworkChoice] = []
    var selectedAddress = ""
    var forceEncode = false

    /// Captures only: keeps made-up addresses in the sheet instead of this Mac's real ones.
    var choicesAreFixedForCapture = false

    func refreshChoices() {
        if choicesAreFixedForCapture { return }
        choices = NetworkInterfaces.choices()
        if !choices.contains(where: { $0.address == selectedAddress }) {
            selectedAddress = NetworkInterfaces.defaultChoice(from: choices)?.address ?? choices.first?.address ?? ""
        }
    }

    /// What the sheet tells about the chosen address. Anything but a local-network address gets a warning.
    var addressNote: String {
        guard let choice = choices.first(where: { $0.address == selectedAddress }) else { return "No network address found." }
        if choice.isLoopback { return "Only this Mac can watch." }
        if choice.isPrivate { return "Devices on the same network can watch." }
        return "This address may reach beyond your home network."
    }

    /// Bumped when a measurement lands, so the sheet's plan text is built again.
    private(set) var planRevision = 0

    /// Reads the file's key pictures once (off the main thread, a few milliseconds) so the plan can say when a copy would make huge pieces.
    func measureKeyGap(url: URL, info: MediaInfo? = nil) async {
        guard KeyPictureGap.cached(url, info: info) == nil else { return }
        _ = await Task.detached(priority: .userInitiated) { KeyPictureGap.measure(url: url, info: info) }.value
        planRevision += 1
    }

    /// Set while casting to a known Chromecast model: each file that is started is judged for it (one that takes H.264 only gets what would have
    /// been copied as HEVC converted). Nil when nothing is cast, so the web address copies as usual.
    var receiverProfile: CastReceiverProfile?
    /// What that judgment said about the file of the running stream ("" when nothing), and whether it refused the file altogether.
    private(set) var receiverNote = ""
    private(set) var refusedByReceiver = false
    /// Length of the file the session streams (0 for a live source). For a recording whose clock jumps it is that of the joined timeline, which
    /// may only be known once the file has been read through, beside the stream.
    private(set) var sourceDuration = 0.0
    /// Lengths already read through, so a stream that starts again knows them at once.
    @ObservationIgnored private var readLengths: [URL: Double] = [:]
    @ObservationIgnored private var lengthReading: IOInterruptToken?
    /// The player whose own file is streamed: its length can still grow while it reads the file through.
    @ObservationIgnored private weak var lengthFollows: PlayerModel?

    /// - Parameter file: a file other than the one in the window (the Chromecast queue's next items); the window's turn, crop and sliders belong to
    ///   the window's file and are not applied to it.
    func start(model: PlayerModel, startAt: Double? = nil, file: URL? = nil) async {
        guard phase == .off else { return }
        failure = nil
        receiverNote = ""
        refusedByReceiver = false
        let stopsAtStart = stopCount
        let other = file.flatMap { $0 == model.url ? nil : $0 }
        let source: StreamEligibility.Source = other.map { .file($0) } ?? (model.live != nil ? .live : (model.url.map { .file($0) } ?? .none))
        var isProtected = false
        if case .file(let url) = source { isProtected = await StreamEligibility.isProtected(url) }
        guard stopCount == stopsAtStart, phase == .off else { return }   // stopped meanwhile, or another start came first
        // A source that has failed has only its last picture left.
        if model.live != nil, case .failed(let why) = model.status { failure = why; return }
        if let refusal = StreamEligibility.refusal(source: source, isProtected: isProtected) { failure = refusal; return }
        guard !selectedAddress.isEmpty else { failure = "No network address found."; return }
        phase = .starting
        do {
            let new: StreamSession
            switch source {
            case .file(let url):
                let info: MediaInfo
                if other != nil {
                    // Probed like the window's own file, so HDR that only the pictures name is known here too.
                    guard let probed = await Task.detached(priority: .userInitiated, operation: { try? MediaProbe.probe(url) }).value else {
                        phase = .off; failure = "\(url.lastPathComponent) could not be opened."; return
                    }
                    info = probed
                } else {
                    guard let own = model.info else { phase = .off; failure = "Open a video first."; return }
                    info = own
                }
                lengthReading?.cancel()
                lengthFollows = other == nil ? model : nil
                sourceDuration = readLengths[url] ?? info.duration
                followPlayerLength()
                await measureKeyGap(url: url, info: info)
                if let refusal = StreamPlan.refusal(for: info) { phase = .off; failure = refusal; return }
                let verdict = receiverProfile?.assess(info) ?? CastReceiverProfile.Assessment()
                if verdict.refuses { phase = .off; failure = verdict.warning; refusedByReceiver = true; return }
                receiverNote = verdict.warning ?? ""
                let fromDisc = DiscDetector.detect(url) != nil
                let plan = other == nil
                    ? model.streamPlan(info: info, forceEncode: forceEncode, fromDisc: fromDisc, h264Only: verdict.convertToH264, receiver: receiverProfile)
                    : StreamPlan.make(info: info, forceEncode: forceEncode, fromDisc: fromDisc, keyGap: KeyPictureGap.cached(url, info: info), h264Only: verdict.convertToH264, receiver: receiverProfile)
                new = try await StreamSession.startFile(url: url, plan: plan, host: selectedAddress, startAt: startAt ?? (other == nil ? model.currentTime : 0))
            case .live:
                let info = model.liveEngine?.startInfo
                new = try await StreamSession.startLive(host: selectedAddress, hasAudio: info?.hasAudio ?? false, hasVideo: info?.hasVideo ?? true)
                if let producer = new.liveProducer {
                    producer.sourceStandsStill = info?.kind == .screen
                    model.liveEngine?.addSink(producer)
                    if let picture = model.liveEngine?.currentPicture { producer.handOver(picture) }
                }
            default:
                phase = .off
                return
            }
            if stopCount != stopsAtStart {
                new.stop()
                if let producer = new.liveProducer { model.liveEngine?.removeSink(producer) }
                return
            }
            session = new
            // Not the window's own file: its length is read beside the stream, which does not wait for it.
            if other != nil, let url = other { readLength(of: url) }
            addressText = new.pageURL?.absoluteString ?? ""
            phase = .active
            watch()
        } catch {
            phase = .off
            failure = error.localizedDescription
        }
    }

    /// The window's own recording with a joined timeline: the player's length, the one the person sees.
    private func followPlayerLength() {
        guard let model = lengthFollows, model.url != nil, (model.engine as? HybridEngine)?.hasJoinedTimeline == true, model.duration > 0, model.duration != sourceDuration else { return }
        lengthBecameKnown(model.duration)
    }

    /// Only a length that was read through goes to a cast under way: what the container said when the file was opened can be older than what the
    /// player shows by now (a recording still being written).
    private func lengthBecameKnown(_ seconds: Double) {
        sourceDuration = seconds
        cast.sourceLengthChanged(seconds)
        dlna.sourceLengthChanged(seconds)
    }

    private func readLength(of url: URL) {
        guard readLengths[url] == nil else { return }
        let interrupt = IOInterruptToken()
        lengthReading = interrupt
        let reading = session
        Task { [weak self] in
            let length = await Task.detached(priority: .utility) { try? MediaProbe.forConverting(url, interrupt: interrupt).duration }.value
            guard let self, let length, length > 0, !interrupt.isCancelled, self.session === reading else { return }
            self.readLengths[url] = length
            self.lengthBecameKnown(length)
        }
    }

    /// How often the wait below looks again. Tests make it long, so that a wait that was given up wakes after what came next.
    var firstPiecePoll = Duration.milliseconds(50)

    /// Waits until the running stream has its first piece: until then the server answers "not yet", which a receiver that was just told to
    /// load may take as a stream it cannot play. False when there will be none: the stream was stopped or replaced, or it failed.
    func firstPieceReady(limit: TimeInterval = 600) async -> Bool {
        guard let session else { return false }
        let end = Date().addingTimeInterval(limit)
        while self.session === session {
            if session.store.segmentCount > 0 { return true }
            let stats = session.productionStats
            if let message = stats.failure { failure = message; return false }
            if stats.finished { failure = "The stream has no pictures or sound to send."; return false }
            if Date() > end { failure = "The stream was not ready in time."; return false }
            try? await Task.sleep(for: firstPiecePoll)
        }
        return false
    }

    static let addressChanged = "This Mac's network address changed, so the stream stopped."
    /// The addresses this Mac has now (replaced in tests).
    @ObservationIgnored var addressList: () -> [NetworkChoice] = { NetworkInterfaces.choices() }
    /// How long the stream's own address may be missing, awake, before the stream is given up: a short Wi-Fi drop brings it back. Tests shorten it.
    @ObservationIgnored var addressPatience: TimeInterval = 30

    private func watch() {
        watcher?.cancel()
        watcher = Task { [weak self] in
            var finishedAt: Date?
            var missingSince: TimeInterval?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let session = self.session else { return }
                let stats = session.productionStats
                self.stats = stats
                self.followPlayerLength()
                self.viewerText = StreamViewers.text(session.viewers.count)
                if let failure = stats.failure, self.phase != .off { self.failure = failure; self.stopSession(); return }
                // Nobody can reach a stream at an address this Mac no longer has. (The clock of uptime stands still while the Mac sleeps.)
                let now = ProcessInfo.processInfo.systemUptime
                if self.addressList().contains(where: { $0.address == session.host }) { missingSince = nil }
                else if now - (missingSince ?? now) >= self.addressPatience { self.failure = Self.addressChanged; self.stopSession(); return }
                else { missingSince = missingSince ?? now }
                if stats.finished {
                    if finishedAt == nil { finishedAt = Date(); self.phase = .finishing }
                    // The wait is counted from the last moment a receiver was in the stream.
                    if self.receiverIsInTheStream { finishedAt = Date() }
                    if Date().timeIntervalSince(finishedAt!) > self.graceSeconds { self.stopSession(); return }
                }
            }
        }
    }

    /// The live source ended by itself (sharing stopped, a camera unplugged): nothing of it is sent any more, and the sheet says why.
    func sourceFailed(_ why: String) {
        guard phase != .off else { return }
        stopSession()
        failure = why
    }

    /// Turns the stream off now: the port closes, the encoder stops, the segments are dropped.
    func stopSession(keepingCast: Bool = false) {
        stopCount += 1
        lengthReading?.cancel()
        if cast.isActive, !keepingCast { cast.stop() }
        if dlna.isActive, !keepingCast { dlna.stop() }
        watcher?.cancel()
        watcher = nil
        let ended = session
        session = nil
        phase = .off
        viewerText = "no viewers yet"
        addressText = ""
        ended?.stop()
    }
}

/// Rows of the statistics panel while a stream is on.
struct StreamStatistics: Equatable {
    var address: String
    var viewers: String
    var mode: String
    var speed: Double
    var segments: Int
    var bytes: Int
    var encoder: String
    var requests: Int
    /// Which chip encodes, in one line (EncoderReport): the "Stream encoder" row.
    var encoderText = ""

    var modeText: String { encoder.isEmpty ? mode : "\(mode) · \(encoder)" }
    var outputText: String {
        let size = bytes < 1_000_000 ? String(format: "%.0f KB", Double(bytes) / 1000) : String(format: "%.1f MB", Double(bytes) / 1_000_000)
        let base = "\(segments) \(segments == 1 ? "segment" : "segments") · \(size)"
        return mode.hasPrefix("live") || speed <= 0 ? base : base + String(format: " · %.1f× real time", speed)
    }
}

extension PlayerModel {
    func stopStreaming() { streamState.cast.stop(streamState: streamState); streamState.stopSession() }
    /// A new file or source replaced the old one (or the window closes): the stream goes with it.
    func stopStreamForEngineChange() {
        // A cast that is moving to another spot or file has no stream for a moment: it goes too.
        if streamState.isActive || streamState.cast.isActive || streamState.dlna.isActive { streamState.stopSession() }
    }

    /// The settings pane to offer when a live source failed for lack of permission.
    var liveFailureSettingsKind: LiveSourceKind? {
        guard case .failed(let message) = status else { return nil }
        return [LiveSourceKind.camera, .microphone, .screen].first { LiveError.denied($0).errorDescription == message }
    }
}
