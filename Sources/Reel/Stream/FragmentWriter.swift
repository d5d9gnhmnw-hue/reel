import CFFmpeg
import Foundation

/// The output side of a stream: an fMP4 muxer (libavformat's mp4 muxer in fragmented mode) writing into memory, cut into HLS segments by
/// the caller's rule (a video keyframe once the segment is long enough). Segments go to the `StreamStore`; nothing touches the disk.
final class FragmentWriter {
    private let store: StreamStore
    private let context: UnsafeMutablePointer<AVFormatContext>
    private var io: UnsafeMutablePointer<AVIOContext>?
    private var buffer = Data()
    private var started = false
    private(set) var streamTimeBases: [AVRational] = []
    private var videoIndex: Int?
    private var segmentStart: Double?
    private var lastPacketEnd: Double = 0
    let target: Double
    private var forcedAt = -1
    /// True once, when a segment of the target length is complete and the encoder should make the next picture a keyframe.
    var cutDue: Bool {
        guard let start = segmentStart, lastPacketEnd - start >= target, forcedAt != segments else { return false }
        forcedAt = segments
        return true
    }
    private(set) var segments = 0
    private(set) var bytes = 0
    /// The newest picture, not yet given to the muxer: how long it stands is known only when the next one comes. The muxer begins every segment where
    /// the last picture of the one before ends by its stated length, whatever the time of the first new picture is. A still screen sends three pictures
    /// a second, each stated as a thirtieth, so the first picture of every segment came more than a quarter of a second early.
    private var held: UnsafeMutablePointer<AVPacket>?

    /// The caller's times are the stream's own (all from zero up) and each track keeps them, so sound that starts later than the picture stays
    /// later. Without this the muxer counts every track from that track's own first packet. A live source aligns its tracks itself.
    private let exactTimes: Bool
    /// Some copied sound (Dolby Digital, AAC from a broadcast) is only described by its first packet, so the header cannot be written before it:
    /// it then comes out with the first segment, which is not cut until every track has sent something.
    private let delayHeader: Bool
    private var header = Data()
    private var headerDelivered = false
    private var tracksSeen = Set<Int>()
    /// The longest first segment waits for a track that has sent nothing yet.
    private static let headerWait = 10.0
    /// Set by `finish` when the last segment could not be written and there is no stream at all.
    private(set) var failure: Error?

    init(store: StreamStore, target: Double = 2, exactTimes: Bool = false, delayHeader: Bool = false) throws {
        self.store = store
        self.target = target
        self.exactTimes = exactTimes
        self.delayHeader = delayHeader
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        try FFmpeg.check(avformat_alloc_output_context2(&ctx, nil, "mp4", nil), "Could not create the stream muxer")
        guard let ctx else { throw FFmpegError(-1, "Could not create the stream muxer") }
        context = ctx
        let size = 64 * 1024
        guard let raw = av_malloc(size) else { throw FFmpegError(-1, "Out of memory") }
        let callback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32) -> Int32 = { opaque, bytes, count in
            guard let opaque, let bytes, count > 0 else { return count }
            let writer = Unmanaged<FragmentWriter>.fromOpaque(opaque).takeUnretainedValue()
            writer.buffer.append(bytes, count: Int(count))
            return count
        }
        io = avio_alloc_context(raw.assumingMemoryBound(to: UInt8.self), Int32(size), 1, Unmanaged.passUnretained(self).toOpaque(), nil, callback, nil)
        guard let io else { av_free(raw); throw FFmpegError(-1, "Out of memory") }
        context.pointee.pb = io
        context.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
    }

    deinit {
        av_packet_free(&held)
        if let io {
            av_free(io.pointee.buffer)
            var local: UnsafeMutablePointer<AVIOContext>? = io
            avio_context_free(&local)
        }
        avformat_free_context(context)
    }

    /// Adds a stream that carries `parameters` as they are. Returns the output index.
    func addCopiedStream(parameters: UnsafePointer<AVCodecParameters>, timeBase: AVRational) throws -> Int {
        guard let stream = avformat_new_stream(context, nil) else { throw FFmpegError(-1, "Could not add a stream") }
        try FFmpeg.check(avcodec_parameters_copy(stream.pointee.codecpar, parameters), "Could not copy stream parameters")
        let par = stream.pointee.codecpar!
        // HEVC in fMP4 must be tagged hvc1 for Apple players; avc1 for H.264. Other tags come from the muxer.
        par.pointee.codec_tag = tag(for: par.pointee.codec_id)
        stream.pointee.time_base = timeBase
        return register(stream, par)
    }

    /// Adds a stream whose packets come from `encoder`.
    /// - Parameter orientationFrom: the source stream, whose rotation flag (a phone held sideways) the new stream keeps.
    func addEncodedStream(encoder: UnsafeMutablePointer<AVCodecContext>, orientationFrom source: UnsafePointer<AVCodecParameters>? = nil) throws -> Int {
        guard let stream = avformat_new_stream(context, nil) else { throw FFmpegError(-1, "Could not add a stream") }
        try FFmpeg.check(avcodec_parameters_from_context(stream.pointee.codecpar, encoder), "Could not describe the encoder")
        if let source, let matrix = av_packet_side_data_get(source.pointee.coded_side_data, source.pointee.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX),
           let made = av_packet_side_data_new(&stream.pointee.codecpar.pointee.coded_side_data, &stream.pointee.codecpar.pointee.nb_coded_side_data,
                                              AV_PKT_DATA_DISPLAYMATRIX, matrix.pointee.size, 0) {
            memcpy(made.pointee.data, matrix.pointee.data, matrix.pointee.size)
        }
        stream.pointee.codecpar.pointee.codec_tag = tag(for: encoder.pointee.codec_id)
        stream.pointee.time_base = encoder.pointee.time_base
        return register(stream, stream.pointee.codecpar)
    }

    private func tag(for id: AVCodecID) -> UInt32 {
        switch id {
        case AV_CODEC_ID_HEVC: return UInt32(0x31637668)   // "hvc1"
        case AV_CODEC_ID_H264: return UInt32(0x31637661)   // "avc1"
        default: return 0
        }
    }

    private func register(_ stream: UnsafeMutablePointer<AVStream>, _ par: UnsafeMutablePointer<AVCodecParameters>) -> Int {
        let index = Int(stream.pointee.index)
        if par.pointee.codec_type == AVMEDIA_TYPE_VIDEO, videoIndex == nil { videoIndex = index }
        return index
    }

    /// Writes the header; the initialization segment goes to the store.
    func begin() throws {
        var options: OpaquePointer?
        var flags = "frag_custom+empty_moov+default_base_moof+negative_cts_offsets+skip_trailer"
        if exactTimes { flags += "+frag_discont" }
        if delayHeader {
            flags += "+delay_moov"
            av_dict_set(&options, "use_editlist", "0", 0)   // the times say where each track starts
        }
        av_dict_set(&options, "movflags", flags, 0)
        context.pointee.avoid_negative_ts = AVFMT_AVOID_NEG_TS_DISABLED
        let result = avformat_write_header(context, &options)
        av_dict_free(&options)
        try FFmpeg.check(result, "Could not start the stream")
        avio_flush(context.pointee.pb)
        for i in 0..<Int(context.pointee.nb_streams) { streamTimeBases.append(context.pointee.streams[i]!.pointee.time_base) }
        header = takeBuffer()
        if !delayHeader {
            guard !header.isEmpty else { throw FFmpegError(-1, "The muxer wrote no header") }
            store.setInitialization(header)
            headerDelivered = true
        }
        started = true
    }

    private func takeBuffer() -> Data { defer { buffer = Data() }; return buffer }

    /// Whether `packet` (timestamps in `timeBase`, stream `outputIndex`) should start a new segment.
    private func startsSegment(_ packet: UnsafeMutablePointer<AVPacket>, outputIndex: Int, timeBase: AVRational) -> Bool {
        guard let seconds = FFmpeg.seconds(Self.time(of: packet), timeBase) else { return false }
        guard let start = segmentStart else { segmentStart = seconds; return false }
        if !headerDelivered, tracksSeen.count < Int(context.pointee.nb_streams), seconds - start < Self.headerWait { return false }
        let isCutPoint = videoIndex.map { $0 == outputIndex && packet.pointee.flags & AV_PKT_FLAG_KEY != 0 } ?? true
        return isCutPoint && seconds - start >= target
    }

    /// Writes one packet. Returns true when a finished segment was published first.
    @discardableResult
    func write(_ packet: UnsafeMutablePointer<AVPacket>, outputIndex: Int, timeBase: AVRational) throws -> Bool {
        let cut = startsSegment(packet, outputIndex: outputIndex, timeBase: timeBase)
        let now = FFmpeg.seconds(Self.time(of: packet), timeBase) ?? 0
        packet.pointee.stream_index = Int32(outputIndex)
        av_packet_rescale_ts(packet, timeBase, streamTimeBases[outputIndex])
        if videoIndex == outputIndex { try writeHeld(before: packet) }
        if cut { try publish(until: now) }
        tracksSeen.insert(outputIndex)
        let end = (FFmpeg.seconds(packet.pointee.pts != REEL_AV_NOPTS_VALUE ? packet.pointee.pts : packet.pointee.dts, streamTimeBases[outputIndex]) ?? 0)
            + (FFmpeg.seconds(packet.pointee.duration, streamTimeBases[outputIndex]) ?? 0)
        if videoIndex == nil || videoIndex == outputIndex { lastPacketEnd = max(lastPacketEnd, end) }
        if videoIndex == outputIndex {
            held = av_packet_clone(packet)
            if held == nil { throw FFmpegError(-1, "Out of memory") }
        } else {
            try FFmpeg.check(av_write_frame(context, packet), "Could not write to the stream")
        }
        return cut
    }

    private static func time(of packet: UnsafeMutablePointer<AVPacket>) -> Int64 {
        packet.pointee.dts != REEL_AV_NOPTS_VALUE ? packet.pointee.dts : packet.pointee.pts
    }

    /// Gives the held picture to the muxer. It stands until `next`; the last of all has only the length it came with.
    private func writeHeld(before next: UnsafeMutablePointer<AVPacket>? = nil) throws {
        guard let picture = held else { return }
        defer { av_packet_free(&held) }
        if let next {
            // Decode times on both sides only: a picture shown later than it is stored may come without one, and its other time would make the length wrong.
            let from = picture.pointee.dts, to = next.pointee.dts
            if from != REEL_AV_NOPTS_VALUE, to != REEL_AV_NOPTS_VALUE, to > from { picture.pointee.duration = to - from }
        }
        try FFmpeg.check(av_write_frame(context, picture), "Could not write to the stream")
    }

    /// Ends the current segment at `seconds` and publishes it.
    private func publish(until seconds: Double) throws {
        guard started, let start = segmentStart else { return }
        try FFmpeg.check(av_write_frame(context, nil), "Could not end a segment")
        avio_flush(context.pointee.pb)
        var data = takeBuffer()
        if !headerDelivered {
            // The header comes out with the first flush (some FFmpeg versions write the pictures only on the next one).
            if Self.firstFragment(in: data) == nil {
                try FFmpeg.check(av_write_frame(context, nil), "Could not end a segment")
                avio_flush(context.pointee.pb)
                data.append(takeBuffer())
            }
            guard let cut = Self.firstFragment(in: data) else { throw FFmpegError(-1, "The muxer wrote no header") }
            store.setInitialization(header + data.prefix(cut))
            headerDelivered = true
            data = Data(data.dropFirst(cut))
        }
        segmentStart = seconds
        guard !data.isEmpty else { return }
        store.append(segment: data, duration: seconds - start)
        segments += 1
        bytes += data.count
    }

    /// Where the first `moof` box begins in a run of MP4 boxes: what comes before it is the header.
    static func firstFragment(in data: Data) -> Int? {
        let bytes = [UInt8](data)
        var at = 0
        while at + 8 <= bytes.count {
            if bytes[(at + 4)..<(at + 8)].elementsEqual("moof".utf8) { return at }
            let size = bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard size >= 8 else { return nil }
            at += size
        }
        return nil
    }

    /// The last (possibly short) segment, then the end of the playlist.
    func finish() {
        if started, let start = segmentStart {
            let end = max(lastPacketEnd, start + 0.04)
            var refused: Error?
            // A last picture the muxer refuses does not take the segment before it along.
            do { try writeHeld() } catch { refused = error }
            do { try publish(until: end) } catch { refused = refused ?? error }
            if segments == 0 { failure = refused }
        }
        if failure == nil { store.finish() }   // after a failure the caller may try once more: the playlist must not say it has ended
    }
}
