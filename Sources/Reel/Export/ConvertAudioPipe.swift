import CFFmpeg
import Foundation

/// Decode → mix and resample → encode, for one sound track.
final class AudioPipe: ConvertPipe {
    private unowned let owner: MediaConverter
    private let track: OutTrack
    private let source: UnsafeMutablePointer<AVStream>
    private let spec: AudioEncode
    private var decoder: UnsafeMutablePointer<AVCodecContext>
    private var encoder: UnsafeMutablePointer<AVCodecContext>
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var graphSource: UnsafeMutablePointer<AVFilterContext>?
    private var graphSink: UnsafeMutablePointer<AVFilterContext>?
    private let frame = Frame()!
    private let filtered = Frame()!
    private var graphSignature = ""
    private var lastPTS = Int64.min
    private var cancelled: Bool { owner.interrupt.isCancelled }

    init(owner: MediaConverter, track: OutTrack, source: UnsafeMutablePointer<AVStream>, encode: AudioEncode) throws {
        self.owner = owner
        self.track = track
        self.source = source
        self.spec = encode
        let par = source.pointee.codecpar!
        guard let codec = avcodec_find_decoder(par.pointee.codec_id), let dctx = avcodec_alloc_context3(codec) else {
            throw ConvertError.failed("Reel cannot decode this sound track (\(FFmpeg.codecName(par.pointee.codec_id))).")
        }
        var openedDecoder = false
        defer { if !openedDecoder { var d: UnsafeMutablePointer<AVCodecContext>? = dctx; avcodec_free_context(&d) } }
        try FFmpeg.check(avcodec_parameters_to_context(dctx, par), "Could not set up the sound decoder")
        dctx.pointee.pkt_timebase = source.pointee.time_base
        try FFmpeg.check(avcodec_open2(dctx, codec, nil), "Could not open the sound decoder")
        openedDecoder = true
        decoder = dctx

        guard let enc = avcodec_find_encoder_by_name(encode.encoder) ?? (encode.encoder == "aac_at" ? avcodec_find_encoder_by_name("aac") : nil),
              let ectx = avcodec_alloc_context3(enc) else {
            var d: UnsafeMutablePointer<AVCodecContext>? = dctx
            avcodec_free_context(&d)
            throw ConvertError.failed("The sound encoder (\(encode.encoder)) is not available.")
        }
        encoder = ectx
        do {
            try Self.configure(encoder: ectx, codec: enc, decoder: dctx, spec: encode)
            if let oc = owner.oc, oc.pointee.oformat.pointee.flags & AVFMT_GLOBALHEADER != 0 { ectx.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER }
            try FFmpeg.check(avcodec_open2(ectx, enc, nil), "Could not start the sound encoder")
            try FFmpeg.check(avcodec_parameters_from_context(track.stream.pointee.codecpar, ectx), "Could not describe the new sound track")
        } catch {
            var d: UnsafeMutablePointer<AVCodecContext>? = dctx
            avcodec_free_context(&d)
            var e: UnsafeMutablePointer<AVCodecContext>? = ectx
            avcodec_free_context(&e)
            throw error
        }
        track.stream.pointee.codecpar.pointee.codec_tag = 0
        track.stream.pointee.time_base = ectx.pointee.time_base
    }

    deinit {
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder
        avcodec_free_context(&d)
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&e)
        var g = graph
        avfilter_graph_free(&g)
    }

    // MARK: Encoder choices

    private static func supported<T>(_ codec: UnsafePointer<AVCodec>, _ config: AVCodecConfig, as type: T.Type) -> [T]? {
        var raw: UnsafeRawPointer?
        var count: Int32 = 0
        guard avcodec_get_supported_config(nil, codec, config, 0, &raw, &count) >= 0, let raw, count > 0 else { return nil }
        let typed = raw.assumingMemoryBound(to: T.self)
        return (0..<Int(count)).map { typed[$0] }
    }

    private static func configure(encoder ctx: UnsafeMutablePointer<AVCodecContext>, codec: UnsafePointer<AVCodec>,
                                  decoder dec: UnsafeMutablePointer<AVCodecContext>, spec: AudioEncode) throws {
        // Sample rate.
        var rate = dec.pointee.sample_rate > 0 ? dec.pointee.sample_rate : 48000
        if let rates = supported(codec, AV_CODEC_CONFIG_SAMPLE_RATE, as: Int32.self), !rates.contains(rate) {
            rate = rates.min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 48000
        }
        if spec.encoder == "aac_at", rate > 48000 { rate = 48000 }
        ctx.pointee.sample_rate = rate
        ctx.pointee.time_base = AVRational(num: 1, den: rate)

        // Channel layout: the source's when the encoder takes it, else the encoder's own layout with the same number of channels.
        var wanted = AVChannelLayout()
        let channels = Int32(max(1, min(Int(dec.pointee.ch_layout.nb_channels), spec.channels)))
        if dec.pointee.ch_layout.order != AV_CHANNEL_ORDER_UNSPEC, dec.pointee.ch_layout.nb_channels == channels {
            av_channel_layout_copy(&wanted, &dec.pointee.ch_layout)
        } else {
            av_channel_layout_default(&wanted, channels)
        }
        if let layouts = supported(codec, AV_CODEC_CONFIG_CHANNEL_LAYOUT, as: AVChannelLayout.self) {
            if !layouts.contains(where: { var a = $0; return av_channel_layout_compare(&a, &wanted) == 0 }) {
                if let match = layouts.first(where: { $0.nb_channels == channels }) {
                    av_channel_layout_uninit(&wanted)
                    var m = match
                    av_channel_layout_copy(&wanted, &m)
                } else if let first = layouts.last(where: { $0.nb_channels <= channels }) ?? layouts.first {
                    av_channel_layout_uninit(&wanted)
                    var m = first
                    av_channel_layout_copy(&wanted, &m)
                }
            }
        }
        av_channel_layout_copy(&ctx.pointee.ch_layout, &wanted)
        av_channel_layout_uninit(&wanted)

        // Sample format, by what the encoder holds and how deep the source is.
        let bits = max(Int(dec.pointee.bits_per_raw_sample), Int(av_get_bytes_per_sample(dec.pointee.sample_fmt)) * 8)
        let deep = bits > 16
        let preferred: [AVSampleFormat]
        switch spec.encoder {
        case "aac_at": preferred = [AV_SAMPLE_FMT_S16]
        case "alac": preferred = deep ? [AV_SAMPLE_FMT_S32P, AV_SAMPLE_FMT_S16P] : [AV_SAMPLE_FMT_S16P, AV_SAMPLE_FMT_S32P]
        case "flac": preferred = deep ? [AV_SAMPLE_FMT_S32, AV_SAMPLE_FMT_S16] : [AV_SAMPLE_FMT_S16, AV_SAMPLE_FMT_S32]
        case "pcm_s24le": preferred = [AV_SAMPLE_FMT_S32]
        default: preferred = [AV_SAMPLE_FMT_FLTP, AV_SAMPLE_FMT_S16P, AV_SAMPLE_FMT_S16, AV_SAMPLE_FMT_FLT]
        }
        let available = supported(codec, AV_CODEC_CONFIG_SAMPLE_FORMAT, as: AVSampleFormat.self)
        let chosen = preferred.first { fmt in available?.contains(fmt) ?? true } ?? available?.first ?? AV_SAMPLE_FMT_S16
        ctx.pointee.sample_fmt = chosen
        if (spec.encoder == "flac" || spec.encoder == "alac") && deep { ctx.pointee.bits_per_raw_sample = 24 }
        if !["alac", "flac", "pcm_s24le"].contains(spec.encoder) { ctx.pointee.bit_rate = Int64(spec.bitRate) }
    }

    // MARK: Packets

    func send(_ packet: UnsafeMutablePointer<AVPacket>?) throws {
        while true {
            let r = avcodec_send_packet(decoder, packet)
            if r == REEL_AVERROR_EAGAIN { try receive(); continue }
            if r == REEL_AVERROR_EOF { break }
            if r < 0, !leavesOut(r) { try owner.check(r, "Could not decode the sound") }
            break
        }
        try receive()
        if packet == nil, let waiting = doubted { doubted = nil; try mix(waiting.pointer, silence: holes.settle(next: nil)) }
        if packet == nil, let graphSource {
            _ = av_buffersrc_add_frame_flags(graphSource, nil, 0)
            try drainGraph()
        }
    }

    /// Pieces of sound in a row that could not be decoded, and whether any could.
    private var refusedInARow = 0, decodedAny = false

    /// Whether the conversion goes on without a piece of sound the decoder refused: a damaged one, as for pictures. What follows it keeps its time.
    private func leavesOut(_ code: Int32) -> Bool {
        if code == REEL_AVERROR_INVALIDDATA { return true }
        // (The AC-3 decoder has codes of its own for data it can make nothing of: 0x1030C0A to 0x7030C0A below zero.)
        guard decodedAny || -Int(code) & 0xFFFFFF == 0x030C0A, !cancelled, code != REEL_AVERROR_EXIT, code != -ENOMEM else { return false }
        refusedInARow += 1
        return refusedInARow <= ExportPictureDecoder.mostRefused
    }

    /// Some sound reached the encoder (flushing one that got none makes it write its lead-in: a file with no sound that looks whole).
    private var encodedSound = false

    func finish() throws {
        guard encodedSound else { return }
        _ = avcodec_send_frame(encoder, nil)
        try drainEncoder()
    }

    private func receive() throws {
        while true {
            if cancelled { throw ConvertError.cancelled }
            let r = avcodec_receive_frame(decoder, frame.pointer)
            if r == REEL_AVERROR_EAGAIN || r == REEL_AVERROR_EOF { return }
            if r < 0, leavesOut(r) { continue }
            try owner.check(r, "Could not decode the sound")
            refusedInARow = 0
            decodedAny = true
            defer { frame.unref() }
            // Sound that never came (a broadcast with faults) leaves a hole in the times. Players count sound by its samples: without silence in the hole
            // everything after it would come early, to the end.
            let f = frame.pointer
            let time = owner.soundHasTimes && f.pointee.pts != REEL_AV_NOPTS_VALUE ? FFmpeg.seconds(f.pointee.pts, source.pointee.time_base) : nil
            if let waiting = doubted {
                doubted = nil
                try mix(waiting.pointer, silence: holes.settle(next: time, picture: owner.pictureReadTo))
            }
            let place = holes.place(time: time, length: Double(f.pointee.nb_samples) / Double(max(1, f.pointee.sample_rate)))
            if place.hold, let copy = Frame() { av_frame_ref(copy.pointer, f); doubted = copy; continue }
            try mix(f, silence: place.silence)
        }
    }

    private var holes = SoundHoles()
    /// A piece whose time is far from where it was expected: the next one tells whether it is right.
    private var doubted: Frame?

    /// Where the last piece ended, in the source's times.
    private var soundEnd: Double?

    private func mix(_ frame: UnsafeMutablePointer<AVFrame>, silence: Double) throws {
        let base = source.pointee.time_base
        if frame.pointee.pts == REEL_AV_NOPTS_VALUE {
            // (Of the pieces of one packet only the first has a time: Monkey's Audio, WMA Pro.)
            soundEnd = soundEnd.map { $0 + Double(frame.pointee.nb_samples) / Double(max(1, frame.pointee.sample_rate)) }
        } else if owner.soundHasTimes, frame.pointee.sample_rate > 0, let time = FFmpeg.seconds(frame.pointee.pts, base) {
            // A wrong time (nothing was missing, and the clock did not start over): the piece follows the one before it, or all sound after it would be late.
            let due = (soundEnd ?? time) + silence, wrong = abs(time - due) >= SoundHoles.jump && abs(time - due) <= SoundHoles.longest
            if wrong { frame.pointee.pts = av_rescale_q(Int64((due * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), base) }
            soundEnd = (wrong ? due : time) + Double(frame.pointee.nb_samples) / Double(frame.pointee.sample_rate)
        }
        var left = Int64((silence * Double(frame.pointee.sample_rate)).rounded())
        while left > 0, let quiet = Frame() {
            let q = quiet.pointer, count = min(left, 8192)
            q.pointee.format = frame.pointee.format
            q.pointee.sample_rate = frame.pointee.sample_rate
            av_channel_layout_copy(&q.pointee.ch_layout, &frame.pointee.ch_layout)
            q.pointee.nb_samples = Int32(count)
            try FFmpeg.check(av_frame_get_buffer(q, 0), "Out of memory")
            av_samples_set_silence(q.pointee.extended_data, 0, Int32(count), q.pointee.ch_layout.nb_channels, AVSampleFormat(rawValue: q.pointee.format))
            q.pointee.pts = frame.pointee.pts - av_rescale_q(left, AVRational(num: 1, den: frame.pointee.sample_rate), source.pointee.time_base)
            try mix(q)
            left -= count
        }
        try mix(frame)
    }

    private func mix(_ frame: UnsafeMutablePointer<AVFrame>) throws {
        do {
            let signature = "\(frame.pointee.format) \(frame.pointee.sample_rate) \(frame.pointee.ch_layout.nb_channels)"
            if graph == nil || signature != graphSignature {
                if graph != nil, let graphSource {
                    _ = av_buffersrc_add_frame_flags(graphSource, nil, 0)
                    try drainGraph(rebuilding: true)
                    var g = graph
                    avfilter_graph_free(&g)
                    graph = nil
                }
                try buildGraph(sample: frame)
                graphSignature = signature
            }
            let added = av_buffersrc_add_frame_flags(graphSource, frame, 0)
            if added == REEL_AVERROR_EOF { return }   // the cut's end was passed
            try FFmpeg.check(added, "Could not mix the sound")
            try drainGraph()
        }
    }

    private func buildGraph(sample f: UnsafeMutablePointer<AVFrame>) throws {
        guard let g = avfilter_graph_alloc() else { throw ConvertError.failed("Out of memory.") }
        graph = g
        var layout = f.pointee.ch_layout
        if layout.order == AV_CHANNEL_ORDER_UNSPEC { av_channel_layout_default(&layout, layout.nb_channels) }
        let layoutText = FFmpeg.channelLayoutDescription(&layout)
        let formatName = String(cString: av_get_sample_fmt_name(AVSampleFormat(rawValue: f.pointee.format)))
        let tb = source.pointee.time_base
        let args = "time_base=\(tb.num)/\(tb.den):sample_rate=\(f.pointee.sample_rate):sample_fmt=\(formatName):channel_layout=\(layoutText)"
        var src: UnsafeMutablePointer<AVFilterContext>?
        try FFmpeg.check(avfilter_graph_create_filter(&src, avfilter_get_by_name("abuffer"), "in", args, nil, g), "Could not build the sound filters")
        var sink: UnsafeMutablePointer<AVFilterContext>?
        try FFmpeg.check(avfilter_graph_create_filter(&sink, avfilter_get_by_name("abuffersink"), "out", nil, nil, g), "Could not build the sound filters")

        var chain: [String] = []
        if request.hasTrim {
            var t = "atrim=start=\(String(format: "%.6f", owner.cutStart))"
            if let end = owner.cutEndSeconds { t += ":end=\(String(format: "%.6f", end))" }
            chain.append(t)
        }
        // (Below 0 when a broadcast's clock started over in the recording's first minute.)
        if abs(owner.cutStart) > 0.0001 { chain.append("asetpts=PTS-\(String(format: "%.6f", owner.cutStart))/TB") }
        var outLayout = encoder.pointee.ch_layout
        let outText = FFmpeg.channelLayoutDescription(&outLayout)
        let fmtName = String(cString: av_get_sample_fmt_name(encoder.pointee.sample_fmt))
        chain.append("aformat=sample_fmts=\(fmtName):sample_rates=\(encoder.pointee.sample_rate):channel_layouts=\(outText)")

        var outputs = avfilter_inout_alloc()
        var inputs = avfilter_inout_alloc()
        outputs?.pointee.name = av_strdup("in")
        outputs?.pointee.filter_ctx = src
        outputs?.pointee.pad_idx = 0
        outputs?.pointee.next = nil
        inputs?.pointee.name = av_strdup("out")
        inputs?.pointee.filter_ctx = sink
        inputs?.pointee.pad_idx = 0
        inputs?.pointee.next = nil
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        let description = chain.joined(separator: ",")
        try FFmpeg.check(avfilter_graph_parse_ptr(g, description, &inputs, &outputs, nil), "Could not build the sound filters (\(description))")
        try FFmpeg.check(avfilter_graph_config(g, nil), "Could not set up the sound filters (\(description))")
        if let enc = encoder.pointee.codec, enc.pointee.capabilities & AV_CODEC_CAP_VARIABLE_FRAME_SIZE == 0, encoder.pointee.frame_size > 0, let sink {
            av_buffersink_set_frame_size(sink, UInt32(encoder.pointee.frame_size))
        }
        graphSource = src
        graphSink = sink
    }

    private var request: ConvertRequestView { ConvertRequestView(owner: owner) }

    private func drainGraph(rebuilding: Bool = false) throws {
        guard let graphSink else { return }
        while true {
            if cancelled { throw ConvertError.cancelled }
            let r = av_buffersink_get_frame(graphSink, filtered.pointer)
            if r == REEL_AVERROR_EAGAIN || r == REEL_AVERROR_EOF { return }
            try FFmpeg.check(r, "Could not mix the sound")
            defer { filtered.unref() }
            // The sound changed its form and more follows: a short last piece would be taken for the end of the sound, and nothing after it accepted.
            if rebuilding, encoder.pointee.frame_size > 0, encoder.pointee.codec.pointee.capabilities & AV_CODEC_CAP_VARIABLE_FRAME_SIZE == 0,
               filtered.pointer.pointee.nb_samples < encoder.pointee.frame_size { continue }
            if filtered.pointer.pointee.pts != REEL_AV_NOPTS_VALUE {
                let sinkBase = av_buffersink_get_time_base(graphSink)
                if sinkBase.num != encoder.pointee.time_base.num || sinkBase.den != encoder.pointee.time_base.den {
                    filtered.pointer.pointee.pts = av_rescale_q(filtered.pointer.pointee.pts, sinkBase, encoder.pointee.time_base)
                }
                if filtered.pointer.pointee.pts <= lastPTS, lastPTS != Int64.min {
                    filtered.pointer.pointee.pts = lastPTS + Int64(filtered.pointer.pointee.nb_samples)
                }
                lastPTS = filtered.pointer.pointee.pts
            }
            while true {
                let s = avcodec_send_frame(encoder, filtered.pointer)
                if s == REEL_AVERROR_EAGAIN { try drainEncoder(); continue }
                try owner.check(s, "The sound encoder stopped")
                encodedSound = true
                break
            }
            try drainEncoder()
        }
    }

    private func drainEncoder() throws {
        guard let packet = Packet() else { return }
        while true {
            let r = avcodec_receive_packet(encoder, packet.pointer)
            if r == REEL_AVERROR_EAGAIN || r == REEL_AVERROR_EOF { return }
            try owner.check(r, "The sound encoder stopped")
            try owner.emit(packet.pointer, base: encoder.pointee.time_base, track: track)
        }
    }
}

/// What the pipes need to know about the cut without owning the request.
struct ConvertRequestView {
    let owner: MediaConverter
    var hasTrim: Bool { owner.plan.trimStart != nil || owner.plan.trimEnd != nil }
}

/// Text subtitles → the MP4 text format.
final class SubtitlePipe: ConvertPipe {
    private unowned let owner: MediaConverter
    private let track: OutTrack
    private let source: UnsafeMutablePointer<AVStream>
    private var decoder: UnsafeMutablePointer<AVCodecContext>
    private var encoder: UnsafeMutablePointer<AVCodecContext>

    init(owner: MediaConverter, track: OutTrack, source: UnsafeMutablePointer<AVStream>, encoderName: String) throws {
        self.owner = owner
        self.track = track
        self.source = source
        let par = source.pointee.codecpar!
        guard let codec = avcodec_find_decoder(par.pointee.codec_id), let dctx = avcodec_alloc_context3(codec),
              let enc = avcodec_find_encoder_by_name(encoderName), let ectx = avcodec_alloc_context3(enc) else {
            throw ConvertError.failed("Reel cannot convert this subtitle track.")
        }
        decoder = dctx
        encoder = ectx
        do {
            try FFmpeg.check(avcodec_parameters_to_context(dctx, par), "Could not set up the subtitle decoder")
            dctx.pointee.pkt_timebase = source.pointee.time_base
            try FFmpeg.check(avcodec_open2(dctx, codec, nil), "Could not open the subtitle decoder")
            ectx.pointee.time_base = AVRational(num: 1, den: 1000)
            if dctx.pointee.subtitle_header_size > 0, let header = dctx.pointee.subtitle_header {
                ectx.pointee.subtitle_header = av_malloc(Int(dctx.pointee.subtitle_header_size) + 1).map { raw in
                    let p = raw.assumingMemoryBound(to: UInt8.self)
                    memcpy(p, header, Int(dctx.pointee.subtitle_header_size))
                    p[Int(dctx.pointee.subtitle_header_size)] = 0
                    return p
                }
                ectx.pointee.subtitle_header_size = dctx.pointee.subtitle_header_size
            }
            try FFmpeg.check(avcodec_open2(ectx, enc, nil), "Could not start the subtitle encoder")
            try FFmpeg.check(avcodec_parameters_from_context(track.stream.pointee.codecpar, ectx), "Could not describe the subtitle track")
        } catch {
            var d: UnsafeMutablePointer<AVCodecContext>? = dctx
            avcodec_free_context(&d)
            var e: UnsafeMutablePointer<AVCodecContext>? = ectx
            avcodec_free_context(&e)
            throw error
        }
        track.stream.pointee.codecpar.pointee.codec_tag = 0
        track.stream.pointee.time_base = AVRational(num: 1, den: 1000)
    }

    deinit {
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder
        avcodec_free_context(&d)
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&e)
    }

    func send(_ packet: UnsafeMutablePointer<AVPacket>?) throws {
        guard let packet else { return }
        var sub = AVSubtitle()
        var got: Int32 = 0
        let r = avcodec_decode_subtitle2(decoder, &sub, &got, packet)
        if r < 0 || got == 0 { return }
        defer { avsubtitle_free(&sub) }
        guard sub.pts != REEL_AV_NOPTS_VALUE else { return }
        var start = Double(sub.pts) / 1_000_000 + Double(sub.start_display_time) / 1000
        var duration = Double(sub.end_display_time - sub.start_display_time) / 1000
        if duration <= 0 {
            duration = packet.pointee.duration > 0 ? (FFmpeg.seconds(packet.pointee.duration, source.pointee.time_base) ?? 3) : 3
        }
        var end = start + duration
        if end <= owner.cutStart { return }
        if let cutEnd = owner.cutEndSeconds, start >= cutEnd { return }
        if let cutEnd = owner.cutEndSeconds { end = min(end, cutEnd) }
        start = max(start, owner.cutStart)
        if String(cString: encoder.pointee.codec.pointee.name) == "mov_text" {
            let texts = (0..<Int(sub.num_rects)).compactMap { sub.rects[$0]?.pointee.ass.map { String(cString: $0) } }.filter(Self.hasWords)
            guard !texts.isEmpty else { return }
            try flush(until: start)
            lines.append((start, end, texts.map { Line(ass: $0, words: Self.words($0)) }))
            return
        }
        try write(&sub, start: start, end: end)
    }

    /// Lines still waiting for the ones that show at the same time. An MP4 holds one after the other: two that overlap would push each other along.
    private struct Line { let ass: String, words: String }
    private var lines: [(start: Double, end: Double, texts: [Line])] = []

    /// What a line says, without what it says about its looks.
    private static func words(_ ass: String) -> String {
        String(ass.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false).last ?? "").replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
    }

    /// Drawings are written as text too ("m 0 0 l 100 0").
    private static func hasWords(_ ass: String) -> Bool { ass.range(of: #"\\p[1-9]"#, options: .regularExpression) == nil }

    /// Writes what stands on screen before `time`, a new line of text whenever one comes or goes.
    private func flush(until time: Double) throws {
        while let start = lines.map(\.start).min(), start < time {
            let next = min(time, lines.map(\.end).min() ?? time, lines.map(\.start).filter { $0 > start }.min() ?? time)
            // (A drawn sign is often several lines of the same words over each other: they are one here.)
            var said = Set<String>()
            let shown = lines.filter { $0.start <= start }.flatMap(\.texts).filter { said.insert($0.words).inserted }.map(\.ass)
            try write(shown, start: start, end: next)
            lines = lines.compactMap { $0.end <= next ? nil : (max($0.start, next), $0.end, $0.texts) }
        }
    }

    /// Lines that show together, one under the other, each with its own look (which would run on into the next one in one long line).
    private func write(_ texts: [String], start: Double, end: Double) throws {
        let chars = texts.enumerated().map { strdup($1 + ($0 < texts.count - 1 ? "\\N" : "")) }
        defer { chars.forEach { free($0) } }
        var rects = chars.map { text in var rect = AVSubtitleRect(); rect.type = SUBTITLE_ASS; rect.ass = text; return rect }
        try rects.withUnsafeMutableBufferPointer { all in
            var list = all.indices.map { UnsafeMutablePointer<AVSubtitleRect>?.some(all.baseAddress! + $0) }
            try list.withUnsafeMutableBufferPointer {
                var sub = AVSubtitle()
                sub.num_rects = UInt32(all.count)
                sub.rects = $0.baseAddress
                try write(&sub, start: start, end: end)
            }
        }
    }

    private func write(_ sub: UnsafePointer<AVSubtitle>, start: Double, end: Double) throws {
        let size = 32 * 1024
        guard let buffer = av_malloc(size) else { return }
        defer { av_free(buffer) }
        let n = avcodec_encode_subtitle(encoder, buffer.assumingMemoryBound(to: UInt8.self), Int32(size), sub)
        if n <= 0 { return }
        guard let out = Packet() else { return }
        try FFmpeg.check(av_new_packet(out.pointer, n), "Out of memory")
        memcpy(out.pointer.pointee.data, buffer, Int(n))
        let ms = Int64(((start - owner.cutStart) * 1000).rounded())
        out.pointer.pointee.pts = ms
        out.pointer.pointee.dts = ms
        out.pointer.pointee.duration = max(1, Int64(((end - start) * 1000).rounded()))
        try owner.emit(out.pointer, base: AVRational(num: 1, den: 1000), track: track)
    }

    func finish() throws { try flush(until: .infinity) }
}
