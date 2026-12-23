import AudioToolbox
import CFFmpeg
import CoreMedia
import Foundation

/// libavcodec audio decoding to interleaved 32-bit float PCM, packaged as
/// CMSampleBuffers for AVSampleBufferAudioRenderer. Surround layouts keep
/// their channels (as a CoreAudio channel bitmap); anything CoreAudio cannot
/// describe is downmixed to stereo.
final class AudioDecoder: AudioSampleSource {
    struct Output {
        let sampleBuffer: CMSampleBuffer
        let start: CMTime
        let end: CMTime
    }

    enum Receive {
        case sample(Output)
        case needsInput
        case endOfStream
        case failure(Int32)
    }

    private let context: UnsafeMutablePointer<AVCodecContext>
    private let timeBase: AVRational
    private let frame = Frame()!
    private let startOffsetSeconds: Double
    private let preferStereo: Bool
    /// Encodes the surround channels for a Dolby Pro Logic II receiver when folding to stereo (DownmixMode.surroundCompatible).
    private let matrixEncoding: Int64
    /// Night Mode and Dialogue Boost (nil: both permanently off, as for the thumbnail and probe decoders).
    private let enhancement: AudioEnhancementBox?
    private var stage: AudioStage?
    /// Whether the resampler was built with the center raised before a downmix.
    private var foldedCenterBoosted = false
    private var resampler: OpaquePointer?
    private var resamplerKey: (Int32, Int32, UInt64, Int32)?
    private var formatDescription: CMAudioFormatDescription?
    private var nextSample: Int64?

    let codecName: String
    // Written on the audio thread, read by the statistics overlay on the main thread.
    private let formatLock = NSLock()
    private var outputRate: Int32 = 0
    private var outputChannels: Int32 = 0
    private var outputMask: UInt64 = 0
    private var outputLayout = SurroundLayout(tag: kAudioChannelLayoutTag_Stereo, bitmap: 0, permutation: [], channels: 2)
    private var sourceLayoutName = ""
    private var sourceChannelCount: Int32 = 0
    private var downmixing = false
    /// Tests only: leaves the limiter off, to measure what a downmix does without it.
    nonisolated(unsafe) static var softLimiterEnabled = true

    var pathDescription: String { "decoded to PCM" }
    var needsPCMFallback: Bool { false }
    var sampleRate: Int32 { formatLock.lock(); defer { formatLock.unlock() }; return outputRate }
    var channels: Int32 { formatLock.lock(); defer { formatLock.unlock() }; return outputChannels }
    var channelMask: UInt64 { formatLock.lock(); defer { formatLock.unlock() }; return outputMask }

    /// What the renderer is told about the channels, and how they got there (statistics and `--decode-test`).
    struct OutputReport: Equatable {
        var source: String
        var sourceChannels: Int
        var layout: SurroundLayout
        var downmixed: Bool
        var rate: Int32
        var matrixEncoded = false

        /// "5.1(side) → PCM float 6 ch · MPEG 5.1 A" or "7.1 → PCM float 2 ch · stereo (downmixed)".
        var line: String {
            "\(source.isEmpty ? "\(sourceChannels) ch" : source) → PCM float \(layout.channels) ch · \(layout.tagName)" + (downmixed ? (matrixEncoded ? " (downmixed with Dolby Surround encoding, peak-limited)" : " (downmixed, peak-limited)") : "")
        }
    }
    var outputReport: OutputReport? {
        formatLock.lock(); defer { formatLock.unlock() }
        guard outputChannels > 0 else { return nil }
        return OutputReport(source: sourceLayoutName, sourceChannels: Int(sourceChannelCount), layout: outputLayout, downmixed: downmixing, rate: outputRate, matrixEncoded: downmixing && matrixEncoding != 0)
    }

    init(parameters: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational, startOffsetSeconds: Double, preferStereo: Bool,
         matrixEncoding: Int64 = 0, enhancement: AudioEnhancementBox? = nil) throws {
        _ = FFmpeg.configure
        codecName = FFmpeg.codecName(parameters.pointee.codec_id)
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw FFmpegError(-1, "No decoder for \(codecName)")
        }
        guard let ctx = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "Could not allocate the audio decoder") }
        self.timeBase = timeBase
        self.startOffsetSeconds = startOffsetSeconds
        self.preferStereo = preferStereo
        self.matrixEncoding = matrixEncoding
        self.enhancement = enhancement
        do {
            try FFmpeg.check(avcodec_parameters_to_context(ctx, parameters), "Could not configure the audio decoder")
            ctx.pointee.pkt_timebase = timeBase
            ctx.pointee.thread_count = 1
            try FFmpeg.check(avcodec_open2(ctx, codec, nil), "Could not open the \(codecName) decoder")
        } catch {
            var failed: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&failed)
            throw error
        }
        context = ctx
    }

    deinit {
        var ctx: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&ctx)
        swr_free(&resampler)
    }

    func send(_ packet: Packet?) -> Int32 {
        avcodec_send_packet(context, packet?.pointer)
    }

    func receive() -> Receive {
        let r = avcodec_receive_frame(context, frame.pointer)
        if r == REEL_AVERROR_EAGAIN { return .needsInput }
        if r == REEL_AVERROR_EOF { return .endOfStream }
        if r < 0 { return .failure(r) }
        defer { frame.unref() }
        guard let output = convert(frame.pointer) else { return .needsInput }
        return .sample(output)
    }

    func flush() {
        avcodec_flush_buffers(context)
        enhancement?.forgetHistory()
        stage?.resetFilters()
        swr_free(&resampler)
        resamplerKey = nil
        nextSample = nil
    }

    var layoutDescription: String {
        channels <= 2 ? (channels == 1 ? "mono" : "stereo") : "\(channels) channels"
    }

    // MARK: - Conversion

    private func convert(_ f: UnsafeMutablePointer<AVFrame>) -> Output? {
        guard configureResampler(for: f), let swr = resampler, let description = formatDescription else { return nil }
        let inCount = f.pointee.nb_samples
        let outCapacity = swr_get_out_samples(swr, inCount)
        guard outCapacity > 0 else { return nil }
        let bytesPerFrame = Int(channels) * 4
        let capacityBytes = Int(outCapacity) * bytesPerFrame

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: capacityBytes,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: capacityBytes, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block, CMBlockBufferAssureBlockMemory(block) == kCMBlockBufferNoErr else { return nil }
        var pointer: UnsafeMutablePointer<CChar>?
        var total = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
              let pointer else { return nil }
        var out: UnsafeMutablePointer<UInt8>? = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        let input = UnsafeRawPointer(f.pointee.extended_data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
        let converted = swr_convert(swr, &out, outCapacity, input, inCount)
        guard converted > 0 else { return nil }
        // Into the channel order of the layout tag the renderer is told (see SurroundLayout), and no peak past full scale
        // when channels were folded together.
        let floats = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: Float.self)
        let (layout, folded) = formatLock.withLock { (outputLayout, downmixing) }
        var gainToPublish: Double??
        if let enhancement, let stage {
            let dynamics = stage.dynamics
            enhancement.sync(stage)
            stage.process(interleaved: floats, frames: Int(converted))
            if dynamics.volumeBoost != 1 || dynamics.appliedBoostDB != 0 { enhancement.publish(boostDB: dynamics.appliedBoostDB) }
            if dynamics.nightMode || dynamics.appliedGainDB != 0 { gainToPublish = .some(dynamics.nightMode ? dynamics.appliedGainDB : nil) }
        }
        layout.apply(to: floats, frames: Int(converted))
        if folded, Self.softLimiterEnabled { SoftLimiter.process(floats, count: Int(converted) * Int(channels)) }
        var data: CMBlockBuffer = block
        if converted < outCapacity {
            // The renderer wants the buffer length to match the sample count exactly.
            var trimmed: CMBlockBuffer?
            guard CMBlockBufferCreateWithBufferReference(allocator: kCFAllocatorDefault, referenceBuffer: block, offsetToData: 0,
                                                         dataLength: Int(converted) * bytesPerFrame, flags: 0, blockBufferOut: &trimmed) == kCMBlockBufferNoErr,
                  let trimmed else { return nil }
            data = trimmed
        }

        // A running sample counter keeps the stream gapless; it re-anchors on a real discontinuity.
        let rate = Int64(sampleRate)
        let sourceSeconds = FFmpeg.seconds(reel_frame_timestamp(f), timeBase).map { $0 - startOffsetSeconds }
        var start: Int64
        if let next = nextSample, let s = sourceSeconds {
            start = abs(Double(next) / Double(rate) - s) < 0.1 ? next : FFmpeg.clampedInt64((s * Double(rate)).rounded())
        } else if let s = sourceSeconds {
            start = FFmpeg.clampedInt64((s * Double(rate)).rounded())
        } else {
            start = nextSample ?? 0
        }
        // Corrupt timestamps near the Int64 limits must not overflow the sample arithmetic below.
        start = min(max(start, -(1 << 62)), 1 << 62)
        nextSample = start + Int64(converted)
        if let enhancement, let gain = gainToPublish { enhancement.publish(gainDB: gain, at: Double(start) / Double(rate)) }

        let pts = CMTime(value: start, timescale: sampleRate)
        var sampleBuffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: data, formatDescription: description,
            sampleCount: CMItemCount(converted), presentationTimeStamp: pts, packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else { return nil }
        return Output(sampleBuffer: sampleBuffer, start: pts, end: CMTime(value: start + Int64(converted), timescale: sampleRate))
    }

    private func configureResampler(for f: UnsafeMutablePointer<AVFrame>) -> Bool {
        let inFormat = f.pointee.format
        let inRate = f.pointee.sample_rate
        let inChannels = f.pointee.ch_layout.nb_channels
        let inMask = withUnsafePointer(to: &f.pointee.ch_layout) { reel_channel_mask($0) }
        let key = (inFormat, inRate, inMask, inChannels)
        let boostFolded = enhancement?.dialogueBoost ?? false
        if resampler != nil, let resamplerKey, resamplerKey == key, foldedCenterBoosted == boostFolded { return true }
        guard inRate > 0, inChannels > 0 else { return false }

        var outLayout = AVChannelLayout()
        if inMask != 0 {
            av_channel_layout_from_mask(&outLayout, inMask)
        } else {
            av_channel_layout_default(&outLayout, inChannels)
        }
        let outMask = withUnsafePointer(to: &outLayout) { reel_channel_mask($0) }
        let describable = outMask != 0 && outMask < (1 << 18) && outLayout.nb_channels <= 8
        if preferStereo && outLayout.nb_channels > 2 {
            // The viewer asked for stereo (Settings): fold everything down.
            av_channel_layout_uninit(&outLayout)
            av_channel_layout_default(&outLayout, 2)
        } else if !describable {
            av_channel_layout_uninit(&outLayout)
            if inMask != 0, inChannels > 8 {
                // Height layouts (7.1.4, 9.1.6…) become 7.1, which the renderer can still place, spatialize or send out.
                av_channel_layout_from_mask(&outLayout, 0x63F)
            } else {
                av_channel_layout_default(&outLayout, inChannels == 1 ? 1 : 2)
            }
        }
        let ambisonic = AmbisonicSound.isField(f)
        if ambisonic { av_channel_layout_uninit(&outLayout); av_channel_layout_default(&outLayout, 2) }
        defer { av_channel_layout_uninit(&outLayout) }

        swr_free(&resampler)
        var swr: OpaquePointer?
        let r = withUnsafePointer(to: &f.pointee.ch_layout) { inLayout in
            swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, inRate, inLayout, AVSampleFormat(rawValue: inFormat), inRate, 0, nil)
        }
        guard r >= 0, let swr else { return false }
        // ITU-R BS.775 folding when channels are lost: center and surrounds at -3 dB, LFE left out. (These are also FFmpeg's
        // defaults; they are set so the numbers are the code's own.) A peak limiter follows in `convert`.
        // Dialogue Boost raises the center before it is folded into the front channels (when the output has no center of its own).
        let sourceHasCenter = inChannels >= 3 && inMask & (1 << 2) != 0
        let finalMask = withUnsafePointer(to: &outLayout) { reel_channel_mask($0) }
        let outputHasCenter = finalMask & (1 << 2) != 0 && outLayout.nb_channels >= 3
        let boostsFold = boostFolded && sourceHasCenter && !outputHasCenter
        av_opt_set_double(UnsafeMutableRawPointer(swr), "center_mix_level",
                          0.7071067811865476 * (boostsFold ? AudioDynamicsDefaults.boostLinear : 1), 0)
        av_opt_set_double(UnsafeMutableRawPointer(swr), "surround_mix_level", 0.7071067811865476, 0)
        av_opt_set_double(UnsafeMutableRawPointer(swr), "lfe_mix_level", 0, 0)
        if ambisonic { AmbisonicSound.setMatrix(swr, channels: Int(inChannels)) }
        else if matrixEncoding != 0, outLayout.nb_channels == 2, inChannels > 2 { av_opt_set_int(UnsafeMutableRawPointer(swr), "matrix_encoding", matrixEncoding, 0) }
        guard swr_init(swr) >= 0 else { var failed: OpaquePointer? = swr; swr_free(&failed); return false }
        resampler = swr
        resamplerKey = key
        foldedCenterBoosted = boostFolded
        let mask = withUnsafePointer(to: &outLayout) { reel_channel_mask($0) }
        let layout = SurroundLayout.resolve(mask: mask, channels: Int(outLayout.nb_channels))
        let sourceName = withUnsafePointer(to: &f.pointee.ch_layout) { FFmpeg.channelLayoutDescription($0) }
        formatLock.lock()
        outputRate = inRate
        outputChannels = outLayout.nb_channels
        outputMask = mask
        outputLayout = layout
        sourceLayoutName = sourceName
        sourceChannelCount = inChannels
        downmixing = outLayout.nb_channels < inChannels
        formatLock.unlock()
        formatDescription = makeFormatDescription(rate: inRate, channels: outLayout.nb_channels, layout: layout)
        if let enhancement {
            // Roles are in FFmpeg's channel order: the boost and the compressor run before the layout tag's reordering.
            stage = AudioStage(sampleRate: Double(inRate), roles: .full(mask: mask, channels: Int(outLayout.nb_channels)), controls: enhancement.stage)
            enhancement.publish(center: sourceHasCenter, folded: sourceHasCenter && !outputHasCenter)
        }
        nextSample = nil
        return formatDescription != nil
    }

    private func makeFormatDescription(rate: Int32, channels: Int32, layout surround: SurroundLayout) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels) * 4, mFramesPerPacket: 1, mBytesPerFrame: UInt32(channels) * 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var layout = surround.channelLayout()
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                    layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                                                    magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                    formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }
}

/// Sound recorded as a field around the listener (ambisonic, as 360° films have it). libswresample has no rule for it, so without one there is no sound at all.
enum AmbisonicSound {
    static func isField(_ f: UnsafeMutablePointer<AVFrame>) -> Bool { f.pointee.ch_layout.order == AV_CHANNEL_ORDER_AMBISONIC }

    /// Two microphones in the middle of the field, one facing left and one facing right. The first channel is the whole field, the second left minus right.
    static func matrix(channels n: Int) -> [Double] {
        var matrix = [Double](repeating: 0, count: 2 * n)
        // Some files add a plain stereo pair after the field (4 + 2 or 9 + 2 channels).
        let side = Int(Double(n).squareRoot())
        let hasPair = side * side + 2 == n
        matrix[0] = 0.5; matrix[n] = 0.5
        if n - (hasPair ? 2 : 0) > 1 { matrix[1] = 0.5; matrix[n + 1] = -0.5 }
        if hasPair { matrix[n - 2] = 1; matrix[2 * n - 1] = 1 }
        return matrix
    }

    /// Before `swr_init`; the output must be stereo.
    static func setMatrix(_ swr: OpaquePointer, channels: Int) { _ = swr_set_matrix(swr, matrix(channels: channels), Int32(channels)) }
}
