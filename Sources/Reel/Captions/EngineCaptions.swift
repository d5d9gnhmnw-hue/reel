import CFFmpeg
import Foundation

/// A closed-caption channel the extended engine can show: a CEA-608 caption channel (CC1...CC4), a 608 text channel (T1...T4) or a CEA-708 service.
enum CaptionChannel: Equatable, Hashable {
    case cc(Int)
    case text(Int)
    case service(Int)

    static let cc1 = CaptionChannel.cc(1)
    static let cc3 = CaptionChannel.cc(3)

    /// "cc:1"..."cc:4", "cc:t1"..."cc:t4", "cc:s1"...: every id starts with "cc:" (the model tells caption choices from streams by that).
    var id: String {
        switch self {
        case .cc(let n): return "cc:\(n)"
        case .text(let n): return "cc:t\(n)"
        case .service(let n): return "cc:s\(n)"
        }
    }

    init?(id: String) {
        guard id.hasPrefix("cc:") else { return nil }
        let rest = id.dropFirst(3)
        if let n = Int(rest), (1...4).contains(n) { self = .cc(n); return }
        if rest.hasPrefix("t"), let n = Int(rest.dropFirst()), (1...4).contains(n) { self = .text(n); return }
        if rest.hasPrefix("s"), let n = Int(rest.dropFirst()), (1...63).contains(n) { self = .service(n); return }
        return nil
    }

    static func channel(forID id: String?) -> CaptionChannel? { id.flatMap(CaptionChannel.init(id:)) }

    var isService: Bool { if case .service = self { return true }; return false }
    var serviceNumber: Int? { if case .service(let n) = self { return n }; return nil }
    var isText: Bool { if case .text = self { return true }; return false }

    /// The 608 field that carries the channel: 0 is field 1 (CC1, CC2, T1, T2), 1 is field 2 (CC3, CC4, T3, T4). Services have none.
    var field: Int {
        switch self {
        case .cc(let n), .text(let n): return n >= 3 ? 1 : 0
        case .service: return 0
        }
    }

    /// 1 or 2: which data channel of its field a 608 channel is.
    var dataChannel: Int {
        switch self {
        case .cc(let n), .text(let n): return n % 2 == 1 ? 1 : 2
        case .service: return 1
        }
    }

    /// FFmpeg's own caption decoder handles CC1 and CC3; everything else is decoded here.
    var usesFFmpegDecoder: Bool { self == .cc(1) || self == .cc(3) }

    var name: String {
        switch self {
        case .cc(let n): return "CC\(n)"
        case .text(let n): return "T\(n)"
        case .service(let n): return "Service \(n)"
        }
    }

    /// "CEA-608" or "CEA-708": what the broadcaster calls the data.
    var kindName: String { isService ? "CEA-708" : "CEA-608" }

    var menuTitle: String { menuTitle(language: nil) }

    func menuTitle(language: String?) -> String {
        let detail = language.flatMap { CaptionDescriptors.languageName($0) ?? $0 }
        switch self {
        case .text: return "Caption Text (\(name))"
        case .cc, .service: return "Closed Captions (\(detail.map { "\(name), \($0)" } ?? name))"
        }
    }
}

/// Everything the extended engine knows about captions that travel inside the video: which channels exist (found lazily in the first
/// seconds of the file), which one is selected, and the pump that turns the compressed pictures' caption bytes into cues.
///
/// Nothing here runs until a caption channel is selected, except the one short scan of the start of a local file that finds out which
/// channels exist for the menu.
@MainActor
final class EngineCaptions {
    private(set) var presence: CaptionPresence?
    private(set) var selected: CaptionChannel?
    private(set) var detection: Task<Void, Never>?
    private var carrier: (index: Int, carrier: CaptionCarrier)?
    private var timeBase = AVRational(num: 1, den: 90_000)
    private var startOffset = 0.0
    private(set) var pump: CaptionPump?
    private var lookahead: Task<Void, Never>?
    private weak var feed: CaptionFeed?
    /// Why the selected channel cannot be shown (shown in the statistics and reports), nil when it can.
    private(set) var failure: String?
    private var lookaheadStatistics = CaptionPump.Statistics()

    var isSelected: Bool { selected != nil }

    /// Menu entries, in the order of `CaptionPresence.channels`: 708 services first (Service 1 is the preferred default), CC1 when field 1 pairs were seen,
    /// the other 608 channels and the text channels only when they carried something, never XDS.
    var trackOptions: [TrackOption] {
        guard let presence else { return [] }
        return presence.channels.map { channel in
            TrackOption(id: channel.id, title: channel.menuTitle(language: channel.serviceNumber.flatMap { presence.serviceLanguages[$0] }))
        }
    }

    /// The caption choice a viewer gets without choosing: Service 1 when the stream carries 708, else CC1. Nil when there are no captions.
    var preferredDefaultID: String? {
        guard let channels = presence?.channels else { return nil }
        return (channels.contains(.service(1)) ? .service(1) : channels.contains(.cc(1)) ? .cc(1) : channels.first)?.id
    }

    var selectedID: String? { selected?.id }

    /// A caption choice (`id` like "cc:1") is taken here; anything else (a stream, nil) clears the caption selection.
    /// Returns true when the choice was a caption channel, so the engine knows it has no stream to select.
    @discardableResult
    func select(_ id: String?) -> Bool {
        let channel = CaptionChannel.channel(forID: id)
        if channel != selected { pump = nil; failure = nil }
        selected = channel
        return channel != nil
    }

    // MARK: Finding the channels

    /// Reads the first seconds of a local file on a second demuxer and publishes the channels found. `done` runs on the main actor.
    func beginDetection(url: URL, done: @escaping @MainActor () -> Void) {
        detection?.cancel()
        // A stream URL gets the same short scan on a second connection to the URL the viewer opened (the first seconds only, HTTP(S) and the other remote protocols the demuxer allows).
        // That is a second connection the viewer did not ask for, so it only happens with Settings ▸ Subtitles ▸ Look for closed captions in streams.
        guard url.isFileURL || Preferences.shared.captionsInStreams else { detection = nil; return }
        detection = Task.detached(priority: .utility) { [weak self] in
            let interrupt = IOInterruptToken()
            let found: CaptionPresence? = await withTaskCancellationHandler {
                CaptionDetector.scan(url: url, interrupt: interrupt).map { found in
                    var found = found
                    found.serviceLanguages = CaptionDescriptors.serviceLanguages(url: url)
                    return found
                }
            } onCancel: { interrupt.cancel() }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.presence = found?.hasAny == true ? found : nil
                if self.presence != nil { done() }
            }
        }
    }

    /// Ends the second-demuxer read (the engine stops its session, or a new one starts).
    func stopLookahead() {
        lookahead?.cancel()
        lookahead = nil
    }

    func stopAll() {
        detection?.cancel()
        detection = nil
        lookahead?.cancel()
        lookahead = nil
    }

    // MARK: Decoding while a channel is selected

    /// Called when the engine rebuilds its decoders: sets the pump up for the selected channel.
    func configure(demuxer: Demuxer) {
        carrier = CaptionDetector.carrier(of: demuxer)
        startOffset = demuxer.startOffsetSeconds
        guard let carrier, let channel = selected else { pump = nil; return }
        timeBase = demuxer.timeBase(carrier.index)
        do {
            pump = try CaptionPump(carrier: carrier.carrier, channel: channel, timeBase: timeBase, startOffsetSeconds: startOffset)
            pump?.damage = demuxer.damage
            failure = nil
        } catch {
            pump = nil
            failure = PlayerModel.plainWords(for: error)
        }
    }

    /// Forgets what the decoder has on screen (a seek or a track change).
    func flush() { pump?.flush() }

    /// True while the second-demuxer look-ahead (a negative subtitle delay) produces the cues, so the session must not.
    private var lookaheadWanted = false

    /// The feed one session's reader thread hands video packets to; nil when no channel is selected.
    func makeFeed(track: SubtitleTrack, url: URL, startTime: Double, videoStream: Int?, onCues: (@Sendable () -> Void)? = nil) -> CaptionFeed? {
        guard let pump, let channel = selected, let videoStream, carrier?.index == videoStream else { return nil }
        _ = channel
        let feed = CaptionFeed(pump: pump, track: track, url: url.isFileURL ? url : nil, stream: videoStream, startTime: startTime)
        feed.enabled = !lookaheadWanted
        feed.onCues = onCues
        self.feed = feed
        return feed
    }

    /// Reads captions on a second demuxer, `lead` seconds ahead of the clock, when a negative subtitle delay shows them before the
    /// session's own reader gets to them. Returns true when this took over (the caption channel is selected), so the engine does not
    /// look for a subtitle stream.
    func updateLookahead(url: URL, from time: Double, lead: Double, playhead: PlayheadBox, track: SubtitleTrack) -> Bool {
        lookahead?.cancel()
        lookahead = nil
        guard let channel = selected, carrier != nil else { return false }
        let wanted = lead > 0.05 && url.isFileURL
        if wanted != lookaheadWanted {
            // The cues of the producer that stops are replaced by the other's: two decoders with their own timing must not mix.
            lookaheadWanted = wanted
            track.removeAll()
            if !wanted { pump?.flush() }
        }
        feed?.enabled = !wanted
        guard wanted, let carrier else { return true }
        let index = carrier.index
        playhead.set(time)
        lookahead = Task.detached(priority: .utility) {
            await CaptionLookahead.run(url: url, stream: index, channel: channel, from: time, lead: min(lead, 60), playhead: playhead, into: track)
        }
        return true
    }

    /// One line for the statistics overlay and `--decode-test`: nil while no channel is selected.
    var statisticsLine: String? {
        guard let selected else { return nil }
        if let failure { return "\(selected.name) · off · \(failure)" }
        guard let pump else { return "\(selected.name) · waiting" }
        let s = pump.statistics
        var line = "\(selected.name) (\(selected.kindName)) · read from the stream, the video is not touched · \(s.packetsWithCaptions) of \(s.packets) pictures"
        if s.packets > 0 { line += String(format: " · %.1f µs each", s.microsecondsPerPacket) }
        if s.malformed > 0 { line += " · \(s.malformed) damaged packets skipped" }
        if lookaheadWanted { line += " · reading ahead" }
        return line
    }
}

/// What one session's reader thread does with each video packet while captions are selected.
final class CaptionFeed: @unchecked Sendable {
    let pump: CaptionPump
    let track: SubtitleTrack
    private let url: URL?
    private let stream: Int
    private let startTime: Double
    private let lock = NSLock()
    private var _enabled = true
    private var prerolled = false
    /// Called (from the reader's thread) after cues reached the track: a paused picture has no clock tick to notice them.
    var onCues: (@Sendable () -> Void)?
    /// Tests only: runs on the reader's thread between decoding a picture's captions and storing them, with the run's cancel check.
    nonisolated(unsafe) static var beforeStoring: ((_ isCancelled: () -> Bool) -> Void)?

    /// How far back before the first picture of a run the preroll reads, so a caption that was already on screen is shown.
    static let prerollSeconds = 8.0

    init(pump: CaptionPump, track: SubtitleTrack, url: URL?, stream: Int, startTime: Double) {
        self.pump = pump
        self.track = track
        self.url = url
        self.stream = stream
        self.startTime = startTime
    }

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _enabled }
        set { lock.lock(); _enabled = newValue; lock.unlock() }
    }

    /// A video packet from the session's reader.
    func handle(_ packet: Packet, offset: Double, timeBase: AVRational, isCancelled: () -> Bool) {
        guard enabled else { return }
        if !prerolled {
            prerolled = true
            // A run that starts mid-file first reads the seconds before its first picture, parsing only, through the same pump.
            let first = FFmpeg.seconds(packet.dts != REEL_AV_NOPTS_VALUE ? packet.dts : packet.pts, timeBase).map { $0 - offset }
            if let url, let first, first > 0.5 {
                CaptionReader.preroll(url: url, stream: stream, pump: pump, from: max(0, first - Self.prerollSeconds), to: first, into: track, isCancelled: isCancelled)
                onCues?()
            }
        }
        let cues = pump.process(packet)
        if !cues.isEmpty { Self.beforeStoring?(isCancelled) }
        track.add(cues)
        if !cues.isEmpty { onCues?() }
    }

    /// End of the stream: captions still waiting for their turn in the reordering are decoded.
    func finish() {
        guard enabled else { return }
        let cues = pump.finish()
        track.add(cues)
        if !cues.isEmpty { onCues?() }
    }
}

/// Reads captions ahead of the clock on a demuxer of its own, with its own decoder: used while a negative subtitle delay needs cues earlier
/// than the session's reader gets to them.
enum CaptionLookahead {
    static func run(url: URL, stream: Int, channel: CaptionChannel, from: Double, lead: Double, playhead: PlayheadBox, into track: SubtitleTrack) async {
        let interrupt = IOInterruptToken()
        await withTaskCancellationHandler {
            await read(url: url, stream: stream, channel: channel, from: from, lead: lead, playhead: playhead, into: track, interrupt: interrupt)
        } onCancel: { interrupt.cancel() }
    }

    private static func read(url: URL, stream: Int, channel: CaptionChannel, from: Double, lead: Double, playhead: PlayheadBox, into track: SubtitleTrack, interrupt: IOInterruptToken) async {
        guard let demuxer = try? Demuxer(url: url, interrupt: interrupt), stream < demuxer.streamCount,
              let carrier = CaptionCarrier.make(parameters: demuxer.codecParameters(stream)),
              let pump = try? CaptionPump(carrier: carrier, channel: channel, timeBase: demuxer.timeBase(stream), startOffsetSeconds: demuxer.startOffsetSeconds) else { return }
        demuxer.joinTimeline()
        demuxer.setActiveStreams([stream])
        try? demuxer.seek(to: max(0, from - CaptionFeed.prerollSeconds))
        let timeBase = demuxer.timeBase(stream)
        while !Task.isCancelled {
            guard case .packet(let packet) = demuxer.readPacket() else {
                let rest = pump.finish()
                if !rest.isEmpty, !Task.isCancelled { await MainActor.run { if !Task.isCancelled { track.add(rest) } } }
                return
            }
            guard packet.streamIndex == stream else { continue }
            if let t = FFmpeg.seconds(packet.dts != REEL_AV_NOPTS_VALUE ? packet.dts : packet.pts, timeBase) {
                let time = t - demuxer.startOffsetSeconds
                while !Task.isCancelled, time - playhead.value > lead + SubtitleLookahead.margin { try? await Task.sleep(for: .milliseconds(250)) }
            }
            let cues = pump.process(packet)
            guard !cues.isEmpty, !Task.isCancelled else { continue }
            await MainActor.run { if !Task.isCancelled { track.add(cues) } }
        }
    }
}

extension CaptionReader {
    /// Feeds the packets of video stream `stream` timed in [from, to) (decode time) to `pump` and puts the cues in `track`. Nothing is decoded.
    static func preroll(url: URL, stream: Int, pump: CaptionPump, from: Double, to: Double, into track: SubtitleTrack, isCancelled: () -> Bool) {
        guard let demuxer = try? Demuxer(url: url), stream < demuxer.streamCount else { return }
        demuxer.joinTimeline()
        demuxer.setActiveStreams([stream])
        try? demuxer.seek(to: from)
        let timeBase = demuxer.timeBase(stream)
        var reads = 0
        while reads < 100_000, !isCancelled() {
            reads += 1
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            guard packet.streamIndex == stream else { continue }
            if let t = FFmpeg.seconds(packet.dts != REEL_AV_NOPTS_VALUE ? packet.dts : packet.pts, timeBase), t - demuxer.startOffsetSeconds >= to { break }
            track.add(pump.process(packet))
        }
    }
}

extension StreamInfo {
    /// Why a subtitle stream of the file cannot be shown by this build, nil when it can. ARIB caption streams exist in broadcast
    /// recordings; this FFmpeg has no decoder for them (no ARIB library), and they are listed with the reason rather than left out. Teletext subtitles
    /// are decoded by Reel itself (Teletext.swift).
    /// The name the Subtitles menu gives this stream (a stream this build cannot show says so), shared with Media Info so both read the same.
    var subtitleMenuTitle: String { subtitleUnavailableReason == nil ? displayName : displayName + " · not supported" }

    var subtitleUnavailableReason: String? {
        guard kind == .subtitle else { return nil }
        if codecName == "dvb_teletext" { return nil }       // before the generic check: this FFmpeg has no decoder for it, Reel does
        switch codecName {
        case "dvb_teletext": return nil                       // decoded here, see Teletext.swift
        case "arib_caption": return "ARIB captions need a decoder this build does not include"
        default: break
        }
        if let descriptor = avcodec_descriptor_get_by_name(codecName), avcodec_find_decoder(descriptor.pointee.id) == nil {
            return "This build has no decoder for \(codecDisplayName) subtitles"
        }
        return nil
    }
}
