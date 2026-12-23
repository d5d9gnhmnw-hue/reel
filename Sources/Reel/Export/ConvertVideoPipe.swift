import CFFmpeg
import CoreVideo
import Foundation

/// Decode → filter (cut, resize) → [Core Image] → hardware encode, for the one picture track.
final class VideoPipe: ConvertPipe {
    private unowned let owner: MediaConverter
    private let track: OutTrack
    private let source: UnsafeMutablePointer<AVStream>
    private let spec: VideoEncode
    private let request: ConvertRequest

    private var decoder: UnsafeMutablePointer<AVCodecContext>
    private var decoderIsHardware: Bool
    private var decodedAny = false
    private var lastFrameTS: Int64?
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var graphSource: UnsafeMutablePointer<AVFilterContext>?
    private var graphSink: UnsafeMutablePointer<AVFilterContext>?
    private var graphSignature = ""
    private var graphEnded = false
    private var decodedOnChip: Bool?
    private var graphCopiesFrames = false
    private var encoder: UnsafeMutablePointer<AVCodecContext>?
    private var encoderTimeBase = AVRational(num: 1, den: 90000)
    private var lastEncodedPTS = Int64.min
    /// The time (in the encoder's time base) the even grid of the stated rate is counted from: the first picture's, or that of the last picture beside the grid.
    private var gridStart: Int64?
    /// Seconds the filters took off the source's clock (0 when they left it alone).
    private var takenOff = 0.0
    private let frame = Frame()!
    private let filtered = Frame()!
    private var stage: ColorStage?
    private let frameRate: AVRational
    private let constantRate: Bool
    /// The fps filter hands over pictures at exactly `frameRate`.
    private let evenedByFilter: Bool
    private var cancelled: Bool { owner.interrupt.isCancelled }

    var isOpen: Bool { encoder != nil }

    init(owner: MediaConverter, track: OutTrack, source: UnsafeMutablePointer<AVStream>, encode: VideoEncode, request: ConvertRequest) throws {
        self.owner = owner
        self.track = track
        self.source = source
        self.spec = encode
        self.request = request
        let par = source.pointee.codecpar!
        guard let codec = VideoDecoder.hardwareOnlyDecoder(for: par.pointee.codec_id) ?? avcodec_find_decoder(par.pointee.codec_id) else {
            throw ConvertError.failed("Reel cannot decode this video (\(FFmpeg.codecName(par.pointee.codec_id))).")
        }
        let opened = try Self.openDecoder(codec, par: par, timeBase: source.pointee.time_base, hardware: true)
        decoder = opened.context
        decoderIsHardware = opened.hardware
        let guessed = av_guess_frame_rate(owner.demuxer.context, source, nil)
        var rate = guessed.num > 0 && guessed.den > 0 ? guessed : AVRational(num: 30, den: 1)
        let r = source.pointee.r_frame_rate, a = source.pointee.avg_frame_rate
        var constant = r.num > 0 && a.num > 0 && av_cmp_q(r, a) == 0
        var evened = false
        if let cap = encode.frameRateCap, FFmpeg.rationalDouble(rate) > cap + 0.01 {
            // The fps filter hands the encoder an even rate.
            rate = av_d2q(cap, 100_000)
            constant = true
            evened = true
        }
        frameRate = rate
        constantRate = constant
        evenedByFilter = evened
        if encode.usesCoreImage {
            var burner: SubtitleBurner?
            if let burn = request.burnSubtitle {
                burner = try SubtitleBurner.load(url: request.source, streamIndex: burn, style: request.subtitleStyle, interrupt: owner.interrupt)
            }
            stage = ColorStage(spec: encode, request: request, burn: burner)
            owner.noteStage(stage)
        }
    }

    deinit {
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder
        avcodec_free_context(&d)
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&e)
        var g = graph
        avfilter_graph_free(&g)
    }

    private static func openDecoder(_ codec: UnsafePointer<AVCodec>, par: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational, hardware: Bool)
        throws -> (context: UnsafeMutablePointer<AVCodecContext>, hardware: Bool) {
        guard let ctx = avcodec_alloc_context3(codec) else { throw ConvertError.failed("Out of memory.") }
        var attached = false
        do {
            try FFmpeg.check(avcodec_parameters_to_context(ctx, par), "Could not set up the video decoder")
            ctx.pointee.pkt_timebase = timeBase
            ctx.pointee.thread_count = 0
            ctx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
            if hardware {
                var device: UnsafeMutablePointer<AVBufferRef>?
                if av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0 {
                    ctx.pointee.hw_device_ctx = device
                    ctx.pointee.get_format = reel_get_format_videotoolbox
                    attached = true
                }
            }
            try FFmpeg.check(avcodec_open2(ctx, codec, nil), "Could not open the video decoder")
        } catch {
            var failed: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&failed)
            throw error
        }
        return (ctx, attached)
    }

    // MARK: Input

    func send(_ packet: UnsafeMutablePointer<AVPacket>?) throws {
        while true {
            let r = avcodec_send_packet(decoder, packet)
            if r == REEL_AVERROR_EAGAIN {
                try receiveFrames()
                continue
            }
            if r == REEL_AVERROR_EOF { break }
            if r < 0, r != REEL_AVERROR_INVALIDDATA {
                // VideoToolbox refused this stream before it gave a picture: start again in software.
                if decoderIsHardware, !decodedAny, let packet, try restartInSoftware(), avcodec_send_packet(decoder, packet) >= 0 { break }
                try owner.check(r, "Could not decode the video")
            }
            break
        }
        try receiveFrames()
    }

    private func restartInSoftware() throws -> Bool {
        guard let codec = avcodec_find_decoder(source.pointee.codecpar.pointee.codec_id) else { return false }
        let replacement = try Self.openDecoder(codec, par: source.pointee.codecpar, timeBase: source.pointee.time_base, hardware: false)
        var old: UnsafeMutablePointer<AVCodecContext>? = decoder
        avcodec_free_context(&old)
        decoder = replacement.context
        decoderIsHardware = false
        return true
    }

    func finish() throws {
        // The source's end was sent by the caller (`send(nil)`); drain the filters and the encoder.
        try receiveFrames()
        if let graphSource {
            _ = av_buffersrc_add_frame_flags(graphSource, nil, 0)
            try drainGraph()
        }
        if let encoder {
            _ = avcodec_send_frame(encoder, nil)
            try drainEncoder()
        }
    }

    private var consecutiveDecodeFailures = 0

    private func receiveFrames() throws {
        while true {
            if cancelled { throw ConvertError.cancelled }
            let r = avcodec_receive_frame(decoder, frame.pointer)
            if r == REEL_AVERROR_EAGAIN || r == REEL_AVERROR_EOF { return }
            if r == REEL_AVERROR_INVALIDDATA { continue }
            // A picture that cannot be decoded in the middle of a file (a damaged end, a dropped packet) is skipped, as every player does; the
            // pictures before it are worth keeping. A run of failures with nothing decoded, or too many in a row, is still an error.
            if r < 0, decodedAny, !cancelled, r != REEL_AVERROR_EXIT, consecutiveDecodeFailures < 300 {
                consecutiveDecodeFailures += 1
                return
            }
            try owner.check(r, "Could not decode the video")
            consecutiveDecodeFailures = 0
            decodedAny = true
            defer { frame.unref() }
            // As the player reads it: some files give pictures no presentation time of their own.
            var ts = reel_frame_timestamp(frame.pointer)
            if ts == REEL_AV_NOPTS_VALUE, let last = lastFrameTS { ts = last + max(1, frame.pointer.pointee.duration) }
            frame.pointer.pointee.pts = ts
            if ts != REEL_AV_NOPTS_VALUE { lastFrameTS = ts }
            ColorTags.fill(frame.pointer, from: source.pointee.codecpar)
            try handle(frame.pointer)
        }
    }

    // MARK: Filter graph

    private func handle(_ f: UnsafeMutablePointer<AVFrame>) throws {
        if decodedOnChip == nil { decodedOnChip = f.pointee.hw_frames_ctx != nil }
        let signature = "\(f.pointee.width)x\(f.pointee.height) \(f.pointee.format) \(f.pointee.hw_frames_ctx != nil) \(f.pointee.colorspace.rawValue) \(f.pointee.color_range.rawValue)"
        if graph == nil || signature != graphSignature {
            if graph != nil {
                if let graphSource { _ = av_buffersrc_add_frame_flags(graphSource, nil, 0) }
                try drainGraph()
                var g = graph
                avfilter_graph_free(&g)
                graph = nil
            }
            try buildGraph(sample: f)
            graphEnded = false
            graphSignature = signature
        }
        if graphEnded { return }
        let added = av_buffersrc_add_frame_flags(graphSource, f, 0)
        if added == REEL_AVERROR_EOF { graphEnded = true; return }   // the cut's end was passed
        try FFmpeg.check(added, "Could not filter the picture")
        try drainGraph()
    }

    private func swFormat(of f: UnsafeMutablePointer<AVFrame>) -> AVPixelFormat {
        if let ctx = f.pointee.hw_frames_ctx {
            return ctx.pointee.data.withMemoryRebound(to: AVHWFramesContext.self, capacity: 1) { $0.pointee.sw_format }
        }
        return AVPixelFormat(rawValue: f.pointee.format)
    }

    /// 4:2:2, 4:4:4 and RGB: a color sample on every row.
    private func keepsChromaRows(_ fmt: AVPixelFormat) -> Bool {
        guard let d = av_pix_fmt_desc_get(fmt) else { return false }
        return d.pointee.log2_chroma_h == 0 && d.pointee.nb_components >= 3
    }

    private func bitDepth(_ fmt: AVPixelFormat) -> Int {
        guard let d = av_pix_fmt_desc_get(fmt) else { return 8 }
        return Int(d.pointee.comp.0.depth)
    }

    private func buildGraph(sample f: UnsafeMutablePointer<AVFrame>) throws {
        guard let g = avfilter_graph_alloc() else { throw ConvertError.failed("Out of memory.") }
        g.pointee.nb_threads = 0
        graph = g
        guard let src = avfilter_graph_alloc_filter(g, avfilter_get_by_name("buffer"), "in"),
              let params = av_buffersrc_parameters_alloc() else { throw ConvertError.failed("Could not build the picture filters.") }
        params.pointee.format = f.pointee.format
        params.pointee.width = f.pointee.width
        params.pointee.height = f.pointee.height
        params.pointee.time_base = source.pointee.time_base
        params.pointee.frame_rate = frameRate
        params.pointee.sample_aspect_ratio = f.pointee.sample_aspect_ratio.num > 0 ? f.pointee.sample_aspect_ratio : AVRational(num: 1, den: 1)
        params.pointee.color_space = f.pointee.colorspace
        params.pointee.color_range = f.pointee.color_range
        params.pointee.hw_frames_ctx = f.pointee.hw_frames_ctx
        let setResult = av_buffersrc_parameters_set(src, params)
        av_free(params)
        try FFmpeg.check(setResult, "Could not build the picture filters")
        try FFmpeg.check(avfilter_init_str(src, nil), "Could not build the picture filters")
        var sink: UnsafeMutablePointer<AVFilterContext>?
        try FFmpeg.check(avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", nil, nil, g), "Could not build the picture filters")

        var chain: [String] = []
        let startTrim = owner.plan.trimStart != nil
        let startAbs = owner.cutStart
        if startTrim || owner.cutEndSeconds != nil {
            var t = "trim=start=\(String(format: "%.6f", startAbs))"
            if let end = owner.cutEndSeconds { t += ":end=\(String(format: "%.6f", end))" }
            chain.append(t)
        }
        // The new file starts at 0. The start is below 0 when a broadcast's clock started over in the recording's first minute. Whole ticks, as for the
        // copied tracks: what is taken off here is known exactly, and a subtitle drawn in is looked up with it added back.
        let base = source.pointee.time_base
        let ticks = av_rescale_q(Int64((startAbs * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), base)
        if ticks != 0 { chain.append("setpts=PTS\(ticks > 0 ? "-" : "+")\(abs(ticks))") }
        takenOff = FFmpeg.seconds(ticks, base) ?? 0

        var hwIn = f.pointee.hw_frames_ctx != nil
        let sw = swFormat(of: f)
        if spec.deinterlace {
            // bwdif works on frames in memory: off the video chip first, then the rest of the chain as for a software decode.
            if hwIn { chain.append("hwdownload"); chain.append("format=\(FFmpeg.pixelFormatName(sw) ?? "nv12")") }
            chain.append("bwdif=mode=send_frame:parity=auto:deint=all")
            hwIn = false
        }
        if let cap = spec.frameRateCap { chain.append("fps=\(String(format: "%.5f", cap))") }
        // RGB has no matrix of its own. Left to itself the scaler takes BT.601 for every size, and HD written so is read as BT.709.
        let rgbMatrix = !hwIn && ColorTags.isRGB(sw.rawValue) ? ColorTags.matrix(forRGB: f.pointee) : nil
        let toYUV = rgbMatrix.flatMap { $0.space == AVCOL_SPC_SMPTE170M ? nil : ":out_color_matrix=\($0.filterName):out_range=tv" } ?? ""
        let depth = bitDepth(sw)
        // ProRes is 4:2:2: a source with chroma on every row must not pass through a 4:2:0 picture on the way to the encoder.
        let tenBitMemory = spec.encoder == "prores_videotoolbox" && !spec.toneMap && keepsChromaRows(sw) ? "p210le" : "p010le"
        let wantDepth = spec.tenBit ? 10 : 8
        let sameSize = Int(f.pointee.width) == spec.width && Int(f.pointee.height) == spec.height
        graphCopiesFrames = false
        if spec.usesCoreImage {
            if !hwIn {
                if !toYUV.isEmpty { chain.append("scale=\(toYUV.dropFirst())") }
                chain.append("format=\(tenBitMemory == "p210le" ? "p210le" : (depth > 8 ? "p010le" : "nv12"))")
                graphCopiesFrames = true
            }
        } else if hwIn && (depth == wantDepth || spec.encoder == "prores_videotoolbox") {
            if !sameSize { chain.append("scale_vt=w=\(spec.width):h=\(spec.height)"); chain.append("setsar=1") }
        } else {
            graphCopiesFrames = true
            if hwIn {
                chain.append("hwdownload")
                chain.append("format=\(FFmpeg.pixelFormatName(sw) ?? "nv12")")
            }
            if !sameSize { chain.append("scale=\(spec.width):\(spec.height):flags=bicubic\(toYUV)") }
            else if !toYUV.isEmpty { chain.append("scale=\(toYUV.dropFirst())") }
            chain.append("setsar=1")
            chain.append("format=\(spec.tenBit ? tenBitMemory : "nv12")")
        }
        let description = chain.isEmpty ? "null" : chain.joined(separator: ",")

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
        try FFmpeg.check(avfilter_graph_parse_ptr(g, description, &inputs, &outputs, nil), "Could not build the picture filters (\(description))")
        try FFmpeg.check(avfilter_graph_config(g, nil), "Could not set up the picture filters (\(description))")
        graphSource = src
        graphSink = sink
    }

    private func drainGraph() throws {
        guard let graphSink else { return }
        while true {
            if cancelled { throw ConvertError.cancelled }
            let r = av_buffersink_get_frame(graphSink, filtered.pointer)
            if r == REEL_AVERROR_EAGAIN || r == REEL_AVERROR_EOF { return }
            try FFmpeg.check(r, "Could not filter the picture")
            defer { filtered.unref() }
            try encode(filtered.pointer, base: av_buffersink_get_time_base(graphSink))
        }
    }

    // MARK: Encoder

    private func encode(_ f: UnsafeMutablePointer<AVFrame>, base: AVRational) throws {
        var current = f
        var processed: UnsafeMutablePointer<AVFrame>?
        defer { av_frame_free(&processed) }
        if let stage {
            let out = try stage.process(f, timeBase: base, timestampSeconds: (FFmpeg.seconds(f.pointee.pts, base) ?? 0) + takenOff)
            processed = out
            current = out
        }
        if encoder == nil { try openEncoder(first: current, original: f, base: base) }
        guard let encoder else { return }
        var pts = current.pointee.pts
        if pts != REEL_AV_NOPTS_VALUE {
            pts = av_rescale_q_rnd(pts, base, encoderTimeBase, AVRounding(rawValue: AV_ROUND_NEAR_INF.rawValue | AV_ROUND_PASS_MINMAX.rawValue))
            pts = evenTime(pts)
            if pts <= lastEncodedPTS { pts = lastEncodedPTS + 1 }
            lastEncodedPTS = pts
            current.pointee.pts = pts
        }
        current.pointee.pict_type = AV_PICTURE_TYPE_NONE
        current.pointee.duration = 0
        owner.countFrame()
        while true {
            let r = avcodec_send_frame(encoder, current)
            if r == REEL_AVERROR_EAGAIN { try drainEncoder(); continue }
            try owner.check(r, "The video encoder stopped")
            break
        }
        try drainEncoder()
    }

    /// MKV and FLV keep whole milliseconds, so the pictures of a perfectly even film lie up to a millisecond beside their places: such a picture goes back to its
    /// place at the stated rate. Any other keeps its own time. A film whose rate changes on the way may hold more pictures a second than it states, and counted
    /// in stated pictures each one too many would make all that follow late against the sound.
    private func evenTime(_ pts: Int64) -> Int64 {
        guard constantRate, !evenedByFilter, frameRate.num > 0 else { return pts }
        guard let first = gridStart else { gridStart = pts; return pts }
        let second = Int64(encoderTimeBase.den), rate = Int64(frameRate.num), picture = second * Int64(frameRate.den)   // a picture lasts picture / rate ticks
        let place = first + av_rescale(av_rescale(pts - first, rate, picture), picture, rate)
        if abs(pts - place) <= second / 1000 + 1 { return place }
        gridStart = pts   // a join, or a stretch at another rate: what follows is even again from here
        return pts
    }

    private func drainEncoder() throws {
        guard let encoder, let packet = Packet() else { return }
        while true {
            let r = avcodec_receive_packet(encoder, packet.pointer)
            if r == REEL_AVERROR_EAGAIN || r == REEL_AVERROR_EOF { return }
            try owner.check(r, "The video encoder stopped")
            try owner.emit(packet.pointer, base: encoderTimeBase, track: track)
        }
    }

    private func openEncoder(first f: UnsafeMutablePointer<AVFrame>, original: UnsafeMutablePointer<AVFrame>, base: AVRational) throws {
        guard let codec = avcodec_find_encoder_by_name(spec.encoder) else {
            throw ConvertError.failed("This Mac's video encoder (\(spec.encoder)) is not available.")
        }
        guard let ctx = avcodec_alloc_context3(codec) else { throw ConvertError.failed("Out of memory.") }
        var opened = false
        defer { if !opened { var c: UnsafeMutablePointer<AVCodecContext>? = ctx; avcodec_free_context(&c) } }
        ctx.pointee.width = f.pointee.width
        ctx.pointee.height = f.pointee.height
        ctx.pointee.pix_fmt = AVPixelFormat(rawValue: f.pointee.format)
        if let hw = f.pointee.hw_frames_ctx { ctx.pointee.hw_frames_ctx = av_buffer_ref(hw) }
        ctx.pointee.sample_aspect_ratio = AVRational(num: 1, den: 1)
        let fps = frameRate
        if evenedByFilter, fps.num > 0 {
            encoderTimeBase = av_inv_q(fps)
        } else if constantRate, fps.num > 0, fps.num <= 1_000_000 {
            // Fine enough for every picture's own time, and a picture at the stated rate is a whole number of ticks (23.976 is not in 1/90000).
            encoderTimeBase = AVRational(num: 1, den: fps.num * ((90000 + fps.num - 1) / fps.num))
        } else {
            encoderTimeBase = AVRational(num: 1, den: 90000)
        }
        ctx.pointee.time_base = encoderTimeBase
        ctx.pointee.framerate = fps
        ctx.pointee.gop_size = Int32(min(300, max(12, Int((FFmpeg.rationalDouble(fps) * 2).rounded()))))

        // Color: what the picture says (the stage labels its own, BT.709 after tone mapping). A picture that names nothing is named by its size, as the
        // player reads it: without names the encoder writes no range either, and a full-range picture would be shown as video range.
        let par = source.pointee.codecpar.pointee
        ctx.pointee.color_primaries = f.pointee.color_primaries
        ctx.pointee.color_trc = f.pointee.color_trc
        ctx.pointee.colorspace = f.pointee.colorspace
        ctx.pointee.color_range = f.pointee.color_range != AVCOL_RANGE_UNSPECIFIED ? f.pointee.color_range : AVCOL_RANGE_MPEG
        ColorTags.nameBySize(ctx, width: par.width, height: par.height)
        // An RGB source's matrix was chosen on the way; what goes with it is named too.
        if ColorTags.isRGB(par.format) {
            let sd = ctx.pointee.colorspace == AVCOL_SPC_SMPTE170M
            if ctx.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { ctx.pointee.color_primaries = sd ? AVCOL_PRI_SMPTE170M : AVCOL_PRI_BT709 }
            if ctx.pointee.color_trc == AVCOL_TRC_UNSPECIFIED { ctx.pointee.color_trc = AVCOL_TRC_BT709 }
        }

        if spec.encoder != "prores_videotoolbox" {
            ctx.pointee.flags |= AV_CODEC_FLAG_QSCALE
            ctx.pointee.global_quality = Int32((Self.encoderQuality(request.quality) * Double(FF_QP2LAMBDA)).rounded())
        } else {
            av_opt_set(ctx.pointee.priv_data, "profile", "hq", 0)
        }
        if spec.encoder == "hevc_videotoolbox" {
            av_opt_set(ctx.pointee.priv_data, "profile", spec.tenBit ? "main10" : "main", 0)
            ctx.pointee.codec_tag = 0x3163_7668   // hvc1
        }
        if spec.encoder == "h264_videotoolbox" {
            av_opt_set(ctx.pointee.priv_data, "profile", "high", 0)
            // The encoder's own caption insertion (on by default) makes it fail with "Invalid data found" on any picture that carries closed captions, at
            // every size (measured with FFmpeg's own command line too); it never produced a file. Hardware encoders drop captions here by design: a
            // sidecar keeps them (see ConvertCaptions).
            av_opt_set(ctx.pointee.priv_data, "a53cc", "0", 0)
        }
        if let oc = owner.oc, oc.pointee.oformat.pointee.flags & AVFMT_GLOBALHEADER != 0 { ctx.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER }
        // Hardware only: never fall back to a software encoder behind the owner's back.
        av_opt_set_int(ctx.pointee.priv_data, "allow_sw", 0, 0)

        // HDR brightness data goes to the encoder (and, below, the container).
        let carry: [AVPacketSideDataType] = spec.toneMap ? [] : [AV_PKT_DATA_MASTERING_DISPLAY_METADATA, AV_PKT_DATA_CONTENT_LIGHT_LEVEL, AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT]
        for type in carry {
            Self.copySideData(type, from: source.pointee.codecpar, toContext: ctx)
            if av_packet_side_data_get(ctx.pointee.coded_side_data, ctx.pointee.nb_coded_side_data, type) == nil {
                Self.copyFrameSideData(type, from: original, toContext: ctx)
            }
        }

        let r = avcodec_open2(ctx, codec, nil)
        if r < 0 {
            throw ConvertError.failed("This Mac's video encoder could not start (\(FFmpeg.message(for: r))). Try the other Apple Devices preset.")
        }
        opened = true
        encoder = ctx
        let out = track.stream.pointee.codecpar!
        try FFmpeg.check(avcodec_parameters_from_context(out, ctx), "Could not describe the new picture track")
        for type in carry { Self.copySideData(type, from: source.pointee.codecpar, toParameters: out) }
        // A display matrix (phone video turned by a flag) stays with the picture.
        Self.copySideData(AV_PKT_DATA_DISPLAYMATRIX, from: source.pointee.codecpar, toParameters: out)
        track.stream.pointee.time_base = encoderTimeBase
        track.stream.pointee.avg_frame_rate = fps
        track.stream.pointee.sample_aspect_ratio = AVRational(num: 1, den: 1)
        let hwDecode = decodedOnChip ?? false
        let hwEncode = spec.hardwareEncoder
        let zero = hwDecode && f.pointee.hw_frames_ctx != nil && !graphCopiesFrames
        var text = (hwDecode ? "VideoToolbox decode" : "software decode (\(String(cString: decoder.pointee.codec.pointee.name)))")
        text += stage != nil ? " → Core Image on the GPU" : (graphCopiesFrames ? " → copy to memory" : "")
        text += " → \(spec.encoder)" + (zero ? " (frames stay in video memory, no copy)" : "")
        owner.notePath(decode: hwDecode, encode: hwEncode, zeroCopy: zero, text: text)
        try owner.pipeOpened()
    }

    /// The brightness data HDR10 files carry in the picture stream arrives as frame side data; the encoder and the container want it as stream data.
    static func copyFrameSideData(_ type: AVPacketSideDataType, from frame: UnsafeMutablePointer<AVFrame>, toContext ctx: UnsafeMutablePointer<AVCodecContext>) {
        let frameType: AVFrameSideDataType
        switch type {
        case AV_PKT_DATA_MASTERING_DISPLAY_METADATA: frameType = AV_FRAME_DATA_MASTERING_DISPLAY_METADATA
        case AV_PKT_DATA_CONTENT_LIGHT_LEVEL: frameType = AV_FRAME_DATA_CONTENT_LIGHT_LEVEL
        case AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT: frameType = AV_FRAME_DATA_AMBIENT_VIEWING_ENVIRONMENT
        default: return
        }
        guard let sd = av_frame_get_side_data(frame, frameType), let copy = av_malloc(sd.pointee.size) else { return }
        memcpy(copy, sd.pointee.data, sd.pointee.size)
        if av_packet_side_data_add(&ctx.pointee.coded_side_data, &ctx.pointee.nb_coded_side_data, type, copy, sd.pointee.size, 0) == nil { av_free(copy) }
    }

    static func encoderQuality(_ q: Double) -> Double {
        // The slider's 0...1 becomes VideoToolbox's 0...100 quality: 30 is small and soft, 85 is large and clean.
        30 + min(max(q, 0), 1) * 55
    }

    static func copySideData(_ type: AVPacketSideDataType, from par: UnsafeMutablePointer<AVCodecParameters>, toContext ctx: UnsafeMutablePointer<AVCodecContext>) {
        guard let sd = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data, type) else { return }
        guard let copy = av_malloc(sd.pointee.size) else { return }
        memcpy(copy, sd.pointee.data, sd.pointee.size)
        if av_packet_side_data_add(&ctx.pointee.coded_side_data, &ctx.pointee.nb_coded_side_data, type, copy, sd.pointee.size, 0) == nil { av_free(copy) }
    }

    static func copySideData(_ type: AVPacketSideDataType, from par: UnsafeMutablePointer<AVCodecParameters>, toParameters out: UnsafeMutablePointer<AVCodecParameters>) {
        guard let sd = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data, type) else { return }
        guard av_packet_side_data_get(out.pointee.coded_side_data, out.pointee.nb_coded_side_data, type) == nil else { return }
        guard let copy = av_malloc(sd.pointee.size) else { return }
        memcpy(copy, sd.pointee.data, sd.pointee.size)
        if av_packet_side_data_add(&out.pointee.coded_side_data, &out.pointee.nb_coded_side_data, type, copy, sd.pointee.size, 0) == nil { av_free(copy) }
    }
}
