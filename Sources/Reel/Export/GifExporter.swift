import CFFmpeg
import Foundation

/// File ▸ Export ▸ Animated GIF…: the A–B range of the open video as a looping GIF. Two passes through the linked libavfilter: the first
/// reads the range and builds the best 256 colors for it (`palettegen`), the second reads it again and maps every picture onto that palette
/// (`paletteuse`, ordered dither). Nothing but one picture is held at a time, so a 30 s range costs the same memory as a 1 s one.
/// Bounded on purpose: at most 30 s, three widths, three frame rates. HDR sources are refused (a GIF has no way to show them).
final class GifExporter {
    static let maximumSeconds = 30.0
    static let widths = [320, 480, 640]
    static let frameRates = [10, 15, 24]

    struct Options: Equatable {
        var width = 480
        var frameRate = 15
        var start = 0.0
        var end = 0.0
        /// The window's Video menu: rotation, mirror and crop (Remove Black Bars is a crop), and the Video Adjustments sliders. Nil/neutral: untouched.
        var picture = ConvertPicture.neutral
        var adjustments: PictureAdjustments?
        /// Subtitle streams of the file drawn into the pictures (the chosen one, then the second one), and the style they are drawn in.
        var burnStreams: [Int] = []
        var subtitleStyle = ConvertSubtitleStyle()

        /// The range, cut to the limit.
        var seconds: Double { min(Self.limit, max(0, end - start)) }
        private static var limit: Double { GifExporter.maximumSeconds }
    }

    struct Result: Sendable {
        var url: URL
        var bytes: Int
        var frames: Int
        var width: Int
        var height: Int
        /// Seconds of video made into the GIF, the time it took (both passes), and whether VideoToolbox decoded the pictures.
        var mediaSeconds: Double
        var elapsed: Double
        var hardwareDecode: Bool
        /// Pictures that could not be decoded are missing.
        var leftOutPictures = false
        var speed: Double { elapsed > 0 ? mediaSeconds * 2 / elapsed : 0 }
    }

    /// Why the open video cannot become a GIF (nil when it can).
    static func refusal(info: MediaInfo?, rangeStart: Double?, rangeEnd: Double?) -> String? {
        guard let info, let video = info.primaryVideo else { return "Open a video first." }
        if video.isHDR { return "A GIF cannot show HDR colors. Use Export Clip… to make a small SDR video instead." }
        guard let a = rangeStart, let b = rangeEnd, b - a >= ABLoop.minimumLength else { return "Set an A–B range first (Playback ▸ A–B Loop)." }
        return nil
    }

    /// A rough size before the work is done: a GIF's size depends on the picture, so this is the middle of what the test clips gave.
    static func estimatedBytes(width: Int, aspect: Double, frameRate: Int, seconds: Double) -> Int {
        let height = max(2, Int((Double(width) / max(0.1, aspect)).rounded()) & ~1)
        let frames = max(1, Int((seconds * Double(frameRate)).rounded()))
        return Int(Double(frames * width * height) * bytesPerPixel)
    }
    /// Measured on this Mac: a busy test pattern gave 0.11 bytes per pixel and flat color bands 0.0006; footage lands in between, so the sheet says "about".
    static let bytesPerPixel = 0.12

    let url: URL
    let destination: URL
    private(set) var options: Options
    let interrupt: IOInterruptToken
    var onProgress: (@Sendable (Double) -> Void)?
    /// Whether VideoToolbox decoded the pictures (known from the first picture on).
    private(set) var hardwareDecode = false
    private var leftOutPictures = false
    private var framesWritten = 0
    /// Where the file ends on the player's clock (0: it does not say).
    private var fileSeconds = 0.0
    /// The hidden file the GIF is written to; it replaces the destination in one step when it is whole.
    private var writePath: String { (folder?.file(partialURL) ?? partialURL).path }
    /// The folder it goes into, which may get a new name while the work goes on.
    private var folder: TargetFolder?
    private lazy var partialURL: URL = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).reel-partial-\(UUID().uuidString.prefix(8))")
    private var burner: BurnInSource?
    /// What the picture stage did, for the sheet and the command line ("" when it had nothing to do).
    private(set) var pictureSummary = ""
    private var outWidth = 0, outHeight = 0

    init(source: URL, destination: URL, options: Options, interrupt: IOInterruptToken = IOInterruptToken()) {
        self.url = source
        self.destination = destination
        self.options = options
        self.interrupt = interrupt
    }

    // MARK: Running

    func run() throws -> Result {
        let awake = KeepAwake.shared.hold()
        defer { awake.release() }
        _ = FFmpeg.configure
        guard options.width > 0, options.frameRate > 0, options.seconds >= 0.1 else { throw ConvertError.cannot("The range is too short for a GIF.") }
        if ConvertNaming.sameFile(url, destination) { throw ConvertError.wouldOverwriteSource }
        try ExportTarget.refuseFolder(destination)
        let started = Date()
        let original = SourceGuard(url)
        PartialFiles.sweepLeft(in: destination.deletingLastPathComponent())
        let target = TargetFolder(destination.deletingLastPathComponent())
        folder = target
        // Only the file that is there now, which the save panel asked about, may be replaced.
        let replaceable = Replaceable.now(destination)
        PartialFiles.add(partialURL)
        defer { PartialFiles.remove(partialURL, now: target.file(partialURL)) }
        let saved: URL
        do {
            try turnLikeTheWindow()
            burner = try loadBurner()
            let palette = try palettePass()
            try writePass(palette: palette)
            if interrupt.isCancelled { throw ConvertError.cancelled }
            if !original.isStillWhole { throw ConvertError.failed(SourceGuard.message) }
            saved = try target.moveIntoPlace(partialURL, as: destination, replaceable: replaceable)
        } catch {
            try? FileManager.default.removeItem(at: target.file(partialURL))
            throw error
        }
        let bytes = (try? saved.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Result(url: saved, bytes: bytes, frames: framesWritten, width: outWidth, height: outHeight, mediaSeconds: options.seconds,
                      elapsed: Date().timeIntervalSince(started), hardwareDecode: hardwareDecode, leftOutPictures: leftOutPictures)
    }

    private var cancelled: Bool { interrupt.isCancelled }

    /// A file stored sideways (a phone video with a rotation flag) shows upright in the window; a GIF has no flag to carry, so the quarter turns of
    /// the flag are added to the picture's own turns here (the crop and mirrors are already in stored space).
    private func turnLikeTheWindow() throws {
        guard let info = try? MediaProbe.probe(url, sharesNetworkSession: false) else { return }
        fileSeconds = info.duration
        let turns = Self.fileTurnsClockwise(rotation: info.primaryVideo?.rotation ?? 0)
        guard turns != 0 else { return }
        var picture = options.picture
        picture.rotationDegrees = (picture.rotationDegrees + turns * 90) % 360
        options.picture = picture
    }

    /// Clockwise quarter turns a counterclockwise rotation flag stands for.
    static func fileTurnsClockwise(rotation: Double) -> Int {
        let ccw = ((Int((rotation / 90).rounded()) % 4) + 4) % 4
        return (4 - ccw) % 4
    }

    /// The chosen subtitle (bottom) and the second one (top), each read whole on its own demuxer.
    private func loadBurner() throws -> BurnInSource? {
        guard !options.burnStreams.isEmpty else { return nil }
        var parts: [BurnInSource] = []
        for (n, stream) in options.burnStreams.prefix(2).enumerated() {
            let style = options.burnStreams.count > 1 ? options.subtitleStyle.ofTwo(second: n == 1) : options.subtitleStyle
            parts.append(try SubtitleBurner.load(url: url, streamIndex: stream, style: style, interrupt: interrupt))
        }
        return parts.count == 1 ? parts[0] : CompositeBurn(parts)
    }

    // MARK: Decoding

    /// Decodes the range and hands every picture on. Returns when the range's end is passed or the file ends.
    private func decode(_ body: (UnsafeMutablePointer<AVFrame>, AVRational, Double) throws -> Void) throws {
        let demuxer: Demuxer
        do { demuxer = try Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: false) } catch { throw cancelled ? ConvertError.cancelled : ConvertError.failed("Reel could not read this video.") }
        let ic = demuxer.context
        let index = Int(av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        guard index >= 0 else { throw ConvertError.cannot("This file has no picture.") }
        demuxer.setActiveStreams([index])
        // The times asked for are the player's (a recording whose clock jumps), and the decoder is new where the jump ends.
        demuxer.joinTimeline(readingThrough: true)
        demuxer.dropsLeadingPictures = true
        // A bare picture stream has no times: its pictures are counted from the first one.
        let untimed = ic.pointee.iformat.pointee.flags & AVFMT_NOTIMESTAMPS != 0
        if options.start > 0.05, !untimed { try demuxer.seek(to: max(0, options.start - 0.5)) }
        let stream = demuxer.stream(index)
        guard let codec = avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id) else { throw ConvertError.failed("Reel cannot decode this video.") }
        let decoder = try ExportPictureDecoder(codec, stream: stream, interrupt: interrupt)
        if untimed { decoder.firstTime = 0 }
        defer { if decoder.leftOut { leftOutPictures = true } }
        let base = stream.pointee.time_base
        let offset = demuxer.startOffsetSeconds
        let endTime = options.start + options.seconds
        var done = false
        // What stands on screen at the two ends of the range (a screen recording) is a picture of the GIF too.
        func ticks(_ seconds: Double) -> Int64 { av_rescale_q(Int64((seconds * 1_000_000).rounded()), AVRational(num: 1, den: 1_000_000), base) }
        let standing = StandingPicture(start: ticks(options.start + offset), end: fileSeconds > 0 ? ticks(min(endTime, fileSeconds) + offset) : nil, timeBase: base,
                                       rate: AVRational(num: Int32(options.frameRate), den: 1), exactStart: true)

        func pass(_ picture: UnsafeMutablePointer<AVFrame>) throws {
            guard !done, let seconds = FFmpeg.seconds(picture.pointee.pts, base) else { return }
            let t = seconds - offset
            if t > endTime + 0.05 { done = true; return }
            if picture.pointee.hw_frames_ctx != nil { hardwareDecode = true }
            ColorTags.fill(picture, from: stream.pointee.codecpar)
            // Untagged pictures are read the way the player reads them (the filters would otherwise assume BT.601 for every size).
            if picture.pointee.colorspace == AVCOL_SPC_UNSPECIFIED, picture.pointee.format != AV_PIX_FMT_RGB24.rawValue {
                picture.pointee.colorspace = picture.pointee.height >= 720 || picture.pointee.width >= 1280 ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M
            }
            try body(picture, base, t)
        }

        func take(_ picture: UnsafeMutablePointer<AVFrame>) throws {
            guard !done, picture.pointee.pts != REEL_AV_NOPTS_VALUE else { return }
            try standing.take(picture, pass)
        }

        while !done {
            if cancelled { throw ConvertError.cancelled }
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == index else { continue }
                try decoder.send(packet.pointer, take)
            case .endOfStream:
                done = true
            case .failure(let code):
                if cancelled { throw ConvertError.cancelled }
                throw ConvertError.failed("The original could not be read any more (\(FFmpeg.message(for: code))). Is its disk still connected?")
            }
        }
        // The decoder's last pictures (unless the range ended before them).
        done = false
        try decoder.send(nil, take)
        done = false
        try standing.finish(pass)
    }

    // MARK: Filters

    private func swFormat(of f: UnsafeMutablePointer<AVFrame>) -> AVPixelFormat {
        if let ctx = f.pointee.hw_frames_ctx {
            return ctx.pointee.data.withMemoryRebound(to: AVHWFramesContext.self, capacity: 1) { $0.pointee.sw_format }
        }
        return AVPixelFormat(rawValue: f.pointee.format)
    }

    private final class Graph {
        var graph: UnsafeMutablePointer<AVFilterGraph>
        var source: UnsafeMutablePointer<AVFilterContext>
        var palette: UnsafeMutablePointer<AVFilterContext>?
        var sink: UnsafeMutablePointer<AVFilterContext>
        init(graph: UnsafeMutablePointer<AVFilterGraph>, source: UnsafeMutablePointer<AVFilterContext>, palette: UnsafeMutablePointer<AVFilterContext>?, sink: UnsafeMutablePointer<AVFilterContext>) {
            self.graph = graph; self.source = source; self.palette = palette; self.sink = sink
        }
        deinit { var g: UnsafeMutablePointer<AVFilterGraph>? = graph; avfilter_graph_free(&g) }
    }

    private func bufferSource(_ g: UnsafeMutablePointer<AVFilterGraph>, name: String, format: Int32, width: Int32, height: Int32, base: AVRational,
                              like f: UnsafeMutablePointer<AVFrame>?, hw: UnsafeMutablePointer<AVBufferRef>?) throws -> UnsafeMutablePointer<AVFilterContext> {
        guard let src = avfilter_graph_alloc_filter(g, avfilter_get_by_name("buffer"), name), let params = av_buffersrc_parameters_alloc() else { throw ConvertError.failed("Out of memory.") }
        params.pointee.format = format
        params.pointee.width = width
        params.pointee.height = height
        params.pointee.time_base = base
        params.pointee.sample_aspect_ratio = (f?.pointee.sample_aspect_ratio.num ?? 0) > 0 ? f!.pointee.sample_aspect_ratio : AVRational(num: 1, den: 1)
        if let f { params.pointee.color_space = f.pointee.colorspace; params.pointee.color_range = f.pointee.color_range }
        else { params.pointee.color_space = AVCOL_SPC_RGB; params.pointee.color_range = AVCOL_RANGE_JPEG }
        params.pointee.hw_frames_ctx = hw
        let r = av_buffersrc_parameters_set(src, params)
        av_free(params)
        try FFmpeg.check(r, "Could not build the picture filters")
        try FFmpeg.check(avfilter_init_str(src, nil), "Could not build the picture filters")
        return src
    }

    /// `tail` is what follows the shared steps: "palettegen" for the first pass, the palette lookup for the second.
    private func makeGraph(sample f: UnsafeMutablePointer<AVFrame>, base: AVRational, offset: Double, palette: UnsafeMutablePointer<AVFrame>?, paletteBase: AVRational) throws -> Graph {
        guard let g = avfilter_graph_alloc() else { throw ConvertError.failed("Out of memory.") }
        g.pointee.nb_threads = 0
        let src = try bufferSource(g, name: "in", format: f.pointee.format, width: f.pointee.width, height: f.pointee.height, base: base, like: f, hw: f.pointee.hw_frames_ctx)
        var pal: UnsafeMutablePointer<AVFilterContext>?
        if let palette {
            pal = try bufferSource(g, name: "pal", format: palette.pointee.format, width: palette.pointee.width, height: palette.pointee.height, base: paletteBase, like: nil, hw: nil)
        }
        var sink: UnsafeMutablePointer<AVFilterContext>?
        try FFmpeg.check(avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", nil, nil, g), "Could not build the picture filters")

        let startAbs = options.start + offset
        let endAbs = startAbs + options.seconds
        // The second trim: the fps filter goes on to the time of the first picture past the range, which a still screen sends long after it.
        // Each picture of the GIF is the one on screen at its moment: rounding to the nearest moment let the next one take the first one's place.
        // (Two milliseconds of give: Matroska keeps times in whole milliseconds, which must not move a picture to the moment after.)
        var steps = ["trim=start=\(String(format: "%.6f", startAbs)):end=\(String(format: "%.6f", endAbs))", "settb=AVTB", "setpts=PTS-STARTPTS-0.002/TB", "fps=\(options.frameRate):round=up",
                     "trim=end=\(String(format: "%.6f", options.seconds))"]
        if f.pointee.hw_frames_ctx != nil {
            steps.append("hwdownload")
            steps.append("format=\(FFmpeg.pixelFormatName(swFormat(of: f)) ?? "nv12")")
        }
        // The height follows the SHOWN shape (width / display aspect): a picture with non-square pixels keeps its proportions.
        steps.append("scale=\(options.width):2*trunc(\(options.width)/dar/2):flags=lanczos")
        steps.append("setsar=1")
        let shared = steps.joined(separator: ",")
        let description = palette == nil ? "[in]\(shared),palettegen=stats_mode=full[out]"
                                         : "[in]\(shared)[v];[v][pal]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle[out]"

        var outputs = avfilter_inout_alloc()
        outputs?.pointee.name = av_strdup("in")
        outputs?.pointee.filter_ctx = src
        outputs?.pointee.pad_idx = 0
        if let pal, let second = avfilter_inout_alloc() {
            second.pointee.name = av_strdup("pal")
            second.pointee.filter_ctx = pal
            second.pointee.pad_idx = 0
            outputs?.pointee.next = second
        } else { outputs?.pointee.next = nil }
        var inputs = avfilter_inout_alloc()
        inputs?.pointee.name = av_strdup("out")
        inputs?.pointee.filter_ctx = sink
        inputs?.pointee.pad_idx = 0
        inputs?.pointee.next = nil
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        do {
            try FFmpeg.check(avfilter_graph_parse_ptr(g, description, &inputs, &outputs, nil), "Could not build the GIF filters")
            try FFmpeg.check(avfilter_graph_config(g, nil), "Could not set up the GIF filters")
        } catch {
            var free: UnsafeMutablePointer<AVFilterGraph>? = g
            avfilter_graph_free(&free)
            throw error
        }
        return Graph(graph: g, source: src, palette: pal, sink: sink!)
    }

    // MARK: Pass 1: the palette

    private func palettePass() throws -> Frame {
        guard let result = Frame() else { throw ConvertError.failed("Out of memory.") }
        var graph: Graph?
        var offset = 0.0
        if let probe = try? Demuxer(url: url, sharesNetworkSession: false) { offset = probe.startOffsetSeconds }
        var havePalette = false
        // The palette comes when the filter has seen everything: at the end of the file, or as soon as the cut's end passes through it.
        func collect(_ g: Graph) {
            if !havePalette, av_buffersink_get_frame(g.sink, result.pointer) >= 0 { havePalette = true; paletteBase = av_buffersink_get_time_base(g.sink) }
        }
        let pre = OutputPictureStage(options: options, burn: burner)
        try decode { f0, base, t in try pre.run(f0, timeBase: base, fileSeconds: t + offset) { f in
            if graph == nil { graph = try makeGraph(sample: f, base: base, offset: offset, palette: nil, paletteBase: base) }
            guard let graph else { return }
            let r = av_buffersrc_add_frame_flags(graph.source, f, 0)
            if r != REEL_AVERROR_EOF { try FFmpeg.check(r, "Could not filter the picture") }
            onProgress?(min(0.5, 0.5 * (t - options.start) / max(0.1, options.seconds)))
            collect(graph)
        } }
        guard let graph else { throw ConvertError.failed("No pictures in this range.") }
        if !havePalette { _ = av_buffersrc_add_frame_flags(graph.source, nil, 0); collect(graph) }
        guard havePalette else { throw ConvertError.failed("No pictures in this range.") }
        return result
    }

    private var paletteBase = AVRational(num: 1, den: 25)

    // MARK: Pass 2: the GIF

    private func writePass(palette: Frame) throws {
        var offset = 0.0
        if let probe = try? Demuxer(url: url, sharesNetworkSession: false) { offset = probe.startOffsetSeconds }
        var graph: Graph?
        var encoder: UnsafeMutablePointer<AVCodecContext>?
        var output: UnsafeMutablePointer<AVFormatContext>?
        var opened = false
        defer {
            avcodec_free_context(&encoder)
            if let oc = output {
                if opened { var pb = oc.pointee.pb; avio_closep(&pb); oc.pointee.pb = nil }
                avformat_free_context(oc)
            }
        }
        let pre = OutputPictureStage(options: options, burn: burner)
        defer { pictureSummary = pre.adjustmentSummary }
        guard let filtered = Frame(), let packet = Packet() else { throw ConvertError.failed("Out of memory.") }
        let rate = AVRational(num: Int32(options.frameRate), den: 1)
        let gifBase = AVRational(num: 1, den: 100)

        func write(_ frame: UnsafeMutablePointer<AVFrame>?, sinkBase: AVRational) throws {
            if let frame, encoder == nil {
                guard let codec = avcodec_find_encoder_by_name("gif"), let e = avcodec_alloc_context3(codec) else { throw ConvertError.failed("The GIF encoder is not available.") }
                encoder = e
                e.pointee.width = frame.pointee.width
                e.pointee.height = frame.pointee.height
                e.pointee.pix_fmt = AV_PIX_FMT_PAL8
                e.pointee.time_base = gifBase
                e.pointee.framerate = rate
                outWidth = Int(e.pointee.width); outHeight = Int(e.pointee.height)
                try FFmpeg.check(avcodec_open2(e, codec, nil), "The GIF encoder could not start")
                var oc: UnsafeMutablePointer<AVFormatContext>?
                try FFmpeg.check(avformat_alloc_output_context2(&oc, nil, "gif", writePath), "Could not create the GIF file")
                output = oc
                guard let oc, let stream = avformat_new_stream(oc, nil) else { throw ConvertError.failed("Could not create the GIF file.") }
                try FFmpeg.check(avcodec_parameters_from_context(stream.pointee.codecpar, e), "Could not describe the GIF")
                stream.pointee.time_base = gifBase
                try FFmpeg.check(avio_open(&oc.pointee.pb, writePath, AVIO_FLAG_WRITE), "Could not create the GIF file")
                opened = true
                var opts: OpaquePointer?
                av_dict_set(&opts, "loop", "0", 0)
                let h = avformat_write_header(oc, &opts)
                av_dict_free(&opts)
                try FFmpeg.check(h, "Could not start the GIF file")
            }
            guard let encoder, let oc = output else { return }
            if let frame {
                frame.pointee.pts = av_rescale_q(frame.pointee.pts, sinkBase, gifBase)
                frame.pointee.duration = max(1, av_rescale_q(1, av_inv_q(rate), gifBase))
                frame.pointee.pict_type = AV_PICTURE_TYPE_NONE
                try FFmpeg.check(avcodec_send_frame(encoder, frame), "The GIF encoder stopped")
            } else {
                _ = avcodec_send_frame(encoder, nil)
            }
            while avcodec_receive_packet(encoder, packet.pointer) >= 0 {
                defer { av_packet_unref(packet.pointer) }
                packet.pointer.pointee.stream_index = 0
                av_packet_rescale_ts(packet.pointer, gifBase, oc.pointee.streams[0]!.pointee.time_base)
                let written = av_interleaved_write_frame(oc, packet.pointer)
                if written < 0 { throw ConvertError.failed("Could not write the GIF: " + MediaConverter.plainMessage(written)) }
                framesWritten += 1
            }
        }

        func drainGraph() throws {
            guard let graph else { return }
            let sinkBase = av_buffersink_get_time_base(graph.sink)
            while av_buffersink_get_frame(graph.sink, filtered.pointer) >= 0 {
                defer { filtered.unref() }
                if cancelled { throw ConvertError.cancelled }
                try write(filtered.pointer, sinkBase: sinkBase)
            }
        }

        try decode { f0, base, t in try pre.run(f0, timeBase: base, fileSeconds: t + offset) { f in
            if graph == nil {
                graph = try makeGraph(sample: f, base: base, offset: offset, palette: palette.pointer, paletteBase: paletteBase)
                if let pal = graph?.palette {
                    // The palette first, whole, so no picture waits for it.
                    try FFmpeg.check(av_buffersrc_add_frame_flags(pal, palette.pointer, 0), "Could not set the GIF palette")
                    _ = av_buffersrc_add_frame_flags(pal, nil, 0)
                }
            }
            guard let graph else { return }
            let r = av_buffersrc_add_frame_flags(graph.source, f, 0)
            if r == REEL_AVERROR_EOF { return }
            try FFmpeg.check(r, "Could not filter the picture")
            try drainGraph()
            onProgress?(min(1, 0.5 + 0.5 * (t - options.start) / max(0.1, options.seconds)))
        } }
        if let graph {
            _ = av_buffersrc_add_frame_flags(graph.source, nil, 0)
            try drainGraph()
        }
        try write(nil, sinkBase: gifBase)
        // The trailer and the close flush what is still buffered: a full disk shows up here, and a half-written GIF must not be moved into place.
        if let oc = output, opened {
            let trailer = av_write_trailer(oc)
            var pb = oc.pointee.pb
            let closed = avio_closep(&pb)
            oc.pointee.pb = nil
            opened = false
            if trailer < 0 { throw ConvertError.failed("Could not finish the GIF: " + MediaConverter.plainMessage(trailer)) }
            if closed < 0 { throw ConvertError.failed("Could not finish the GIF: " + MediaConverter.plainMessage(closed)) }
        }
        guard framesWritten > 0 else { throw ConvertError.failed("No pictures in this range.") }
        onProgress?(1)
    }
}
