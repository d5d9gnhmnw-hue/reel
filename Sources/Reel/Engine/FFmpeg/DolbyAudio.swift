import AudioToolbox
import CFFmpeg
import CoreMedia
import Foundation

/// What the audio pipeline needs from a decoder, whether it decodes (`AudioDecoder`, PCM through libavcodec)
/// or only packages compressed packets for the system (`DolbyPassthroughDecoder`).
protocol AudioSampleSource: AnyObject {
    var codecName: String { get }
    var sampleRate: Int32 { get }
    var channels: Int32 { get }
    /// "decoded to PCM" / "system decoder".
    var pathDescription: String { get }
    var needsPCMFallback: Bool { get }
    func send(_ packet: Packet?) -> Int32
    func receive() -> AudioDecoder.Receive
    func flush()
}

/// What the header of an AC-3 or E-AC-3 syncframe says. Everything here is read from the bitstream
/// (ATSC A/52 and Annex E); nothing is inferred from the file name or the container's guess.
struct DolbyAudioFormat: Equatable {
    enum Codec: Equatable { case ac3, eac3 }

    let codec: Codec
    let sampleRate: Int
    /// Full-bandwidth channels from `acmod`.
    let acmod: Int
    let mainChannels: Int
    let hasLFE: Bool
    /// Audio frames one syncframe decodes to: 1536 for AC-3, 256 × blocks for E-AC-3.
    let framesPerSyncframe: Int
    let bitstreamID: Int
    /// Bytes of the first syncframe.
    let syncframeSize: Int
    /// The stream is an E-AC-3 dependent substream or carries one (7.1 and similar); the system path is not used for those.
    let isDependentSubstream: Bool
    /// Dolby Atmos (JOC) as signaled by FFmpeg's stream parameters; false when nothing says so.
    var isAtmos = false

    var channelCount: Int { mainChannels + (hasLFE ? 1 : 0) }

    /// "5.1", "stereo", "mono", "3.0", "5.0", "4.0", …
    var layoutName: String {
        switch (mainChannels, hasLFE) {
        case (1, false): "mono"
        case (2, false): "stereo"
        case (_, true): "\(mainChannels).1"
        default: "\(mainChannels).0"
        }
    }

    /// "Dolby Digital 5.1", "Dolby Digital Plus 5.1 Atmos".
    var displayName: String {
        Self.displayName(codec: codec, layout: layoutName, atmos: isAtmos)
    }

    static func displayName(codec: Codec, layout: String, atmos: Bool) -> String {
        (codec == .ac3 ? "Dolby Digital" : "Dolby Digital Plus") + " " + layout + (atmos ? " Atmos" : "")
    }

    /// Name from a decoded channel count (the PCM path has no header to read).
    static func displayName(codec: Codec, channels: Int, atmos: Bool) -> String {
        let layout = switch channels {
        case 1: "mono"
        case 2: "stereo"
        case 6: "5.1"
        case 8: "7.1"
        default: "\(channels) channels"
        }
        return displayName(codec: codec, layout: layout, atmos: atmos)
    }

    var audioFormatID: AudioFormatID { codec == .ac3 ? kAudioFormatAC3 : kAudioFormatEnhancedAC3 }

    /// CoreAudio layout for the decoded output, or nil for combinations Reel leaves to libavcodec.
    var layoutTag: AudioChannelLayoutTag? {
        switch (acmod, hasLFE) {
        case (1, false): kAudioChannelLayoutTag_Mono
        case (2, false): kAudioChannelLayoutTag_Stereo
        case (3, false): kAudioChannelLayoutTag_MPEG_3_0_A
        // 2/2 is L R Ls Rs with surround labels; the system decoder drops the surrounds (and E-AC-3 lowers the fronts) under the
        // Quadraphonic tag, which names rear positions.
        case (6, false): kAudioChannelLayoutTag_ITU_2_2
        case (7, false): kAudioChannelLayoutTag_MPEG_5_0_A
        case (7, true): kAudioChannelLayoutTag_MPEG_5_1_A
        default: nil
        }
    }

    // MARK: Header parsing

    /// Parses the first syncframe in `bytes` (which must begin with 0x0B77). Nil when it is not a
    /// frame this path can describe.
    static func parse(_ bytes: UnsafeBufferPointer<UInt8>) -> DolbyAudioFormat? {
        guard bytes.count >= 8, bytes[0] == 0x0B, bytes[1] == 0x77 else { return nil }
        var bits = BitReader(bytes)
        bits.skip(16)
        // bsid sits at a fixed place in both syntaxes: bits 40…44 for AC-3, 40…44 of an E-AC-3 header as well.
        var probe = BitReader(bytes)
        probe.skip(40)
        let bsid = probe.read(5)

        if bsid <= 10 {
            // AC-3: crc1(16) fscod(2) frmsizecod(6) bsid(5) bsmod(3) acmod(3) …
            bits.skip(16)
            let fscod = bits.read(2)
            let frmsizecod = bits.read(6)
            bits.skip(8)   // bsid, bsmod
            let acmod = bits.read(3)
            guard fscod < 3, frmsizecod < 38 else { return nil }
            if acmod & 1 != 0 && acmod != 1 { bits.skip(2) }   // cmixlev
            if acmod & 4 != 0 { bits.skip(2) }                 // surmixlev
            if acmod == 2 { bits.skip(2) }                     // dsurmod
            let lfe = bits.read(1) == 1
            guard acmod != 0 else { return nil }               // 1+1 dual mono
            let shift = max(bsid, 8) - 8
            let rate = [48_000, 44_100, 32_000][fscod] >> shift
            let words = frameWords[fscod][frmsizecod]
            return DolbyAudioFormat(codec: .ac3, sampleRate: rate, acmod: acmod, mainChannels: channelsForACMOD[acmod], hasLFE: lfe,
                                    framesPerSyncframe: 1536, bitstreamID: bsid, syncframeSize: words * 2, isDependentSubstream: false)
        }
        guard bsid >= 11 && bsid <= 16 else { return nil }
        // E-AC-3: strmtyp(2) substreamid(3) frmsiz(11) fscod(2) [fscod2(2)|numblkscod(2)] numblkscod acmod(3) lfeon(1) bsid(5)
        let streamType = bits.read(2)
        bits.skip(3)
        let frameSize = (bits.read(11) + 1) * 2
        let fscod = bits.read(2)
        let rate: Int
        let blocks: Int
        if fscod == 3 {
            let fscod2 = bits.read(2)
            guard fscod2 < 3 else { return nil }
            rate = [24_000, 22_050, 16_000][fscod2]
            blocks = 6
        } else {
            rate = [48_000, 44_100, 32_000][fscod]
            blocks = [1, 2, 3, 6][bits.read(2)]
        }
        let acmod = bits.read(3)
        let lfe = bits.read(1) == 1
        guard acmod != 0 else { return nil }
        return DolbyAudioFormat(codec: .eac3, sampleRate: rate, acmod: acmod, mainChannels: channelsForACMOD[acmod], hasLFE: lfe,
                                framesPerSyncframe: 256 * blocks, bitstreamID: bsid, syncframeSize: frameSize,
                                isDependentSubstream: streamType == 1)
    }

    /// Syncframes in one packet and the total frames they decode to. A packet may hold several syncframes of
    /// the main stream, each optionally followed by dependent substreams. Nil when the packet is not a clean
    /// sequence of frames.
    static func frameCount(in bytes: UnsafeBufferPointer<UInt8>, format: DolbyAudioFormat) -> (syncframes: Int, hasDependent: Bool)? {
        var offset = 0
        var count = 0
        var dependent = false
        while offset + 8 <= bytes.count {
            guard let f = parse(UnsafeBufferPointer(rebasing: bytes[offset...])), f.codec == format.codec,
                  f.syncframeSize > 0, offset + f.syncframeSize <= bytes.count else { break }
            if f.isDependentSubstream { dependent = true } else { count += 1 }
            offset += f.syncframeSize
        }
        return count > 0 ? (count, dependent) : nil
    }

    // MARK: Format description

    /// The format description the renderer is handed with compressed packets.
    func makeFormatDescription(simulateRejection: Bool = false) -> CMAudioFormatDescription? {
        guard let tag = layoutTag else { return nil }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: audioFormatID, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(framesPerSyncframe), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channelCount), mBitsPerChannel: 0, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        if simulateRejection { asbd.mFormatID = kAudioFormatMPEG4AAC }
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                    layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                                                    magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                    formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    // MARK: Tables

    private static let channelsForACMOD = [2, 1, 2, 3, 3, 4, 4, 5]

    /// AC-3 syncframe sizes in 16-bit words, by fscod then frmsizecod (A/52 table 4.13).
    private static let frameWords: [[Int]] = [
        [64, 64, 80, 80, 96, 96, 112, 112, 128, 128, 160, 160, 192, 192, 224, 224, 256, 256, 320, 320, 384, 384, 448, 448,
         512, 512, 640, 640, 768, 768, 896, 896, 1024, 1024, 1152, 1152, 1280, 1280],
        [69, 70, 87, 88, 104, 105, 121, 122, 139, 140, 174, 175, 208, 209, 243, 244, 278, 279, 348, 349, 417, 418, 487, 488,
         557, 558, 696, 697, 835, 836, 975, 976, 1114, 1115, 1253, 1254, 1393, 1394],
        [96, 96, 120, 120, 144, 144, 168, 168, 192, 192, 240, 240, 288, 288, 336, 336, 384, 384, 480, 480, 576, 576, 672, 672,
         768, 768, 960, 960, 1152, 1152, 1344, 1344, 1536, 1536, 1728, 1728, 1920, 1920],
    ]
}

/// MSB-first bit reader over a byte buffer; reads past the end return zeros.
private struct BitReader {
    private let bytes: UnsafeBufferPointer<UInt8>
    private var position = 0

    init(_ bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

    mutating func skip(_ n: Int) { position += n }

    mutating func read(_ n: Int) -> Int {
        var value = 0
        for _ in 0..<n {
            let byte = position >> 3
            let bit = byte < bytes.count ? Int((bytes[byte] >> UInt8(7 - (position & 7))) & 1) : 0
            value = (value << 1) | bit
            position += 1
        }
        return value
    }
}

/// Hands AC-3 / E-AC-3 packets to the audio renderer as compressed samples, so the system decodes them
/// (and can spatialize Atmos or send the bitstream out where the output supports it).
///
/// The first packet's header decides the format; a stream this path cannot describe reports
/// `unsupported`, which the engine answers by switching to the libavcodec PCM decoder.
final class DolbyPassthroughDecoder: AudioSampleSource {
    /// Returned by `receive()` when the stream cannot be handed to the system as is.
    static let unsupported: Int32 = -0x44_4F_4C_42   // "DOLB"

    let codecName: String
    private let timeBase: AVRational
    private let startOffsetSeconds: Double
    private let signalsAtmos: Bool
    private var pending: [Output] = []
    private var format: DolbyAudioFormat?
    private var formatDescription: CMAudioFormatDescription?
    private var nextSample: Int64?
    /// Tests only: describes the stream to the renderer in a format it cannot play.
    var simulateRejection = false

    private let lock = NSLock()
    private var _format: DolbyAudioFormat?

    typealias Output = AudioDecoder.Output

    init(parameters: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational, startOffsetSeconds: Double) {
        codecName = FFmpeg.codecName(parameters.pointee.codec_id)
        self.timeBase = timeBase
        self.startOffsetSeconds = startOffsetSeconds
        signalsAtmos = parameters.pointee.codec_id == AV_CODEC_ID_EAC3 && parameters.pointee.profile == 30   // AV_PROFILE_EAC3_DDP_ATMOS
    }

    /// True for the codecs this path can carry.
    static func supports(_ id: AVCodecID) -> Bool { id == AV_CODEC_ID_AC3 || id == AV_CODEC_ID_EAC3 }

    /// The format read from the first packet; nil until one has been seen.
    var detectedFormat: DolbyAudioFormat? { lock.lock(); defer { lock.unlock() }; return _format }
    var sampleRate: Int32 { Int32(detectedFormat?.sampleRate ?? 0) }
    var channels: Int32 { Int32(detectedFormat?.channelCount ?? 0) }
    var pathDescription: String { "system decoder" }
    /// Set when the stream cannot be described to the system; the engine then decodes to PCM instead.
    private(set) var needsPCMFallback = false

    func send(_ packet: Packet?) -> Int32 {
        guard let packet else { return 0 }
        let p = packet.pointer.pointee
        guard let data = p.data, p.size > 8 else { return 0 }
        let bytes = UnsafeBufferPointer(start: UnsafePointer(data), count: Int(p.size))

        if format == nil {
            guard var f = DolbyAudioFormat.parse(bytes), f.layoutTag != nil, !f.isDependentSubstream else {
                needsPCMFallback = true
                return Self.unsupported
            }
            f.isAtmos = signalsAtmos
            guard let description = f.makeFormatDescription(simulateRejection: simulateRejection) else { needsPCMFallback = true; return Self.unsupported }
            format = f
            formatDescription = description
            lock.lock(); _format = f; lock.unlock()
        }
        // The description is fixed to the first frame; a different codec, rate or layout needs the PCM path.
        if let format, let now = DolbyAudioFormat.parse(bytes),
           now.codec != format.codec || now.sampleRate != format.sampleRate || now.acmod != format.acmod
            || now.hasLFE != format.hasLFE || now.framesPerSyncframe != format.framesPerSyncframe {
            needsPCMFallback = true
            return Self.unsupported
        }
        guard let format, let description = formatDescription,
              let counted = DolbyAudioFormat.frameCount(in: bytes, format: format) else { return 0 }
        // Packets that bring a dependent substream (7.1) would lose it to a stereo-minded 5.1 description.
        if counted.hasDependent { needsPCMFallback = true; return Self.unsupported }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: Int(p.size),
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: Int(p.size), flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block, CMBlockBufferAssureBlockMemory(block) == kCMBlockBufferNoErr,
              CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: Int(p.size)) == kCMBlockBufferNoErr
        else { return 0 }

        let rate = Int64(format.sampleRate)
        let frames = Int64(format.framesPerSyncframe * counted.syncframes)
        let timestamp = p.pts != REEL_AV_NOPTS_VALUE ? p.pts : p.dts
        let sourceSeconds = FFmpeg.seconds(timestamp, timeBase).map { $0 - startOffsetSeconds }
        var start: Int64
        if let next = nextSample, let s = sourceSeconds {
            start = abs(Double(next) / Double(rate) - s) < 0.1 ? next : FFmpeg.clampedInt64((s * Double(rate)).rounded())
        } else if let s = sourceSeconds {
            start = FFmpeg.clampedInt64((s * Double(rate)).rounded())
        } else {
            start = nextSample ?? 0
        }
        start = min(max(start, -(1 << 62)), 1 << 62)
        nextSample = start + frames

        let pts = CMTime(value: start, timescale: Int32(format.sampleRate))
        var timing = CMSampleTimingInfo(duration: CMTime(value: frames, timescale: Int32(format.sampleRate)),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var size = Int(p.size)
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: description,
                                               sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else { return 0 }
        pending.append(Output(sampleBuffer: sampleBuffer, start: pts, end: CMTime(value: start + frames, timescale: Int32(format.sampleRate))))
        return 0
    }

    func receive() -> AudioDecoder.Receive {
        if pending.isEmpty { return .needsInput }
        return .sample(pending.removeFirst())
    }

    func flush() {
        pending.removeAll()
        nextSample = nil
    }
}
