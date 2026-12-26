import CFFmpeg
import Foundation

/// How the channels of an audio track are folded into the single channel speech recognition listens to.
///
/// Dialogue lives in the center channel of a surround mix, so the center is weighted most; the front left and right come next (stereo
/// films put speech there), the surrounds and the back much less, and the low-frequency channel not at all. The weights always add up
/// to 1, so a loud mix can never clip, and a track without a center is simply averaged.
enum SpeechDownmix {
    /// FFmpeg's channel numbers (AV_CHAN_*), for the ones that matter here.
    static let frontLeft: Int32 = 0, frontRight: Int32 = 1, frontCenter: Int32 = 2, lowFrequency: Int32 = 3
    static let backLeft: Int32 = 4, backRight: Int32 = 5, frontLeftOfCenter: Int32 = 6, frontRightOfCenter: Int32 = 7
    static let backCenter: Int32 = 8, sideLeft: Int32 = 9, sideRight: Int32 = 10

    /// The weight each input channel gets, in the order of `channelIDs`. A track with channels of unknown meaning is averaged.
    static func weights(channelIDs: [Int32]) -> [Double] {
        guard !channelIDs.isEmpty else { return [] }
        if channelIDs.count == 1 { return [1] }
        let hasCenter = channelIDs.contains(frontCenter)
        var raw = channelIDs.map { id -> Double in
            switch id {
            case frontCenter: return 1
            case frontLeft, frontRight: return hasCenter ? 0.25 : 1
            case frontLeftOfCenter, frontRightOfCenter: return hasCenter ? 0.15 : 0.5
            case sideLeft, sideRight, backLeft, backRight, backCenter: return hasCenter ? 0.1 : 0.3
            case lowFrequency: return 0
            default: return hasCenter ? 0.05 : 0.2   // heights and anything unnamed
            }
        }
        var total = raw.reduce(0, +)
        if total <= 0 {
            // Only a low-frequency channel, or nothing nameable: average everything rather than produce silence.
            raw = [Double](repeating: 1, count: channelIDs.count)
            total = Double(channelIDs.count)
        }
        return raw.map { $0 / total }
    }
}

/// A stretch of mono audio at the transcriber's sample rate, and where it sits on the video's timeline.
struct SpeechAudioChunk: Sendable {
    var samples: [Float]
    /// Timeline seconds (the same clock as the player) of the first sample.
    var start: Double
    var sampleRate: Double
    var duration: Double { Double(samples.count) / sampleRate }
}

/// Decodes one audio track of a file to mono floating-point samples at a given rate, as fast as the disk and the decoder allow, in its own
/// demuxer and decoder (the playing session is never touched). Works on every container and codec the extended player does. One thread at a
/// time uses a reader; `cancel()` may come from anywhere and makes a blocked read return.
final class SpeechAudioReader {
    let url: URL
    let stream: StreamInfo
    let duration: Double
    let sampleRate: Double
    private let demuxer: Demuxer
    private let interrupt: IOInterruptToken
    private let streamIndex: Int
    private let context: UnsafeMutablePointer<AVCodecContext>
    private let frame = Frame()!
    private var resampler: OpaquePointer?
    private var resamplerKey: (Int32, Int32, Int32, Int32)?
    /// Channel weights used by the current resampler (kept for the report and the tests).
    private(set) var weights: [Double] = []

    private let chunkSeconds: Double
    private var pending: [Float] = []
    private var pendingStart: Double?
    private var ready: [SpeechAudioChunk] = []
    private var rangeStart = 0.0
    private var rangeEnd = Double.infinity
    private var sentAllPackets = false
    private var finished = false
    /// Failed reads in a row since the last packet.
    private var failures = 0
    /// One of them said that the drive is gone (MP4 calls the ones after it damage).
    private var lostDrive = false
    /// Why the listening stopped before the end, when the drive or share with the file went away: what was heard is not the whole range.
    private(set) var failure: PlainFailure?
    /// Audio seconds produced since `begin` (for progress and speed).
    private(set) var producedSeconds = 0.0

    var isCancelled: Bool { interrupt.isCancelled }

    /// - Parameters:
    ///   - streamIndex: the audio stream to use; nil takes the default (or first) audio stream.
    ///   - sampleRate: the rate the transcriber wants.
    init(url: URL, streamIndex: Int? = nil, sampleRate: Double, chunkSeconds: Double = 1, interrupt: IOInterruptToken = IOInterruptToken()) throws {
        _ = FFmpeg.configure
        self.url = url
        self.interrupt = interrupt
        self.sampleRate = sampleRate
        self.chunkSeconds = chunkSeconds
        let demuxer = try Demuxer(url: url, interrupt: interrupt)
        demuxer.joinTimeline(readingThrough: true)
        let audio = demuxer.info.audioStreams
        guard let chosen = audio.first(where: { $0.index == streamIndex }) ?? audio.first(where: \.isDefault) ?? audio.first else {
            throw FFmpegError(-1, "\(url.lastPathComponent) has no sound to listen to")
        }
        self.demuxer = demuxer
        stream = chosen
        self.streamIndex = chosen.index
        duration = demuxer.joinedDuration ?? demuxer.info.duration
        let parameters = demuxer.codecParameters(chosen.index)
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw FFmpegError(-1, "No decoder for \(FFmpeg.codecName(parameters.pointee.codec_id))")
        }
        guard let ctx = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "Could not allocate the audio decoder") }
        do {
            try FFmpeg.check(avcodec_parameters_to_context(ctx, parameters), "Could not configure the audio decoder")
            ctx.pointee.pkt_timebase = demuxer.timeBase(chosen.index)
            ctx.pointee.thread_count = 1
            try FFmpeg.check(avcodec_open2(ctx, codec, nil), "Could not open the \(FFmpeg.codecName(parameters.pointee.codec_id)) decoder")
        } catch {
            var failed: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&failed)
            throw error
        }
        context = ctx
        demuxer.setActiveStreams([chosen.index])
    }

    deinit {
        var ctx: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&ctx)
        swr_free(&resampler)
    }

    func cancel() { interrupt.cancel() }

    /// Starts (or restarts) reading at `start` seconds of the timeline and stops at `end` (nil: the end of the file).
    func begin(at start: Double, until end: Double? = nil) throws {
        rangeStart = max(0, start)
        rangeEnd = end ?? .infinity
        pending = []; pendingStart = nil; ready = []
        sentAllPackets = false
        finished = false
        failures = 0
        lostDrive = false
        failure = nil
        producedSeconds = 0
        avcodec_flush_buffers(context)
        swr_free(&resampler)
        resamplerKey = nil
        if rangeStart > 0 { try demuxer.seek(to: rangeStart) } else { try demuxer.rewind() }
    }

    /// The next stretch of audio, nil when the range is done, the file ended, or the reader was cancelled.
    func next() -> SpeechAudioChunk? {
        while ready.isEmpty {
            if finished || interrupt.isCancelled { return nil }
            readSome()
        }
        return ready.removeFirst()
    }

    // MARK: Reading

    private func readSome() {
        if sentAllPackets {
            drainDecoder()
            flushPending()
            finished = true
            return
        }
        switch demuxer.readPacket() {
        case .packet(let packet):
            failures = 0; lostDrive = false
            guard packet.streamIndex == streamIndex else { return }
            if avcodec_send_packet(context, packet.pointer) >= 0 { receiveFrames() }
        case .failure(REEL_AVERROR_EAGAIN):
            Thread.sleep(forTimeInterval: 0.005)
        case .failure(let code):
            // By the player's own rule: a failed read is passed over, twenty in a row are not.
            failures += 1
            if ResilienceWording.isDriveGone(code: code) { lostDrive = true }
            if failures <= 20 { demuxer.readAgainAfterFailure(); return }
            if lostDrive { failure = PlainFailure(ResilienceWording.driveGone) }
            sendLastPacket()
        case .endOfStream:
            sendLastPacket()
        }
    }

    private func sendLastPacket() {
        _ = avcodec_send_packet(context, nil)
        sentAllPackets = true
    }

    private func drainDecoder() { receiveFrames() }

    private func receiveFrames() {
        while !interrupt.isCancelled {
            let r = avcodec_receive_frame(context, frame.pointer)
            if r < 0 { return }
            defer { frame.unref() }
            consume(frame.pointer)
            if finished { return }
        }
    }

    private func consume(_ f: UnsafeMutablePointer<AVFrame>) {
        guard f.pointee.nb_samples > 0, f.pointee.sample_rate > 0, f.pointee.ch_layout.nb_channels > 0 else { return }
        let stamp = FFmpeg.seconds(reel_frame_timestamp(f), demuxer.timeBase(streamIndex)).map { $0 - demuxer.startOffsetSeconds }
        let frameStart: Double
        if let stamp { frameStart = stamp } else if let pendingStart { frameStart = pendingStart + Double(pending.count) / sampleRate } else { frameStart = rangeStart }
        let frameDuration = Double(f.pointee.nb_samples) / Double(f.pointee.sample_rate)
        // Before the range (a seek lands on an earlier packet) or after it.
        if frameStart + frameDuration <= rangeStart { return }
        if frameStart >= rangeEnd { finished = true; flushPending(); return }
        guard let samples = convert(f) else { return }

        var start = frameStart
        var data = samples
        // Cut the part before the range.
        if start < rangeStart {
            let drop = min(data.count, Int(((rangeStart - start) * sampleRate).rounded()))
            data.removeFirst(drop)
            start = rangeStart
        }
        // Cut the part after the range.
        if start + Double(data.count) / sampleRate > rangeEnd {
            let keep = max(0, Int(((rangeEnd - start) * sampleRate).rounded()))
            data.removeLast(max(0, data.count - keep))
            finished = true
        }
        guard !data.isEmpty else { if finished { flushPending() }; return }

        if let pendingStart {
            let expected = pendingStart + Double(pending.count) / sampleRate
            let drift = start - expected
            if drift > 0.25 {
                flushPending()                         // a hole in the track: the next chunk says where it really starts
            } else if drift < -0.25 {
                return                                 // timestamps went backward: the samples are a repeat
            }
        }
        if pendingStart == nil { pendingStart = start }
        pending.append(contentsOf: data)
        let chunkFrames = Int(chunkSeconds * sampleRate)
        while pending.count >= chunkFrames { emit(Array(pending.prefix(chunkFrames))); pending.removeFirst(chunkFrames); pendingStart! += Double(chunkFrames) / sampleRate }
        if finished { flushPending() }
    }

    private func emit(_ samples: [Float]) {
        guard let start = pendingStart else { return }
        ready.append(SpeechAudioChunk(samples: samples, start: start, sampleRate: sampleRate))
        producedSeconds += Double(samples.count) / sampleRate
    }

    private func flushPending() {
        if !pending.isEmpty { emit(pending) }
        pending = []
        pendingStart = nil
    }

    // MARK: Conversion

    private func convert(_ f: UnsafeMutablePointer<AVFrame>) -> [Float]? {
        guard configureResampler(for: f), let swr = resampler else { return nil }
        let inCount = f.pointee.nb_samples
        let capacity = swr_get_out_samples(swr, inCount)
        guard capacity > 0 else { return nil }
        var out = [Float](repeating: 0, count: Int(capacity))
        let input = UnsafeRawPointer(f.pointee.extended_data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
        let converted: Int32 = out.withUnsafeMutableBytes { raw in
            var plane: UnsafeMutablePointer<UInt8>? = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return swr_convert(swr, &plane, capacity, input, inCount)
        }
        guard converted > 0 else { return nil }
        out.removeLast(out.count - Int(converted))
        return out
    }

    private func configureResampler(for f: UnsafeMutablePointer<AVFrame>) -> Bool {
        let key = (f.pointee.format, f.pointee.sample_rate, f.pointee.ch_layout.nb_channels, Int32(truncatingIfNeeded: f.pointee.ch_layout.order.rawValue))
        if resampler != nil, let resamplerKey, resamplerKey == key { return true }
        swr_free(&resampler)
        var outLayout = AVChannelLayout()
        av_channel_layout_default(&outLayout, 1)
        defer { av_channel_layout_uninit(&outLayout) }
        var swr: OpaquePointer?
        let r = withUnsafePointer(to: &f.pointee.ch_layout) { inLayout in
            swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, Int32(sampleRate), inLayout, AVSampleFormat(rawValue: f.pointee.format), f.pointee.sample_rate, 0, nil)
        }
        guard r >= 0, let swr else { return false }
        // The center-weighted fold: one row (mono out), one column per input channel.
        let channels = Int(f.pointee.ch_layout.nb_channels)
        var ids: [Int32] = []
        for i in 0..<channels {
            let id = withUnsafePointer(to: &f.pointee.ch_layout) { av_channel_layout_channel_from_index($0, UInt32(i)) }
            ids.append(id.rawValue)
        }
        // Channels FFmpeg cannot name (an unspecified layout) come back as a negative id: they are averaged.
        let named = ids.allSatisfy { $0 >= 0 }
        let w = SpeechDownmix.weights(channelIDs: named ? ids : [Int32](repeating: 99, count: channels))
        if channels > 1 {
            var matrix = w
            _ = swr_set_matrix(swr, &matrix, Int32(channels))
        }
        guard swr_init(swr) >= 0 else { var failed: OpaquePointer? = swr; swr_free(&failed); return false }
        resampler = swr
        resamplerKey = key
        weights = w
        return true
    }
}
