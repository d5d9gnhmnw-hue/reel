import CFFmpeg
import Foundation

// Loudness measured the way ITU-R BS.1770-4 / EBU R128 does it: K-weighting (a high shelf and a high pass), mean square per channel with
// channel weights (the surrounds count +1.5 dB, the low-frequency channel not at all), blocks of 400 ms every 100 ms, then gating:
// blocks under -70 LUFS are dropped, then blocks more than 10 LU under the mean of what is left.

enum Loudness {
    static let offset = -0.691
    static let absoluteGate = -70.0
    static let relativeGate = -10.0
    /// What a block of silence is stored as.
    static let floor: Float = -200

    /// The two K-weighting sections for `sampleRate` (the coefficients of BS.1770 re-derived for any rate by the bilinear transform).
    static func kWeighting(sampleRate: Double) -> (shelf: Biquad, highPass: Biquad) {
        // Stage 1: high shelf, +4 dB above about 1.7 kHz.
        let f0 = 1681.974450955533, g = 3.999843853973347, q = 0.7071752369554196
        var k = tan(Double.pi * f0 / sampleRate)
        let vh = pow(10, g / 20), vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        let shelf = Biquad(b0: (vh + vb * k / q + k * k) / a0, b1: 2 * (k * k - vh) / a0, b2: (vh - vb * k / q + k * k) / a0,
                           a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        // Stage 2: the revised low-frequency B curve, a high pass near 38 Hz.
        let f1 = 38.13547087602444, q1 = 0.5003270373238773
        k = tan(Double.pi * f1 / sampleRate)
        a0 = 1 + k / q1 + k * k
        let high = Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q1 + k * k) / a0)
        return (shelf, high)
    }

    /// Integrated loudness (LUFS) of a list of block loudnesses with both gates applied; nil when nothing passes.
    static func integrated(_ blocks: [Float]) -> Double? {
        func energy(_ l: Float) -> Double { pow(10, (Double(l) - offset) / 10) }
        var sum = 0.0, count = 0
        for l in blocks where Double(l) > absoluteGate { sum += energy(l); count += 1 }
        guard count > 0 else { return nil }
        let gamma = offset + 10 * log10(sum / Double(count)) + relativeGate
        var gated = 0.0, kept = 0
        for l in blocks where Double(l) > absoluteGate && Double(l) > gamma { gated += energy(l); kept += 1 }
        guard kept > 0 else { return nil }
        return offset + 10 * log10(gated / Double(kept))
    }

    /// The gain (dB) that brings `measured` to `target`: never more than 12 dB up (the limiter is last, but noise comes up with it) or 24 dB down.
    static func gain(target: Double, measured: Double) -> Double {
        guard target.isFinite, measured.isFinite else { return 0 }
        return max(-24, min(12, target - measured))
    }
}

/// Where finished block loudnesses go.
protocol LoudnessBlockSink: AnyObject {
    func push(_ loudness: Float)
}

extension LoudnessBlockRing: LoudnessBlockSink {}

/// A sink that keeps everything (the pre-scan).
final class LoudnessCollector: LoudnessBlockSink {
    private(set) var blocks: [Float] = []
    func push(_ loudness: Float) { blocks.append(loudness) }
}

/// The BS.1770 measurement on a stream of samples: K-weights each channel in double precision, sums the weighted mean squares and emits
/// one block loudness per 100 ms once 400 ms have been heard. Allocation free after init, so the audio thread can run it.
final class LoudnessMeter {
    private let sink: LoudnessBlockSink?
    private let channels: Int
    private let weights: [Double]
    private let active: [Int]
    private let shelf: Biquad
    private let highPass: Biquad
    // Per channel: shelf z1 z2, high-pass z1 z2.
    private let state: UnsafeMutablePointer<Double>
    private let subBlockFrames: Int
    private var framesInSubBlock = 0
    private var accumulator = 0.0
    private var window = [Double](repeating: 0, count: 4)
    private var windowFilled = 0

    init(sampleRate: Double, roles: AudioChannelRoles, sink: LoudnessBlockSink?) {
        self.sink = sink
        channels = max(roles.count, 1)
        var w = [Double](repeating: 1, count: channels)
        if let lfe = roles.lfe, lfe < channels { w[lfe] = 0 }
        for s in roles.surrounds where s < channels { w[s] = 1.41 }
        weights = w
        active = (0..<channels).filter { w[$0] > 0 }
        let k = Loudness.kWeighting(sampleRate: sampleRate)
        shelf = k.shelf
        highPass = k.highPass
        state = .allocate(capacity: channels * 4)
        state.initialize(repeating: 0, count: channels * 4)
        subBlockFrames = max(Int((sampleRate * 0.1).rounded()), 1)
    }

    deinit { state.deallocate() }

    func reset() {
        state.update(repeating: 0, count: channels * 4)
        framesInSubBlock = 0
        accumulator = 0
        windowFilled = 0
    }

    func process(table: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frameStride: Int, frames: Int) {
        let s = shelf, h = highPass
        for f in 0..<frames {
            var sum = 0.0
            for c in active {
                // A damaged spot decodes far above full scale: taken at face value it would gate the whole file away as "too quiet".
                let raw = Double(table[c][f * frameStride])
                let x = raw.isFinite ? max(-AudioDynamicsDefaults.detectorCeiling, min(AudioDynamicsDefaults.detectorCeiling, raw)) : 0
                let z = state + c * 4
                // Transposed direct form II, shelf then high pass.
                let y1 = s.b0 * x + z[0]
                z[0] = s.b1 * x - s.a1 * y1 + z[1]
                z[1] = s.b2 * x - s.a2 * y1
                let y2 = h.b0 * y1 + z[2]
                z[2] = h.b1 * y1 - h.a1 * y2 + z[3]
                z[3] = h.b2 * y1 - h.a2 * y2
                sum += weights[c] * y2 * y2
            }
            accumulator += sum
            framesInSubBlock += 1
            if framesInSubBlock == subBlockFrames { finishSubBlock() }
        }
    }

    private func finishSubBlock() {
        let mean = accumulator / Double(subBlockFrames)
        accumulator = 0
        framesInSubBlock = 0
        window[0] = window[1]; window[1] = window[2]; window[2] = window[3]; window[3] = mean
        windowFilled = min(windowFilled + 1, 4)
        guard windowFilled == 4 else { return }
        let block = (window[0] + window[1] + window[2] + window[3]) / 4
        let l = block > 1e-20 ? Loudness.offset + 10 * log10(block) : Double(Loudness.floor)
        sink?.push(Float(max(l, Double(Loudness.floor))))
    }
}

// MARK: - Tags

/// Loudness the file already states: ReplayGain 2 (reference -18 LUFS) or EBU R128 (Q7.8 gain against -23 LUFS), read from FFmpeg's metadata.
enum LoudnessTags {
    struct Found: Equatable {
        var lufs: Double
        var source: String
    }

    /// `tags` are the file's and the stream's metadata merged; keys in any case. `mode` is Settings ▸ Audio ▸ Volume leveling uses: the album's tag
    /// first for `.album`, the song's own first for `.track`; a file with only the other kind of tag uses that one.
    static func parse(_ tags: [String: String], mode: ReplayGainInfo.Mode = .track) -> Found? {
        let lower = Dictionary(tags.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        func pick(_ prefix: String) -> (value: String, kind: String)? {
            let order = mode == .album ? ["album", "track"] : ["track", "album"]
            for kind in order { if let raw = lower["\(prefix)_\(kind)_gain"] { return (raw, kind) } }
            return nil
        }
        if let (raw, kind) = pick("r128"), let q78 = Double(raw.trimmingCharacters(in: .whitespaces)), q78.isFinite {
            let gain = q78 / 256
            if abs(gain) <= 60 { return Found(lufs: -23 - gain, source: kind == "album" ? "R128 album tag" : "R128 tag") }
        }
        if let (raw, kind) = pick("replaygain"), let gain = number(raw), abs(gain) <= 60 {
            return Found(lufs: -18 - gain, source: kind == "album" ? "ReplayGain album tag" : "ReplayGain tag")
        }
        return nil
    }

    /// "-6.54 dB", "+3.2 dB", "-6.54" → -6.54
    static func number(_ text: String) -> Double? {
        let cleaned = text.lowercased().replacingOccurrences(of: "db", with: "").trimmingCharacters(in: .whitespaces)
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }

    /// Format and stream metadata of an opened file.
    static func read(from demuxer: Demuxer, stream: Int?, mode: ReplayGainInfo.Mode = .track) -> Found? {
        var tags: [String: String] = [:]
        func collect(_ dict: OpaquePointer?) {
            var entry: UnsafeMutablePointer<AVDictionaryEntry>?
            while let e = av_dict_get(dict, "", entry, AV_DICT_IGNORE_SUFFIX) {
                entry = e
                if let k = e.pointee.key, let v = e.pointee.value { tags[String(cString: k)] = String(cString: v) }
            }
        }
        collect(demuxer.context.pointee.metadata)
        if let stream { collect(demuxer.stream(stream).pointee.metadata) }
        return parse(tags, mode: mode)
    }
}

// MARK: - The estimate

/// What the viewer's file measures at, combining the file's own tag, the pre-scan, what has played since and what was remembered.
struct LoudnessEstimate: Equatable {
    enum Source: String { case tag = "from the file's tag", remembered = "remembered", scanned = "scanned", played = "from what played", both = "scanned and played" }
    var lufs: Double
    var source: Source
    var detail: String?
}

struct LoudnessEvidence {
    var tag: LoudnessTags.Found?
    var remembered: Double?
    var scan: [Float] = []
    var played: [Float] = []

    static let minimumBlocks = 8
    /// Played blocks that outweigh a remembered value (a minute of sound).
    static let enoughPlayed = 600

    var estimate: LoudnessEstimate? {
        if let tag { return LoudnessEstimate(lufs: tag.lufs, source: .tag, detail: tag.source) }
        let all = scan + played
        if all.count >= Self.minimumBlocks, let value = Loudness.integrated(all) {
            if scan.isEmpty, let remembered, played.count < Self.enoughPlayed { return LoudnessEstimate(lufs: remembered, source: .remembered) }
            let source: LoudnessEstimate.Source = scan.isEmpty ? .played : (played.count >= Self.minimumBlocks ? .both : .scanned)
            return LoudnessEstimate(lufs: value, source: source)
        }
        if let remembered { return LoudnessEstimate(lufs: remembered, source: .remembered) }
        return nil
    }
}

// MARK: - The pre-scan

/// Decodes sampled stretches of one audio stream on its own demuxer and measures them. Never touches the playing session. Bounded: at most
/// `budgetSeconds` of sound is decoded, spread over the file, and `cancel()` stops it at once.
final class LoudnessScanner {
    struct Result: Equatable {
        var tag: LoudnessTags.Found?
        var blocks: [Float]
        var scannedSeconds: Double
        var elapsed: Double
    }

    static let budgetSeconds = 180.0
    static let stretchSeconds = 15.0
    static let stretchCount = 12

    let url: URL
    private let interrupt: IOInterruptToken
    private let demuxer: Demuxer
    private let streamIndex: Int
    private let context: UnsafeMutablePointer<AVCodecContext>
    private let frame = Frame()!
    private var resampler: OpaquePointer?
    private var resamplerKey: (Int32, Int32, UInt64, Int32)?
    private var meter: LoudnessMeter?
    private let collector = LoudnessCollector()
    private var channelCount = 0
    /// Which kind of ReplayGain / R128 tag the file's own loudness is read from (Settings ▸ Audio ▸ Volume leveling uses).
    private let tagMode: ReplayGainInfo.Mode

    init(url: URL, streamIndex: Int?, interrupt: IOInterruptToken = IOInterruptToken(), tagMode: ReplayGainInfo.Mode = .track) throws {
        _ = FFmpeg.configure
        self.tagMode = tagMode
        self.url = url
        self.interrupt = interrupt
        let demuxer = try Demuxer(url: url, interrupt: interrupt)
        let audio = demuxer.info.audioStreams
        guard let chosen = audio.first(where: { $0.index == streamIndex }) ?? audio.first(where: \.isDefault) ?? audio.first else {
            throw FFmpegError(-1, "\(url.lastPathComponent) has no sound to measure")
        }
        self.demuxer = demuxer
        self.streamIndex = chosen.index
        let parameters = demuxer.codecParameters(chosen.index)
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw FFmpegError(-1, "No decoder for \(FFmpeg.codecName(parameters.pointee.codec_id))")
        }
        guard let ctx = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "Could not allocate the audio decoder") }
        do {
            try FFmpeg.check(avcodec_parameters_to_context(ctx, parameters), "Could not configure the audio decoder")
            ctx.pointee.pkt_timebase = demuxer.timeBase(chosen.index)
            ctx.pointee.thread_count = 1
            try FFmpeg.check(avcodec_open2(ctx, codec, nil), "Could not open the audio decoder")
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

    var duration: Double { demuxer.info.duration }

    /// The stretches to measure for a file of `duration` seconds (0 or unknown: the first minute).
    static func stretches(duration: Double) -> [ClosedRange<Double>] {
        guard duration.isFinite, duration > 0 else { return [0...60] }
        if duration <= budgetSeconds { return [0...duration] }
        let n = Double(stretchCount)
        return (0..<stretchCount).map { i in
            // Centered in the i-th twelfth of the file, so the opening titles and the credits are not over-weighted.
            let center = duration * (Double(i) + 0.5) / n
            let start = max(0, min(center - stretchSeconds / 2, duration - stretchSeconds))
            return start...(start + stretchSeconds)
        }
    }

    /// The file's tag when it has one; otherwise the sampled stretches measured.
    func run(skipScanIfTagged: Bool = true) -> Result {
        let started = Date()
        let tag = LoudnessTags.read(from: demuxer, stream: streamIndex, mode: tagMode)
        if tag != nil, skipScanIfTagged { return Result(tag: tag, blocks: [], scannedSeconds: 0, elapsed: Date().timeIntervalSince(started)) }
        var scanned = 0.0
        for range in Self.stretches(duration: duration) {
            if interrupt.isCancelled { break }
            scanned += measure(range)
        }
        return Result(tag: tag, blocks: collector.blocks, scannedSeconds: scanned, elapsed: Date().timeIntervalSince(started))
    }

    /// Measures `range` and returns how many seconds of sound were heard.
    private func measure(_ range: ClosedRange<Double>) -> Double {
        avcodec_flush_buffers(context)
        swr_free(&resampler)
        resamplerKey = nil
        meter = nil
        do { if range.lowerBound > 0 { try demuxer.seek(to: range.lowerBound) } else { try demuxer.rewind() } } catch { return 0 }
        var heard = 0.0
        var finished = false
        while !finished, !interrupt.isCancelled {
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == streamIndex else { continue }
                if avcodec_send_packet(context, packet.pointer) < 0 { continue }
                finished = receive(range, heard: &heard)
            case .endOfStream, .failure:
                finished = true
            }
        }
        return heard
    }

    private func receive(_ range: ClosedRange<Double>, heard: inout Double) -> Bool {
        while !interrupt.isCancelled {
            if avcodec_receive_frame(context, frame.pointer) < 0 { return false }
            defer { frame.unref() }
            let f = frame.pointer
            guard f.pointee.nb_samples > 0, f.pointee.sample_rate > 0 else { continue }
            let rate = Double(f.pointee.sample_rate)
            let length = Double(f.pointee.nb_samples) / rate
            let stamp = FFmpeg.seconds(reel_frame_timestamp(f), demuxer.timeBase(streamIndex)).map { $0 - demuxer.startOffsetSeconds }
            if let stamp {
                if stamp + length <= range.lowerBound { continue }
                if stamp >= range.upperBound { return true }
            }
            feed(f)
            heard += length
            if heard >= range.upperBound - range.lowerBound { return true }
        }
        return true
    }

    private func feed(_ f: UnsafeMutablePointer<AVFrame>) {
        let inFormat = f.pointee.format, inRate = f.pointee.sample_rate, inChannels = f.pointee.ch_layout.nb_channels
        let mask = withUnsafePointer(to: &f.pointee.ch_layout) { reel_channel_mask($0) }
        let key = (inFormat, inRate, mask, inChannels)
        if resampler == nil || resamplerKey == nil || resamplerKey! != key {
            swr_free(&resampler)
            var outLayout = AVChannelLayout()
            let ambisonic = AmbisonicSound.isField(f)
            if mask != 0 { av_channel_layout_from_mask(&outLayout, mask) } else { av_channel_layout_default(&outLayout, ambisonic ? 2 : inChannels) }
            defer { av_channel_layout_uninit(&outLayout) }
            var swr: OpaquePointer?
            let r = withUnsafePointer(to: &f.pointee.ch_layout) { inLayout in
                swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, inRate, inLayout, AVSampleFormat(rawValue: inFormat), inRate, 0, nil)
            }
            if ambisonic, r >= 0, let swr { AmbisonicSound.setMatrix(swr, channels: Int(inChannels)) }
            guard r >= 0, let swr, swr_init(swr) >= 0 else { var failed = swr; swr_free(&failed); return }
            resampler = swr
            resamplerKey = key
            channelCount = Int(outLayout.nb_channels)
            let roles = AudioChannelRoles.full(mask: mask != 0 ? mask : 0, channels: channelCount)
            meter = LoudnessMeter(sampleRate: Double(inRate), roles: roles, sink: collector)
        }
        guard let swr = resampler, let meter else { return }
        let capacity = swr_get_out_samples(swr, f.pointee.nb_samples)
        guard capacity > 0 else { return }
        var out = [Float](repeating: 0, count: Int(capacity) * channelCount)
        let input = UnsafeRawPointer(f.pointee.extended_data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
        let converted: Int32 = out.withUnsafeMutableBytes { raw in
            var plane: UnsafeMutablePointer<UInt8>? = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return swr_convert(swr, &plane, capacity, input, f.pointee.nb_samples)
        }
        guard converted > 0 else { return }
        let table = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: channelCount)
        defer { table.deallocate() }
        out.withUnsafeMutableBufferPointer { buffer in
            for c in 0..<channelCount { table[c] = buffer.baseAddress! + c }
            meter.process(table: table, frameStride: channelCount, frames: Int(converted))
        }
    }
}
