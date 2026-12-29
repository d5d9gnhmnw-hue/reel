import CFFmpeg
import Foundation

/// Caption files as sidecars: Scenarist (.scc) and MacCaption (.mcc). libavformat reads both into packets of cc_data triplets; the
/// timing is worked out here because the demuxer stamps a whole SCC line at the time its first word is sent, which is when the caption
/// starts to be written into memory, not when it is flipped onto the screen (the difference is the transmission time of the text,
/// typically half a second or more).
enum CaptionFile {
    static let extensions: Set<String> = ["scc", "mcc"]

    static func isCaptionFile(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// SCC counts frames at 29.97 per second; each word is one field-1 pair and takes one frame.
    static let sccFrameDuration = 1001.0 / 30000.0
    /// A file this large is not a caption file (a two-hour program is a few hundred kilobytes).
    static let maximumBytes = 64 * 1024 * 1024
    /// How long the last caption stays when the file never erases it.
    static let finalCaptionDuration = 4.0

    static func load(_ url: URL, interrupt: IOInterruptToken? = nil, isCancelled: () -> Bool = { false }) throws -> [SubtitleCue] {
        if url.isFileURL, let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maximumBytes {
            throw FFmpegError(-1, "\(url.lastPathComponent) is too large to be a caption file")
        }
        let demuxer = try Demuxer(url: url, interrupt: interrupt)
        guard let stream = demuxer.info.subtitleStreams.first(where: { $0.codecName == "eia_608" }) else {
            throw FFmpegError(-1, "\(url.shownName) has no captions")
        }
        let isSCC = demuxer.info.container == "scc"
        let timeBase = demuxer.timeBase(stream.index)
        demuxer.setActiveStreams([stream.index])
        var entries: [CaptionReorderBuffer.Entry] = []
        var packets = 0
        reading: while packets < 2_000_000 {
            if interrupt?.isCancelled == true || isCancelled() { throw CancellationError() }
            switch demuxer.readPacket() {
            case .packet(let packet):
                packets += 1
                guard packet.streamIndex == stream.index, let t = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, timeBase) else { continue }
                let size = Int(packet.pointer.pointee.size)
                guard size >= 3, size <= 1 << 20, let data = packet.pointer.pointee.data else { continue }
                let bytes = Array(UnsafeBufferPointer(start: data, count: size - size % 3))
                // A packet's field 1 pairs each take one frame; MacCaption packets say how long a frame is.
                var frame = sccFrameDuration
                if !isSCC, packet.pointer.pointee.duration > 0, let one = FFmpeg.seconds(packet.pointer.pointee.duration, timeBase), one > 0.01, one < 0.1 { frame = one }
                for (offset, triplets) in frames(in: bytes, frameDuration: frame) { entries.append(.init(time: t + offset, triplets: triplets)) }
                if entries.count > 4_000_000 { break reading }
            case .failure(let code) where ResilienceWording.isDriveGone(code: code):
                // (FFmpeg reads a caption file whole while opening it: lines up to where the drive went away are not the file.)
                throw PlainFailure(ResilienceWording.driveGone)
            case .endOfStream, .failure:
                break reading
            }
        }
        return try cues(from: entries, interrupt: interrupt)
    }

    /// The triplets of one packet, grouped by the frame they belong to: every field 1 pair starts a new frame (SCC files and caption tracks hold
    /// many frames in a packet, a broadcast-style packet holds one), and the field 2 and CEA-708 triplets after it go with the same frame.
    /// `offset` is the frame's distance from the packet's own time.
    static func frames(in bytes: [UInt8], frameDuration: Double) -> [(offset: Double, triplets: [UInt8])] {
        var out: [(offset: Double, triplets: [UInt8])] = []
        var fieldOne = 0
        for i in stride(from: 0, to: bytes.count - bytes.count % 3, by: 3) {
            let triplet = Array(bytes[i..<(i + 3)])
            if bytes[i] & 3 == 0 {
                out.append((Double(fieldOne) * frameDuration, triplet))
                fieldOne += 1
            } else if out.isEmpty {
                out.append((0, triplet))
            } else {
                out[out.count - 1].triplets += triplet
            }
        }
        return out
    }

    /// Decodes timed cc_data into cues, in time order.
    static func cues(from entries: [CaptionReorderBuffer.Entry], field: Int = 0, interrupt: IOInterruptToken? = nil) throws -> [SubtitleCue] {
        let decoder = try CaptionDecoder(field: field)
        let track = SubtitleTrack()
        for entry in entries.enumerated().sorted(by: { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }).map(\.element) {
            if interrupt?.isCancelled == true { throw CancellationError() }
            track.add(decoder.decode(triplets: entry.triplets, at: max(0, entry.time)))
        }
        return track.all.map { cue in
            var cue = cue
            if cue.end == .infinity { cue.end = cue.start + finalCaptionDuration }
            return cue
        }
    }
}

/// Finds out whether a video carries closed captions, and on which fields, by reading the start of the file once.
enum CaptionDetector {
    /// How much of the start is read: the first seconds, or this many video packets, whichever ends first.
    static let scanSeconds = 12.0
    static let maximumPackets = 900

    /// The video stream's carrier and index, or nil when this file's video cannot carry captions this reader knows.
    static func carrier(of demuxer: Demuxer, stream: Int? = nil) -> (index: Int, carrier: CaptionCarrier)? {
        guard let video = demuxer.info.videoStreams.first(where: { $0.index == stream }) ?? demuxer.info.primaryVideo else { return nil }
        guard let carrier = CaptionCarrier.make(parameters: demuxer.codecParameters(video.index)) else { return nil }
        return (video.index, carrier)
    }

    /// Reads the first packets of a local file on a second demuxer (the playing one is not touched).
    /// `from` / `to` (seconds on the file's own clock) limit the look to a clip's own stretch: the first `scanSeconds` after `from`, never past `to`.
    static func scan(url: URL, from: Double? = nil, to: Double? = nil, stream: Int? = nil, interrupt: IOInterruptToken? = nil) -> CaptionPresence? {
        // Never a disc: a second reader on a DVD or Blu-ray would compete with the playing one for the drive's state (it broke the menu buttons).
        // A stream URL is allowed here; whether the viewer's stream may be opened a second time is decided by the caller (Settings switch).
        guard !url.isFileURL || DiscDetector.detect(url) == nil, let demuxer = try? Demuxer(url: url, interrupt: interrupt), let found = carrier(of: demuxer, stream: stream) else { return nil }
        // A clip's times are the player's.
        if (from ?? 0) > 0 { demuxer.joinTimeline(readingThrough: true) }
        return scan(demuxer: demuxer, stream: found.index, carrier: found.carrier, from: from, to: to)
    }

    static func scan(demuxer: Demuxer, stream: Int, carrier: CaptionCarrier, from: Double? = nil, to: Double? = nil) -> CaptionPresence {
        demuxer.setActiveStreams([stream])
        let start = max(0, from ?? 0)
        if start > 0 { try? demuxer.seek(to: start) }
        let stop = min(start + scanSeconds, to ?? .infinity)
        let timeBase = demuxer.timeBase(stream)
        var presence = CaptionPresence()
        var scratch: [UInt8] = []
        // Pictures come in decode order: the pairs go through the same reorder buffer the decoder uses, or an XDS packet or a caption spread over
        // several pictures reaches the channel tracker shuffled.
        var reorder = CaptionReorderBuffer()
        var seen = 0
        while seen < maximumPackets {
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            guard packet.streamIndex == stream else { continue }
            let pts = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, timeBase)
            // A seek lands on the key picture before `start`: what comes before the clip's own stretch is not looked at.
            if start > 0, let t = pts, t - demuxer.startOffsetSeconds < start { continue }
            seen += 1
            if let t = pts, t - demuxer.startOffsetSeconds > stop { break }
            let size = Int(packet.pointer.pointee.size)
            guard size > 0, let data = packet.pointer.pointee.data else { continue }
            scratch.removeAll(keepingCapacity: true)
            let count = CaptionBitstream.appendTriplets(from: UnsafeBufferPointer(start: data, count: size), carrier: carrier, to: &scratch)
            let dts = packet.dts != REEL_AV_NOPTS_VALUE ? FFmpeg.seconds(packet.dts, timeBase) : nil
            for entry in reorder.push(time: pts ?? dts, decodeTime: dts, triplets: count > 0 ? scratch : []) { presence.add(triplets: entry.triplets) }
        }
        for entry in reorder.drain() { presence.add(triplets: entry.triplets) }
        return presence
    }
}

/// Reads the captions of a whole video (or a stretch of it) on a demuxer of its own: for checks (`--captions`), for the transcript,
/// and for the passes that bring captions back after a seek.
enum CaptionReader {
    struct Result {
        var cues: [SubtitleCue]
        var statistics: CaptionPump.Statistics
    }

    /// The cues of captions field `field` (0: CC1, 1: CC3).
    static func read(url: URL, field: Int, from: Double = 0, to: Double = .infinity, closeOpenCues: Bool = true,
                     latencyMilliseconds: Int = CaptionDecoder.defaultLatencyMilliseconds, interrupt: IOInterruptToken? = nil,
                     isCancelled: () -> Bool = { false }) throws -> Result {
        try read(url: url, channel: field == 0 ? .cc(1) : .cc(3), from: from, to: to, closeOpenCues: closeOpenCues, latencyMilliseconds: latencyMilliseconds,
                 interrupt: interrupt, isCancelled: isCancelled)
    }

    /// The cues of one caption channel in video packets timed in [from, to). Cues still open at `to` stay open (`end` is infinity) unless `closeOpenCues`
    /// is set. `progress` gets the fraction of the file's duration read so far (about every hundred packets).
    static func read(url: URL, channel: CaptionChannel, from: Double = 0, to: Double = .infinity, closeOpenCues: Bool = true,
                     latencyMilliseconds: Int = CaptionDecoder.defaultLatencyMilliseconds, interrupt: IOInterruptToken? = nil,
                     forceOwn608: Bool = false, wholeOnly: Bool = false, stream: Int? = nil, progress: ((Double) -> Void)? = nil, isCancelled: () -> Bool = { false }) throws -> Result {
        let original = SourceGuard(url)
        let demuxer = try Demuxer(url: url, interrupt: interrupt)
        guard let found = CaptionDetector.carrier(of: demuxer, stream: stream) else { throw FFmpegError(-1, "This video cannot carry closed captions") }
        demuxer.joinTimeline(readingThrough: true)   // cues and `from` / `to` are on the player's timeline
        let pump = try CaptionPump(carrier: found.carrier, channel: channel, timeBase: demuxer.timeBase(found.index),
                                   startOffsetSeconds: demuxer.startOffsetSeconds, latencyMilliseconds: latencyMilliseconds, forceOwn608: forceOwn608)
        pump.damage = demuxer.damage
        demuxer.setActiveStreams([found.index])
        if from > 0 { try? demuxer.seek(to: from) }
        let timeBase = demuxer.timeBase(found.index)
        let track = SubtitleTrack()
        let total = demuxer.context.pointee.duration > 0 ? Double(demuxer.context.pointee.duration) / Double(AV_TIME_BASE) : 0
        var reads = 0
        reading: while reads < 4_000_000 {
            if isCancelled() || interrupt?.isCancelled == true { break }
            reads += 1
            let next = demuxer.readPacket()
            // A read that failed is not the end of the file: a saved copy would be silently short.
            if wholeOnly, case .failure(let code) = next, interrupt?.isCancelled != true, !isCancelled() { throw FFmpegError(code, SourceGuard.message) }
            guard case .packet(let packet) = next else { break }
            guard packet.streamIndex == found.index else { continue }
            if let t = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, timeBase) {
                if t - demuxer.startOffsetSeconds >= to { break reading }
                if let progress, reads % 100 == 0, total > 0 { progress(min(1, max(0, (t - demuxer.startOffsetSeconds) / total))) }
            }
            track.add(pump.process(packet))
        }
        if !isCancelled(), interrupt?.isCancelled != true, !original.isStillWhole { throw FFmpegError(-1, SourceGuard.message) }
        track.add(pump.finish())
        let cues = track.all.map { cue -> SubtitleCue in
            var cue = cue
            if closeOpenCues, cue.end == .infinity { cue.end = cue.start + CaptionFile.finalCaptionDuration }
            return cue
        }
        return Result(cues: cues, statistics: pump.statistics)
    }
}
