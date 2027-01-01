import CFFmpeg
import Foundation

/// Decodes the pictures that are made into another file (Convert, the animated GIF). A damaged picture does not end the work: it is left out, as every
/// player does, and the last good one stands for it.
final class ExportPictureDecoder {
    typealias Use = (UnsafeMutablePointer<AVFrame>) throws -> Void

    /// So many pictures in a row that cannot be decoded end the work. One damaged place costs all up to the next key picture: 462 were counted in a
    /// file with a key picture every ten seconds.
    static let mostRefused = 1500

    private(set) var context: UnsafeMutablePointer<AVCodecContext>
    /// Pictures were left out because they could not be decoded.
    private(set) var leftOut = false
    /// The time of the first picture when the file gives none (nil: it has no time either).
    var firstTime: Int64?
    private let stream: UnsafeMutablePointer<AVStream>
    private let interrupt: IOInterruptToken
    private let frame = Frame()!
    private(set) var isHardware: Bool
    private var decodedAny = false
    private var lastTime: Int64?
    private var refusedInARow = 0
    /// What came of the pictures since the last key picture, and how many key pictures in a row brought none.
    private var refused = false, decoded = false, deadGroups = 0
    /// What was sent before the first picture came out: software starts over with it when the chip refuses the stream.
    private var early: [Packet] = []
    /// The video memory the chip's pictures lie in.
    private var videoMemory: UnsafeMutablePointer<AVBufferRef>?
    private var scratch: UnsafeMutablePointer<AVFrame>?
    private let scaler = RangeScaler()
    private var pixelShape: PixelShape

    init(_ codec: UnsafePointer<AVCodec>, stream: UnsafeMutablePointer<AVStream>, interrupt: IOInterruptToken) throws {
        self.stream = stream
        self.interrupt = interrupt
        pixelShape = PixelShape(stream)
        (context, isHardware) = try Self.open(codec, stream: stream, hardware: true)
    }

    deinit {
        var c: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&c)
        av_buffer_unref(&videoMemory)
        av_frame_free(&scratch)
    }

    private static func open(_ codec: UnsafePointer<AVCodec>, stream: UnsafeMutablePointer<AVStream>, hardware: Bool)
        throws -> (context: UnsafeMutablePointer<AVCodecContext>, hardware: Bool) {
        guard let ctx = avcodec_alloc_context3(codec) else { throw ConvertError.failed("Out of memory.") }
        var attached = false
        do {
            try FFmpeg.check(avcodec_parameters_to_context(ctx, stream.pointee.codecpar), "Could not set up the video decoder")
            ctx.pointee.pkt_timebase = stream.pointee.time_base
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

    // MARK: Decoding

    /// A packet of the source (nil: the source is finished); `use` gets every picture that comes out, with its time.
    func send(_ packet: UnsafeMutablePointer<AVPacket>?, _ use: Use) throws {
        if let packet, packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
            if decoded { deadGroups = 0 } else if refused { deadGroups += 1 }
            refused = false
            decoded = false
            if isHardware, deadGroups >= 2 {
                // Two key pictures in a row brought nothing: software, which hides damage, goes on from this one.
                _ = try pass(nil, use)
                try useSoftware()
            }
        }
        if isHardware, !decodedAny, let packet, let copy = Packet(), av_packet_ref(copy.pointer, packet) >= 0 {
            if early.count == 128 { early.removeFirst() }
            early.append(copy)
        }
        guard let refusal = try pass(packet, use) else { return }
        if isHardware, !decodedAny {
            // The chip refuses this stream: software from the start.
            let packets = early
            early = []
            leftOut = false
            try useSoftware()
            for p in packets { if let again = try pass(p.pointer, use), !decodedAny { throw failure(again) } }
            if packet == nil { _ = try pass(nil, use) }
            return
        }
        if decodedAny, refusedInARow <= Self.mostRefused { return }
        guard isHardware else { throw failure(refusal) }
        try useSoftware()
    }

    private func useSoftware() throws {
        guard let codec = avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id) else { throw failure(REEL_AVERROR_INVALIDDATA) }
        let replacement = try Self.open(codec, stream: stream, hardware: false)
        var old: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&old)
        context = replacement.context
        isHardware = false
        refusedInARow = 0
        NSLog("%@", "Reel: VideoToolbox cannot decode this \(FFmpeg.codecName(stream.pointee.codecpar.pointee.codec_id)) stream; decoding on in software")
    }

    /// Hands a packet to the decoder and on what comes out. The error of a picture that could not be decoded, or nil.
    private func pass(_ packet: UnsafeMutablePointer<AVPacket>?, _ use: Use) throws -> Int32? {
        var refusal: Int32?
        while true {
            let r = avcodec_send_packet(context, packet)
            if r == REEL_AVERROR_EAGAIN {
                refusal = try take(use) ?? refusal
                if refusedInARow > Self.mostRefused { return refusal }
                continue
            }
            // The decoder has taken the packet all the same: it is not sent again.
            if r < 0, r != REEL_AVERROR_EOF, r != REEL_AVERROR_INVALIDDATA { refusal = try note(r) }
            break
        }
        return try take(use) ?? refusal
    }

    private func take(_ use: Use) throws -> Int32? {
        var refusal: Int32?
        while true {
            if interrupt.isCancelled { throw ConvertError.cancelled }
            let r = avcodec_receive_frame(context, frame.pointer)
            if r == REEL_AVERROR_EAGAIN || r == REEL_AVERROR_EOF { return refusal }
            if r == REEL_AVERROR_INVALIDDATA { continue }
            if r < 0 {
                refusal = try note(r)
                if refusedInARow > Self.mostRefused { return refusal }
                continue
            }
            defer { frame.unref() }
            pixelShape.apply(to: frame.pointer)
            decodedAny = true
            decoded = true
            refusedInARow = 0
            early = []
            // As the player reads it: some files give pictures no presentation time of their own.
            var time = reel_frame_timestamp(frame.pointer)
            if time == REEL_AV_NOPTS_VALUE { time = lastTime.map { $0 + max(1, frame.pointer.pointee.duration) } ?? firstTime ?? time }
            // Behind a damaged picture the chip hands on one or two it had held back, long after their turn. A clock that starts over goes back further.
            if leftOut, let lastTime, time != REEL_AV_NOPTS_VALUE, time <= lastTime, (FFmpeg.seconds(lastTime - time, stream.pointee.time_base) ?? 9) < 2 { continue }
            if time != REEL_AV_NOPTS_VALUE { lastTime = time }
            frame.pointer.pointee.pts = time
            try useLikeBefore(frame.pointer, use)
        }
    }

    private func note(_ code: Int32) throws -> Int32 {
        if interrupt.isCancelled || code == REEL_AVERROR_EXIT { throw ConvertError.cancelled }
        leftOut = true
        refused = true
        refusedInARow += 1
        return code
    }

    private func failure(_ code: Int32) -> ConvertError {
        interrupt.isCancelled ? .cancelled : .failed("Could not decode the video: \(MediaConverter.plainMessage(code))")
    }

    // MARK: Software after the chip

    /// When software took over in the middle, its pictures go into video memory like the ones before them: the filters and the encoder were set up for that.
    private func useLikeBefore(_ f: UnsafeMutablePointer<AVFrame>, _ use: Use) throws {
        if let memory = f.pointee.hw_frames_ctx {
            if videoMemory?.pointee.data != memory.pointee.data {
                av_buffer_unref(&videoMemory)
                videoMemory = av_buffer_ref(memory)
            }
        } else if let copy = inVideoMemory(f) {
            defer { var c: UnsafeMutablePointer<AVFrame>? = copy; av_frame_free(&c) }
            try use(copy)
            return
        }
        try use(f)
    }

    private func inVideoMemory(_ f: UnsafeMutablePointer<AVFrame>) -> UnsafeMutablePointer<AVFrame>? {
        guard let videoMemory else { return nil }
        let (format, width, height) = videoMemory.pointee.data.withMemoryRebound(to: AVHWFramesContext.self, capacity: 1) { ($0.pointee.sw_format, $0.pointee.width, $0.pointee.height) }
        guard f.pointee.width == width, f.pointee.height == height else { return nil }
        var source = f
        if f.pointee.format != format.rawValue {
            if scratch == nil {
                scratch = av_frame_alloc()
                scratch?.pointee.format = format.rawValue
                scratch?.pointee.width = width
                scratch?.pointee.height = height
                guard let scratch, av_frame_get_buffer(scratch, 0) >= 0 else { av_frame_free(&self.scratch); return nil }
            }
            let full = ColorTags.isFullRange(f)
            guard let scratch, av_frame_make_writable(scratch) >= 0, scaler.scale(f, full: full, to: scratch, toFull: full) else { return nil }
            scratch.pointee.color_primaries = f.pointee.color_primaries
            scratch.pointee.color_trc = f.pointee.color_trc
            scratch.pointee.colorspace = f.pointee.colorspace
            scratch.pointee.color_range = f.pointee.color_range
            source = scratch
        }
        var made = av_frame_alloc()
        guard let copy = made, av_hwframe_get_buffer(videoMemory, copy, 0) >= 0, av_hwframe_transfer_data(copy, source, 0) >= 0, av_frame_copy_props(copy, f) >= 0 else {
            av_frame_free(&made)
            return nil
        }
        return copy
    }
}
