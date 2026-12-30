import AudioToolbox
import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Sends the pictures of a live source (camera or screen) out as a stream: each frame goes to the VideoToolbox hardware encoder and the
/// result into the same fMP4 segments a file uses. Sound from the source (a camera's microphone, a capture card, a microphone alone) goes through the
/// AAC encoder into the same stream, on the same clock as the pictures.
final class LiveStreamProducer: LiveFrameSink, @unchecked Sendable {
    private let store: StreamStore
    private let queue = DispatchQueue(label: "reel.stream.live", qos: .userInitiated)
    private let lock = NSLock()
    private var _stats = StreamProductionStats()
    private var writer: FragmentWriter?
    var encoder: UnsafeMutablePointer<AVCodecContext>?   // tests set an unopened one
    private var outputIndex = 0
    private var origin: Double?
    private let expectsAudio: Bool
    private let hasVideo: Bool
    private var audio: LiveAudioEncoder?
    private var audioOutputIndex = 0
    private var pendingAudio: [CMSampleBuffer] = []
    private var waitingSince: Date?
    private var audioBuffers = 0
    private var frameNumber: Int64 = 0

    /// A screen or a window: it sends a picture only when something on it changed, so the newest one is encoded again while nothing changes.
    /// Set before the first picture.
    var sourceStandsStill = false
    private var newest: StillPicture?
    /// The time of the last picture given to the encoder, in thousandths (producer's queue only, as `repeating` is).
    private var lastPicture: Int64 = -1
    private var repeating = false

    /// The picture on screen when the stream starts: a screen that stands still sends no other.
    func handOver(_ picture: StillPicture) {
        guard sourceStandsStill, lock.withLock({ newest == nil }), let sample = picture.now() else { return }
        liveSource(didOutputVideo: sample)
    }

    private func repeatStill() {
        // Looked at more often than a picture is due (four a second): a late look must not leave half a second without one.
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            let (still, waiting, over) = lock.withLock { (self.newest, self.busy, self.stopped || self.abandoned || self._stats.failure != nil) }
            guard !over else { return }
            // A picture that waits for the queue is newer than this one.
            if !waiting, let sample = still?.now(), let pixels = CMSampleBufferGetImageBuffer(sample) {
                let at = relative(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
                if lastPicture < 0 || Int64((at * 1000).rounded()) - lastPicture >= 240 {
                    do { try encode(pixels, at: at) } catch { lock.withLock { self._stats.failure = error.localizedDescription } }
                }
            }
            repeatStill()
        }
    }
    private var busy = false
    private var stopped = false
    /// Stop gave up waiting for the queue: what is still queued is not done.
    private var abandoned = false
    private var queuedSound = 0
    private let packet = Packet()!
    private var dropped = 0
    private var transfer: VTPixelTransferSession?
    private var nv12Pool: CVPixelBufferPool?
    private var poolSize = (0, 0)

    /// Pictures arrive in whatever the device makes (BGRA from the screen, 4:2:2 from a capture card, NV12 from most cameras); the encoder wants
    /// NV12. VideoToolbox converts on the hardware.
    func nv12(_ pixels: CVPixelBuffer) throws -> CVPixelBuffer {
        let format = CVPixelBufferGetPixelFormatType(pixels)
        // Once the encoder is open every picture must have its size: a camera can change its own while it is being streamed.
        let ownWidth = CVPixelBufferGetWidth(pixels), ownHeight = CVPixelBufferGetHeight(pixels)
        let width = encoder.map { Int($0.pointee.width) } ?? ownWidth, height = encoder.map { Int($0.pointee.height) } ?? ownHeight
        // The encoder's size is even, the source's may be one more.
        let sameSize = (0...1).contains(ownWidth - width) && (0...1).contains(ownHeight - height)
        if sameSize, format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange { return pixels }
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
            if let transfer { VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox) }
        }
        guard let transfer else { throw FFmpegError(-1, "The picture converter is not available") }
        if nv12Pool == nil || poolSize != (width, height) {
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferWidthKey: width,
                                               kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            nv12Pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &nv12Pool)
            poolSize = (width, height)
        }
        var out: CVPixelBuffer?
        guard let nv12Pool, CVPixelBufferPoolCreatePixelBuffer(nil, nv12Pool, &out) == kCVReturnSuccess, let out else { throw FFmpegError(-1, "Out of memory") }
        let status = VTPixelTransferSessionTransferImage(transfer, from: pixels, to: out)
        guard status == noErr else { throw FFmpegError(Int32(status), "Could not convert a picture for the stream") }
        return out
    }

    /// - Parameters:
    ///   - expectsAudio: the source has sound; the stream waits a moment for the first of it so both are in the first segment.
    ///   - hasVideo: false for a microphone alone (the stream is sound only).
    init(store: StreamStore, expectsAudio: Bool = false, hasVideo: Bool = true) {
        self.store = store
        self.expectsAudio = expectsAudio
        self.hasVideo = hasVideo
        _stats.mode = "live re-encode"
    }

    var stats: StreamProductionStats { lock.withLock { _stats } }
    /// Tests: keeps the producer's queue busy, as an encoder that does not answer would.
    func holdQueue(_ body: @escaping @Sendable () -> Void) { queue.async(execute: body) }

    /// One clock for both: the time of whichever sample arrived first.
    private func relative(_ seconds: Double) -> Double {
        lock.withLock { () -> Double in
            if origin == nil { origin = seconds }
            // One second of head room: the AAC encoder's first packet is a frame early and no time may be negative.
            return 1 + max(0, seconds - (origin ?? seconds))
        }
    }

    func liveSource(didOutputVideo buffer: CMSampleBuffer) {
        guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        let at = relative(time)
        // Kept also when this picture is dropped: it is what the screen shows.
        if sourceStandsStill { let kept = StillPicture(buffer); lock.withLock { newest = kept } }
        // A slow encoder drops pictures instead of queueing them.
        let admitted = lock.withLock { () -> Bool in if busy || stopped { dropped += 1; return false }; busy = true; return true }
        guard admitted else { return }
        queue.async { [self] in
            defer { lock.withLock { busy = false } }
            guard !lock.withLock({ abandoned }) else { return }
            do { try encode(pixels, at: at) } catch { lock.withLock { _stats.failure = error.localizedDescription } }
            if sourceStandsStill, !repeating { repeating = true; repeatStill() }
        }
    }

    func liveSource(didOutputAudio buffer: CMSampleBuffer) {
        // An encoder that does not answer must not let the sound pile up without end (400 buffers are several seconds).
        guard expectsAudio, lock.withLock({ () -> Bool in if stopped || queuedSound >= 400 { return false }; queuedSound += 1; return true }) else { return }
        let at = relative(CMSampleBufferGetPresentationTimeStamp(buffer).seconds)
        queue.async { [self] in
            defer { lock.withLock { queuedSound -= 1 } }
            guard !lock.withLock({ abandoned }) else { return }
            do { try take(audio: buffer, at: at) } catch { lock.withLock { _stats.failure = error.localizedDescription } }
        }
    }

    /// Sound arrives before the writer exists (the header needs every stream) or after it.
    private func take(audio buffer: CMSampleBuffer, at seconds: Double) throws {
        if audio == nil {
            // The header went out without a sound track: sound that comes this late is left out.
            guard writer == nil else { return }
            guard let description = CMSampleBufferGetFormatDescription(buffer), let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return }
            audio = try LiveAudioEncoder(format: asbd, startSeconds: seconds)
        }
        if writer == nil {
            if pendingAudio.count < 400 { pendingAudio.append(buffer) }
            if !hasVideo { try beginWriter() }
            return
        }
        try encodeAudio(buffer)
    }

    private func encodeAudio(_ buffer: CMSampleBuffer) throws {
        guard let audio, let writer else { return }
        let index = audioOutputIndex
        let at = relative(CMSampleBufferGetPresentationTimeStamp(buffer).seconds)
        try audio.feed(buffer, at: at) { packet in try writer.write(packet, outputIndex: index, timeBase: audio.encoder.pointee.time_base) }
        audioBuffers += 1
        if !hasVideo { lock.withLock { _stats.segments = writer.segments; _stats.bytes = store.bytesProduced; _stats.producedSeconds = audio.seconds } }
    }

    /// Adds the streams, writes the header and sends the sound that came in meanwhile.
    /// `start`: the time (on the shared clock) of the first picture. The muxer counts every track from its own first packet, so the sound must begin at
    /// that same time or the two drift apart by the difference (pictures dropped while the writer waited, a microphone that started late).
    private func beginWriter(startingAt start: Double? = nil) throws {
        let w = try FragmentWriter(store: store, target: 2)
        if let encoder { outputIndex = try w.addEncodedStream(encoder: encoder) }
        if let audio { audioOutputIndex = try w.addEncodedStream(encoder: audio.encoder) }
        try w.begin()
        writer = w
        let held = pendingAudio
        pendingAudio = []
        if let audio {
            let first = held.first.map { relative(CMSampleBufferGetPresentationTimeStamp($0).seconds) }
            audio.begin(at: start ?? first ?? 1)
        }
        for buffer in held { try encodeAudio(buffer) }
        lock.withLock { if !hasVideo { _stats.encoderName = "aac" } }
    }

    private func open(width: Int, height: Int) throws {
        guard let codec = avcodec_find_encoder_by_name("h264_videotoolbox"), let ctx = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "The hardware encoder is not available") }
        ctx.pointee.width = Int32(width & ~1)
        ctx.pointee.height = Int32(height & ~1)
        ctx.pointee.pix_fmt = AV_PIX_FMT_NV12
        ctx.pointee.time_base = AVRational(num: 1, den: 1000)
        ctx.pointee.framerate = AVRational(num: 30, den: 1)
        ctx.pointee.gop_size = 60
        ctx.pointee.max_b_frames = 0
        ctx.pointee.bit_rate = Int64(min(20_000_000, max(2_000_000, width * height * 3)))
        ctx.pointee.color_range = AVCOL_RANGE_MPEG
        ctx.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER
        av_opt_set(ctx.pointee.priv_data, "allow_sw", "0", 0)
        av_opt_set(ctx.pointee.priv_data, "realtime", "1", 0)
        try FFmpeg.check(avcodec_open2(ctx, codec, nil), "The hardware encoder could not start")
        encoder = ctx
        lock.withLock { _stats.encoderName = "h264_videotoolbox" }
    }

    private func encode(_ source: CVPixelBuffer, at seconds: Double) throws {
        let pixels = try nv12(source)
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        if encoder == nil { try open(width: width, height: height) }
        if writer == nil {
            // The header needs every stream: wait (up to 1.5 s, dropping pictures) for the first sound.
            if expectsAudio, audio == nil {
                if waitingSince == nil { waitingSince = Date() }
                if Date().timeIntervalSince(waitingSince ?? Date()) < 1.5 { return }
            }
            try beginWriter(startingAt: seconds)
        }
        guard let encoder, let writer else { return }
        guard CVPixelBufferGetPlaneCount(pixels) == 2 else { throw FFmpegError(-1, "This source's pictures are not in a format the stream can use") }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let frame = av_frame_alloc() else { return }
        defer { var f: UnsafeMutablePointer<AVFrame>? = frame; av_frame_free(&f) }
        frame.pointee.format = AV_PIX_FMT_NV12.rawValue
        frame.pointee.width = encoder.pointee.width
        frame.pointee.height = encoder.pointee.height
        try FFmpeg.check(av_frame_get_buffer(frame, 0), "Out of memory")
        for plane in 0..<2 {
            guard let source = CVPixelBufferGetBaseAddressOfPlane(pixels, plane), let dest = plane == 0 ? frame.pointee.data.0 : frame.pointee.data.1 else { return }
            let rows = Int(plane == 0 ? frame.pointee.height : frame.pointee.height / 2)
            let sourceStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            let destStride = Int(plane == 0 ? frame.pointee.linesize.0 : frame.pointee.linesize.1)
            let count = min(sourceStride, destStride, Int(frame.pointee.width))
            for row in 0..<rows { memcpy(dest + row * destStride, source + row * sourceStride, count) }
        }
        var time = Int64((seconds * 1000).rounded())
        // A picture captured just before a repeat was made comes after it: the encoder takes rising times only.
        if sourceStandsStill, time <= lastPicture {
            guard lastPicture - time < 1000 else { return }
            time = lastPicture + 1
        }
        lastPicture = time
        frame.pointee.pts = time
        frame.pointee.duration = 33
        frame.pointee.pict_type = frameNumber == 0 || writer.cutDue ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE
        frameNumber += 1
        try FFmpeg.check(avcodec_send_frame(encoder, frame), "The hardware encoder refused a picture")
        while avcodec_receive_packet(encoder, packet.pointer) >= 0 {
            defer { av_packet_unref(packet.pointer) }
            if packet.pointer.pointee.duration <= 0 { packet.pointer.pointee.duration = 33 }
            try writer.write(packet.pointer, outputIndex: outputIndex, timeBase: encoder.pointee.time_base)
        }
        lock.withLock {
            _stats.framesEncoded = Int(frameNumber)
            _stats.segments = writer.segments
            _stats.bytes = store.bytesProduced
            _stats.producedSeconds = frame.pointee.pts > 0 ? Double(frame.pointee.pts) / 1000 : 0
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        // The ending runs on the producer's own queue (the encoder is never freed beside a call into it). The caller, mostly the main thread,
        // waits a moment at most: an encoder that does not answer must not freeze the app.
        let done = DispatchSemaphore(value: 0)
        StreamTeardown.group.enter()
        queue.async { [self] in
            defer { done.signal(); StreamTeardown.group.leave() }
            if writer == nil, audio != nil { try? beginWriter() }
            writer?.finish()
            writer = nil
            audio = nil
            avcodec_free_context(&encoder)
            if let transfer { VTPixelTransferSessionInvalidate(transfer) }
            transfer = nil
            store.finish()
            lock.withLock { _stats.finished = true }
        }
        if done.wait(timeout: .now() + 1) == .timedOut { lock.withLock { abandoned = true } }
    }
}

/// Sound from a live source: 16-bit or float PCM, interleaved or planar, any rate and up to two channels out, converted to AAC. Samples are placed
/// by their own time, so a late first buffer starts the sound late instead of early.
final class LiveAudioEncoder {
    let encoder: UnsafeMutablePointer<AVCodecContext>
    private var resampler: OpaquePointer?
    private var fifo: OpaquePointer?
    private var nextPts: Int64
    private let packet = Packet()!
    private let inputFormat: AVSampleFormat
    private let planar: Bool
    private let channels: Int
    private let rate: Int32
    /// Sound sent to the encoder so far, in seconds.
    private(set) var seconds = 0.0

    init(format asbd: AudioStreamBasicDescription, startSeconds: Double) throws {
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        switch (isFloat, asbd.mBitsPerChannel) {
        case (true, 32): inputFormat = planar ? AV_SAMPLE_FMT_FLTP : AV_SAMPLE_FMT_FLT
        case (true, 64): inputFormat = planar ? AV_SAMPLE_FMT_DBLP : AV_SAMPLE_FMT_DBL
        case (false, 16): inputFormat = planar ? AV_SAMPLE_FMT_S16P : AV_SAMPLE_FMT_S16
        case (false, 32): inputFormat = planar ? AV_SAMPLE_FMT_S32P : AV_SAMPLE_FMT_S32
        default: throw FFmpegError(-1, "The sound of this source is in a format the stream cannot use")
        }
        channels = max(1, Int(asbd.mChannelsPerFrame))
        rate = Int32(asbd.mSampleRate)
        guard rate > 0, let codec = avcodec_find_encoder_by_name("aac"), let e = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "The AAC encoder is not available") }
        encoder = e
        let outChannels = Int32(min(2, channels))
        av_channel_layout_default(&e.pointee.ch_layout, outChannels)
        e.pointee.sample_rate = rate
        e.pointee.sample_fmt = AV_SAMPLE_FMT_FLTP
        e.pointee.bit_rate = Int64(outChannels) * 96_000
        e.pointee.time_base = AVRational(num: 1, den: rate)
        e.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER
        try FFmpeg.check(avcodec_open2(e, codec, nil), "The AAC encoder could not start")
        fifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_FLTP, outChannels, 4096)
        var inLayout = AVChannelLayout()
        av_channel_layout_default(&inLayout, Int32(channels))
        var outLayout = e.pointee.ch_layout
        var swr: OpaquePointer?
        try FFmpeg.check(swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLTP, rate, &inLayout, inputFormat, rate, 0, nil), "Could not set up the sound converter")
        try FFmpeg.check(swr_init(swr), "Could not set up the sound converter")
        resampler = swr
        nextPts = Int64(max(0, startSeconds * Double(rate)).rounded())
    }

    private var aligned = false
    private var holes = SoundHoles()
    /// A buffer whose time is in doubt until the next one is there.
    private var doubted: CMSampleBuffer?
    /// Where the stream's first sample sits on the shared clock: the first buffer is trimmed or preceded by silence to land exactly there.
    func begin(at start: Double) {
        nextPts = Int64(max(0, start * Double(rate)).rounded())
        aligned = false
        holes = SoundHoles()
        doubted = nil
    }

    deinit {
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&e)
        swr_free(&resampler)
        if let fifo { av_audio_fifo_free(fifo) }
    }

    func feed(_ sample: CMSampleBuffer, at seconds: Double, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0 else { return }
        // Align the first buffer with the stream's start (see begin(at:)).
        var skip = 0
        if !aligned {
            let gap = seconds - Double(nextPts) / Double(rate)
            if gap < 0 {
                skip = Int((-gap * Double(rate)).rounded())
                if skip >= count { return }
            } else if gap > 0 {
                try writeSilence(samples: Int((gap * Double(rate)).rounded()))
            }
            aligned = true
        }
        if let held = doubted {
            doubted = nil
            try writeSilence(seconds: holes.settle(next: seconds), sink)
            try push(held, skip: 0, sink: sink)
        }
        let place = holes.place(time: seconds, length: Double(count) / Double(rate))
        if place.hold { doubted = sample; return }
        try writeSilence(seconds: place.silence, sink)
        try push(sample, skip: skip, sink: sink)
    }

    private func writeSilence(seconds gap: Double, _ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var wanted = Int((gap * Double(rate)).rounded())
        while wanted > 0 {
            try writeSilence(samples: min(wanted, 8192))
            wanted -= 8192
            try encodeAvailable(sink)
        }
    }

    private func push(_ sample: CMSampleBuffer, skip: Int, sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var count = CMSampleBufferGetNumSamples(sample)
        var needed = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil,
                                                                      blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil) == noErr, needed > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: needed, blockBufferAllocator: nil,
                                                                      blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block) == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let bytes = Int(av_get_bytes_per_sample(inputFormat))
        var inputs: [UnsafePointer<UInt8>?] = buffers.map { $0.mData.map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) + skip * bytes * (planar ? 1 : channels) } }
        count -= skip
        guard !inputs.isEmpty, !planar || inputs.count >= channels else { return }
        let outChannels = encoder.pointee.ch_layout.nb_channels
        let maxOut = swr_get_out_samples(resampler, Int32(count))
        guard maxOut > 0 else { return }
        var planes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: Int(outChannels))
        var linesize: Int32 = 0
        try FFmpeg.check(av_samples_alloc(&planes, &linesize, outChannels, maxOut, AV_SAMPLE_FMT_FLTP, 0), "Out of memory")
        defer { av_freep(&planes[0]) }
        let produced: Int32 = planes.withUnsafeMutableBufferPointer { out in
            inputs.withUnsafeMutableBufferPointer { swr_convert(resampler, out.baseAddress, maxOut, $0.baseAddress, Int32(count)) }
        }
        if produced > 0 {
            planes.withUnsafeMutableBufferPointer { out in
                let data = UnsafeMutableRawPointer(out.baseAddress!).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
                _ = av_audio_fifo_write(fifo, data, produced)
            }
        }
        try encodeAvailable(sink)
    }

    private func writeSilence(samples: Int) throws {
        guard samples > 0 else { return }
        let outChannels = encoder.pointee.ch_layout.nb_channels
        var planes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: Int(outChannels))
        var linesize: Int32 = 0
        try FFmpeg.check(av_samples_alloc(&planes, &linesize, outChannels, Int32(samples), AV_SAMPLE_FMT_FLTP, 0), "Out of memory")
        defer { av_freep(&planes[0]) }
        av_samples_set_silence(&planes, 0, Int32(samples), outChannels, AV_SAMPLE_FMT_FLTP)
        planes.withUnsafeMutableBufferPointer { out in
            let data = UnsafeMutableRawPointer(out.baseAddress!).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            _ = av_audio_fifo_write(fifo, data, Int32(samples))
        }
    }

    private func encodeAvailable(_ sink: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        let size = encoder.pointee.frame_size > 0 ? encoder.pointee.frame_size : 1024
        while av_audio_fifo_size(fifo) >= size {
            guard let out = av_frame_alloc() else { return }
            defer { var o: UnsafeMutablePointer<AVFrame>? = out; av_frame_free(&o) }
            out.pointee.nb_samples = size
            out.pointee.format = AV_SAMPLE_FMT_FLTP.rawValue
            out.pointee.sample_rate = encoder.pointee.sample_rate
            av_channel_layout_copy(&out.pointee.ch_layout, &encoder.pointee.ch_layout)
            try FFmpeg.check(av_frame_get_buffer(out, 0), "Out of memory")
            let data = UnsafeMutableRawPointer(out.pointee.extended_data).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            _ = av_audio_fifo_read(fifo, data, size)
            out.pointee.pts = nextPts
            nextPts += Int64(size)
            seconds = Double(nextPts) / Double(rate)
            if avcodec_send_frame(encoder, out) < 0 { return }
            while avcodec_receive_packet(encoder, packet.pointer) >= 0 {
                defer { av_packet_unref(packet.pointer) }
                try sink(packet.pointer)
            }
        }
    }
}
