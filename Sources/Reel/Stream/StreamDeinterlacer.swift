import CFFmpeg

/// bwdif in front of the stream's encoder, the filter and settings Convert deinterlaces with: one picture out for each one in. It works on
/// pictures in memory, so a hardware-decoded one is brought off the video chip first. Times stay in the source's own time base.
final class StreamDeinterlacer {
    private let timeBase: AVRational
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var input: UnsafeMutablePointer<AVFilterContext>?
    private var output: UnsafeMutablePointer<AVFilterContext>?
    private var signature: [Int32] = []
    private let memory = Frame()!
    private let result = Frame()!

    init(timeBase: AVRational) { self.timeBase = timeBase }

    deinit { avfilter_graph_free(&graph) }

    /// The picture is left as it is; `use` gets what the filter has ready (it holds one back, to look at the next).
    func send(_ frame: UnsafeMutablePointer<AVFrame>, _ use: (UnsafeMutablePointer<AVFrame>) throws -> Void) throws {
        var source = frame
        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            memory.unref()
            try FFmpeg.check(av_hwframe_transfer_data(memory.pointer, frame, 0), "Could not read a decoded picture")
            try FFmpeg.check(av_frame_copy_props(memory.pointer, frame), "Out of memory")
            source = memory.pointer
        }
        source.pointee.pts = reel_frame_timestamp(frame)
        let wanted = [source.pointee.width, source.pointee.height, source.pointee.format, Int32(bitPattern: source.pointee.colorspace.rawValue), Int32(bitPattern: source.pointee.color_range.rawValue)]
        if wanted != signature {
            try finish(use)
            try build(source)
            signature = wanted
        }
        try FFmpeg.check(av_buffersrc_add_frame_flags(input, source, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)), "Could not deinterlace the picture")
        try pull(use)
    }

    /// The end: the picture still held comes out.
    func finish(_ use: (UnsafeMutablePointer<AVFrame>) throws -> Void) throws {
        guard graph != nil else { return }
        _ = av_buffersrc_add_frame_flags(input, nil, 0)
        try pull(use)
        avfilter_graph_free(&graph)
        signature = []
    }

    private func pull(_ use: (UnsafeMutablePointer<AVFrame>) throws -> Void) throws {
        guard let output else { return }
        while av_buffersink_get_frame(output, result.pointer) >= 0 {
            defer { result.unref() }
            // The filter counts in its own, finer time base.
            if result.pointer.pointee.pts != REEL_AV_NOPTS_VALUE { result.pointer.pointee.pts = av_rescale_q(result.pointer.pointee.pts, av_buffersink_get_time_base(output), timeBase) }
            result.pointer.pointee.best_effort_timestamp = result.pointer.pointee.pts
            try use(result.pointer)
        }
    }

    private func build(_ sample: UnsafeMutablePointer<AVFrame>) throws {
        let failed = FFmpegError(-1, "Could not set up the deinterlacer")
        guard let g = avfilter_graph_alloc() else { throw failed }
        graph = g
        guard let source = avfilter_graph_alloc_filter(g, avfilter_get_by_name("buffer"), "in"), let params = av_buffersrc_parameters_alloc() else { throw failed }
        params.pointee.format = sample.pointee.format
        params.pointee.width = sample.pointee.width
        params.pointee.height = sample.pointee.height
        params.pointee.time_base = timeBase
        params.pointee.sample_aspect_ratio = sample.pointee.sample_aspect_ratio.num > 0 ? sample.pointee.sample_aspect_ratio : AVRational(num: 1, den: 1)
        params.pointee.color_space = sample.pointee.colorspace
        params.pointee.color_range = sample.pointee.color_range
        let set = av_buffersrc_parameters_set(source, params)
        av_free(params)
        try FFmpeg.check(set, "Could not set up the deinterlacer")
        try FFmpeg.check(avfilter_init_str(source, nil), "Could not set up the deinterlacer")
        var filter: UnsafeMutablePointer<AVFilterContext>?, sink: UnsafeMutablePointer<AVFilterContext>?
        try FFmpeg.check(avfilter_graph_create_filter(&filter, avfilter_get_by_name("bwdif"), "bwdif", "mode=send_frame:parity=auto:deint=all", nil, g), "Could not set up the deinterlacer")
        try FFmpeg.check(avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", nil, nil, g), "Could not set up the deinterlacer")
        try FFmpeg.check(avfilter_link(source, 0, filter, 0), "Could not set up the deinterlacer")
        try FFmpeg.check(avfilter_link(filter, 0, sink, 0), "Could not set up the deinterlacer")
        try FFmpeg.check(avfilter_graph_config(g, nil), "Could not set up the deinterlacer")
        input = source
        output = sink
    }
}
