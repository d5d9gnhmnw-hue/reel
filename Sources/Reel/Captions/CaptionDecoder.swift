import CFFmpeg
import Foundation

/// libavcodec's closed-caption decoder (`cc_dec`, CEA-608) behind a small, time-stamped interface.
///
/// The decoder is run in its real-time mode: it reports what is on screen as soon as it changes (instead of reporting a caption
/// only after it was erased, which is useless for showing it). Every change replaces the previous one, so each report becomes
/// "end the open cue here, start this one" in the cue store, and an empty report is a clear. Pop-on captions therefore appear
/// at the moment the caption is flipped on, and roll-up and paint-on captions show their current window as it grows.
///
/// Not thread-safe: one thread feeds it at a time.
final class CaptionDecoder: CaptionTripletDecoder {
    /// Which field's data is read: 0 is field 1 (CC1, CC2), 1 is field 2 (CC3, CC4).
    let field: Int
    private let context: UnsafeMutablePointer<AVCodecContext>
    /// Text of the cue that is open (nil: nothing is showing), so a repeated report does not restart it.
    private var shownText: String?
    private(set) var eventsDecoded = 0
    private(set) var cuesMade = 0
    /// FFmpeg's decoder knows neither extended data service packets nor the channel bit: pairs of other channels, text mode and XDS are blanked before it sees them.
    private var gate: Cea608ChannelGate

    /// Shortest time between two reports while text is being typed (milliseconds). Roll-up and paint-on captions arrive two characters
    /// per frame; this keeps the cue store from growing by thirty cues a second. A pop-on caption is reported at once regardless.
    static let defaultLatencyMilliseconds = 200

    init(field: Int, latencyMilliseconds: Int = CaptionDecoder.defaultLatencyMilliseconds) throws {
        _ = FFmpeg.configure
        self.field = field
        gate = Cea608ChannelGate(field: field)
        guard let codec = avcodec_find_decoder(AV_CODEC_ID_EIA_608) else { throw FFmpegError(-1, "This FFmpeg has no closed-caption decoder") }
        guard let ctx = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "Could not allocate the caption decoder") }
        ctx.pointee.pkt_timebase = AVRational(num: 1, den: 90_000)
        var options: OpaquePointer?
        av_dict_set(&options, "real_time", "1", 0)
        av_dict_set(&options, "real_time_latency_msec", String(max(0, min(500, latencyMilliseconds))), 0)
        av_dict_set(&options, "data_field", String(field), 0)
        let result = avcodec_open2(ctx, codec, &options)
        av_dict_free(&options)
        if result < 0 {
            var failed: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&failed)
            throw FFmpegError(result, "Could not open the caption decoder")
        }
        context = ctx
    }

    deinit {
        var ctx: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&ctx)
    }

    /// Forgets what is on screen (after a seek).
    func flush() {
        avcodec_flush_buffers(context)
        shownText = nil
        gate.reset()
    }

    func finish(at time: Double) -> [SubtitleCue] { [] }

    /// Feeds cc_data triplets (3 bytes each) that belong to presentation time `time` (seconds on the player's timeline) and returns the
    /// changes to the cue store: a clear that ends the open cue and, when text is showing, the new open cue.
    func decode(triplets original: [UInt8], at time: Double) -> [SubtitleCue] {
        guard original.count >= 3, original.count % 3 == 0, time.isFinite, let packet = Packet() else { return [] }
        var triplets = original
        var i = 0
        while i + 3 <= triplets.count {
            // Only this field's pairs go through the XDS filter; a consumed pair becomes a null pair.
            if triplets[i] & 3 == UInt8(field), !gate.passes(triplets[i + 1], triplets[i + 2]) { triplets[i + 1] = 0x80; triplets[i + 2] = 0x80 }
            // CEA-708 packet bytes are not for this decoder.
            if triplets[i] & 3 >= 2 { triplets[i] = 0xF8; triplets[i + 1] = 0x80; triplets[i + 2] = 0x80 }
            i += 3
        }
        guard av_new_packet(packet.pointer, Int32(triplets.count)) >= 0 else { return [] }
        triplets.withUnsafeBufferPointer { _ = memcpy(packet.pointer.pointee.data, $0.baseAddress, triplets.count) }
        // A damaged file can give any time at all.
        let ticks = FFmpeg.clampedInt64((time * 90_000).rounded())
        packet.pointer.pointee.pts = ticks
        packet.pointer.pointee.dts = ticks
        var subtitle = AVSubtitle()
        var got: Int32 = 0
        let result = avcodec_decode_subtitle2(context, &subtitle, &got, packet.pointer)
        guard result >= 0, got != 0 else { return [] }
        defer { avsubtitle_free(&subtitle) }
        eventsDecoded += 1
        var lines: [String] = []
        for i in 0..<Int(subtitle.num_rects) {
            guard let rect = subtitle.rects[i]?.pointee else { continue }
            if rect.type == SUBTITLE_ASS, let ass = rect.ass {
                lines.append(SubtitleText.plainText(fromASSLine: String(cString: ass)))
            } else if rect.type == SUBTITLE_TEXT, let text = rect.text {
                lines.append(SubtitleText.stripMarkup(String(cString: text)))
            }
        }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            guard shownText != nil else { return [] }
            shownText = nil
            return [.clear(at: time)]
        }
        if text == shownText { return [] }
        let hadCue = shownText != nil
        shownText = text
        cuesMade += 1
        var out: [SubtitleCue] = []
        if hadCue { out.append(.clear(at: time)) }
        out.append(SubtitleCue(start: time, end: .infinity, text: text, bitmaps: [], canvasSize: nil))
        return out
    }
}

/// Everything one caption selection needs between the demuxer and the cue store: the bitstream reader, the reordering into
/// presentation order, and the decoder. Used by one thread at a time.
final class CaptionPump {
    let carrier: CaptionCarrier
    let channel: CaptionChannel
    var field: Int { channel.field }
    private let decoder: any CaptionTripletDecoder
    private var lastTime = 0.0
    private var reorder = CaptionReorderBuffer()
    private let startOffsetSeconds: Double
    private let timeBase: AVRational
    private var scratch: [UInt8] = []
    private let tally = CaptionDamageTally()
    /// Where caption data that is cut or flipped is counted (the playing session's counter); nil for a reader nobody watches.
    var damage: DamageCounter?

    private let statsLock = NSLock()
    private var _packets = 0
    private var _packetsWithCaptions = 0
    private var _triplets = 0
    private var _cues = 0
    private var _malformed = 0
    private var _parseNanoseconds: UInt64 = 0

    struct Statistics: Equatable {
        var packets = 0
        var packetsWithCaptions = 0
        var triplets = 0
        var cues = 0
        var malformed = 0
        var parseNanoseconds: UInt64 = 0
        var microsecondsPerPacket: Double { packets > 0 ? Double(parseNanoseconds) / Double(packets) / 1000 : 0 }
    }

    var statistics: Statistics {
        statsLock.lock(); defer { statsLock.unlock() }
        return Statistics(packets: _packets, packetsWithCaptions: _packetsWithCaptions, triplets: _triplets, cues: _cues, malformed: _malformed, parseNanoseconds: _parseNanoseconds)
    }

    /// The decoder for `channel`: FFmpeg's for CC1 and CC3, ours for the other 608 channels and for CEA-708 services.
    static func makeDecoder(for channel: CaptionChannel, latencyMilliseconds: Int, forceOwn608: Bool = false) throws -> any CaptionTripletDecoder {
        switch channel {
        case .cc where channel.usesFFmpegDecoder && !forceOwn608: return try CaptionDecoder(field: channel.field, latencyMilliseconds: latencyMilliseconds)
        case .cc: return Cea608Decoder(field: channel.field, channel: channel.dataChannel, text: false, latencyMilliseconds: latencyMilliseconds)
        case .text: return Cea608Decoder(field: channel.field, channel: channel.dataChannel, text: true, latencyMilliseconds: latencyMilliseconds)
        case .service(let n): return Cea708Decoder(service: n, latencyMilliseconds: latencyMilliseconds)
        }
    }

    /// `forceOwn608` decodes CC1 and CC3 with Reel's own 608 decoder too (the cross-check against FFmpeg's, and `--captions --own-608`).
    init(carrier: CaptionCarrier, channel: CaptionChannel, timeBase: AVRational, startOffsetSeconds: Double,
         latencyMilliseconds: Int = CaptionDecoder.defaultLatencyMilliseconds, forceOwn608: Bool = false) throws {
        self.carrier = carrier
        self.channel = channel
        self.timeBase = timeBase
        self.startOffsetSeconds = startOffsetSeconds
        decoder = try Self.makeDecoder(for: channel, latencyMilliseconds: latencyMilliseconds, forceOwn608: forceOwn608)
    }

    /// CC1 (field 0) or CC3 (field 1) through FFmpeg's decoder.
    convenience init(carrier: CaptionCarrier, field: Int, timeBase: AVRational, startOffsetSeconds: Double,
                     latencyMilliseconds: Int = CaptionDecoder.defaultLatencyMilliseconds) throws {
        try self.init(carrier: carrier, channel: field == 0 ? .cc(1) : .cc(3), timeBase: timeBase, startOffsetSeconds: startOffsetSeconds, latencyMilliseconds: latencyMilliseconds)
    }

    func flush() {
        reorder.reset()
        decoder.flush()
    }

    /// One compressed video packet in decode order; returns the changes to the cue store that became final.
    func process(_ packet: Packet) -> [SubtitleCue] {
        let started = DispatchTime.now().uptimeNanoseconds
        scratch.removeAll(keepingCapacity: true)
        let size = Int(packet.pointer.pointee.size)
        var count = 0
        if size > 0, let data = packet.pointer.pointee.data {
            tally.malformed = 0
            count = CaptionBitstream.appendTriplets(from: UnsafeBufferPointer(start: data, count: size), carrier: carrier, to: &scratch, damage: tally)
        }
        let malformed = tally.malformed
        if malformed > 0 { damage?.addCaptions(malformed) }
        let pts = FFmpeg.seconds(packet.pointer.pointee.pts, timeBase).map { $0 - startOffsetSeconds }
        let dts = FFmpeg.seconds(packet.pointer.pointee.dts, timeBase).map { $0 - startOffsetSeconds }
        let ready = reorder.push(time: pts ?? dts, decodeTime: dts, triplets: count > 0 ? scratch : [])
        var cues: [SubtitleCue] = []
        for entry in ready { lastTime = max(lastTime, entry.time); cues += decoder.decode(triplets: entry.triplets, at: entry.time) }
        if let services = decoder as? Cea708Decoder { let broken = services.takeDamage(); if broken > 0 { damage?.addCaptions(broken) } }
        let elapsed = DispatchTime.now().uptimeNanoseconds &- started
        statsLock.lock()
        _packets += 1
        if count > 0 { _packetsWithCaptions += 1; _triplets += count }
        _malformed += malformed
        _cues += cues.count
        _parseNanoseconds &+= elapsed
        statsLock.unlock()
        return cues
    }

    /// End of the stream (or of a bounded read): whatever is still held is decoded.
    func finish() -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for entry in reorder.drain() { lastTime = max(lastTime, entry.time); cues += decoder.decode(triplets: entry.triplets, at: entry.time) }
        cues += decoder.finish(at: lastTime)
        statsLock.lock(); _cues += cues.count; statsLock.unlock()
        return cues
    }
}

/// Puts caption data back into presentation order. Pictures are stored in decode order (B-frames come after the picture they
/// follow on screen), but captions must reach the decoder in the order they are shown.
struct CaptionReorderBuffer {
    struct Entry: Equatable {
        var time: Double
        var triplets: [UInt8]
    }

    /// A stream never holds back more than sixteen pictures; with no decode times to go by, this many are kept before the oldest goes on.
    static let window = 16
    private var held: [Entry] = []

    /// `time` is the picture's presentation time, `decodeTime` its decode time (nil when the container has none).
    /// Returns the entries that can no longer be overtaken: a later packet never shows before its own decode time, and decode times
    /// do not go backward, so everything shown before the current decode time is final.
    mutating func push(time: Double?, decodeTime: Double?, triplets: [UInt8]) -> [Entry] {
        if !triplets.isEmpty, let time, time.isFinite {
            var index = held.count
            while index > 0, held[index - 1].time > time { index -= 1 }
            held.insert(Entry(time: time, triplets: triplets), at: index)
        }
        var ready: [Entry] = []
        if let decodeTime, decodeTime.isFinite {
            while let first = held.first, first.time < decodeTime { ready.append(first); held.removeFirst() }
        }
        while held.count > Self.window { ready.append(held.removeFirst()) }
        return ready
    }

    mutating func drain() -> [Entry] {
        defer { held.removeAll() }
        return held
    }

    mutating func reset() { held.removeAll() }
}

extension SubtitleDecoder {
    /// A caption stream's packet (MOV "c608" tracks and the like): cc_data triplets, usually one packet per second or per caption line.
    /// Each field 1 pair takes one frame (1001/30000 s) after the packet's own time, as in an SCC file.
    func decodeCaptions(_ packet: Packet, with decoder: CaptionDecoder) -> [SubtitleCue] {
        let size = Int(packet.pointer.pointee.size)
        guard size >= 3, size <= 1 << 20, let data = packet.pointer.pointee.data else { return [] }
        let bytes = Array(UnsafeBufferPointer(start: data, count: size - size % 3))
        let tick = packet.pointer.pointee.pts != REEL_AV_NOPTS_VALUE ? packet.pointer.pointee.pts : packet.pointer.pointee.dts
        guard let start = FFmpeg.seconds(tick, captionTimeBase).map({ $0 - captionStartOffset }) else { return [] }
        var cues: [SubtitleCue] = []
        for (offset, triplets) in CaptionFile.frames(in: bytes, frameDuration: CaptionFile.sccFrameDuration) {
            cues += decoder.decode(triplets: triplets, at: max(0, start + offset))
        }
        return cues
    }
}
