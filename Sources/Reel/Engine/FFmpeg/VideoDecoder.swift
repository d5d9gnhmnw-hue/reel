import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// libavcodec video decoding with VideoToolbox acceleration when the codec has
/// it, software otherwise. Every decoded frame comes out as a CMSampleBuffer
/// wrapping a CVPixelBuffer, ready for AVSampleBufferDisplayLayer.
final class VideoDecoder {
    struct Output {
        let sampleBuffer: CMSampleBuffer
        let presentationTime: CMTime
        let duration: CMTime
        var endTime: CMTime { presentationTime + duration }
    }

    enum Receive {
        case frame(Output)
        case needsInput
        case endOfStream
        case failure(Int32)
    }

    /// Replaced once, on the decode thread, if the hardware-only decoder cannot start (see `fallBackToSoftware`).
    private var context: UnsafeMutablePointer<AVCodecContext> { didSet { gavePicture = false } }
    /// A picture has come out since the last jump (or since this decoder was made).
    private var gavePicture = false
    /// H.264: the key picture of an open group the run began with, as long as pictures that are shown before it may still come.
    private var leadingBefore: Int64?
    /// How many more there can be (H.264 orders within 16 pictures, or 32 fields): a damaged time on the key picture must not cost the rest of the film.
    private var leadingLeft = 0
    private var runBegins = true
    /// A VideoToolbox context is in use and a damaged picture left its session unable to decode (every later picture fails with
    /// "hardware accelerator failed to decode picture" until the session is rebuilt): the next keyframe gets a fresh context.
    private var needsFreshSession = false
    private var hardwareContext = false
    /// Hardware decoding was asked for at the start (stays true while a spatial video decodes both views in software).
    private var hardwareRequested = false
    private var rebuildsWithoutAPicture = 0
    /// `softwareFallback` is the same codec, to be reopened with threads if its first picture comes from software.
    private var reopensForSoftware = false
    /// An error before the first picture means that the chip refuses the stream. Not so where the same codec is kept beside only because it
    /// runs on one thread (HEVC, VP9): there a damaged first packet would send the whole film to software, and a refusal shows as a software picture.
    private var errorsMeanRefusal = true
    /// The chip decodes this film on one thread, so that few pictures are kept back (`keepsFewPictures`).
    private var onOneThread = false
    /// On one thread: the packets since the last key picture, so that a film the chip refuses in the middle can go on with threads.
    private var sinceKeyframe: [Packet] = []
    /// It was refused too far from a key picture for that: the next one gets the threads.
    private var wantsThreadsAtKeyframe = false
    /// The stream marks pictures nothing is made from (`leaveOutNextIfUnused`).
    private let mayLeaveOut: Bool
    private var sawInterlaced = false
    /// The decoder libavcodec would pick by default, kept while a hardware-only decoder is in use.
    private var softwareFallback: UnsafePointer<AVCodec>?
    /// The decoder's own copy, so a later fallback does not depend on the demuxer's lifetime.
    private var parameters: UnsafeMutablePointer<AVCodecParameters>?
    /// Packets sent before the first frame came out, replayed into the fallback decoder.
    private var startupPackets: [Packet] = []
    /// Frames the fallback decoder produced while the replay made room for the next startup packet.
    private var replayedOutputs: [Output] = []
    /// The caller already asked the hardware decoder to drain; the fallback must be drained too.
    private var inputEnded = false
    private let timeBase: AVRational
    private let threadLimit: Int?
    /// Under 12 pictures a second: where frame threads would hold back seconds of pictures (see `open`).
    private let lowFrameRate: Bool
    private let frame = Frame()!
    private let fallbackFrameDuration: CMTime
    private let startOffset: CMTime
    private var formatDescription: CMVideoFormatDescription?
    private var lastPresentationTime: CMTime?
    private var lastDuration: CMTime = .invalid
    /// Deinterlacing stage (see Deinterlacer): built on the first frame flagged interlaced, dropped on seek.
    private let deinterlaceMode: DeinterlaceMode
    private let deinterlaceMethod: DeinterlaceMethod
    private var deinterlacer: Deinterlacer?
    private var deinterlaceFailed = false
    private var pixelShape: PixelShape
    /// The stream's field_order tag is a hint only; the frames' own flags decide.
    private let streamTaggedInterlaced: Bool
    /// Timestamp (in `timeBase`) fed to the deinterlacer last, to number frames that arrive without one.
    private var lastFedTimestamp: Int64?
    /// The frame being ingested came out of VideoToolbox, even if the deinterlacer copied it to memory since.
    private var inputIsHardware = false

    /// Set while compressed HEVC goes straight to the display layer for the system to decode (see CompressedVideoPath).
    private(set) var systemPath: CompressedVideoPath?
    /// Why a Dolby Vision stream is not on the system path (nil when it is, or the stream has no Dolby Vision).
    private(set) var systemPathSkipReason: String?
    /// Samples built from packets, waiting for `receive()` (system path).
    private var systemQueue: [Output] = []

    let codecName: String
    /// Counterclockwise quarter turns the display matrix asks for; the decoder delivers upright pixel buffers.
    private let quarterTurns: Int
    /// The display matrix mirrors the picture (flip horizontally, then turn by `quarterTurns`).
    private let flipped: Bool
    private let converter = SoftwarePictureConverter()
    private var rotationSession: VTPixelRotationSession?
    private var rotatedPool: CVPixelBufferPool?
    private var rotatedPoolKey: (OSType, Int, Int)?

    /// Facts the decode thread records and the main thread reads (statistics overlay, probe).
    private struct Diagnostics {
        var hardwareFrames = 0
        var softwareFrames = 0
        /// What decoded the newest picture (the counts above cover the whole file, over every decoder it had).
        var pictureFromHardware: Bool?
        /// Pictures that went through a copy into a new pixel buffer (software decode, or a format the chip's output cannot be shown as is).
        var copiedFrames = 0
        /// Times the hardware decoder was rebuilt after damage broke its session.
        var sessionRebuilds = 0
        var outputPixelFormat = ""
        var width: Int32 = 0
        var height: Int32 = 0
        var observedColor: HDRMetadata?
        var attachmentSummary = ""
        var decoderName = ""
        var threadCount = 0
        var deinterlace = DeinterlaceReport()
        var dynamic = DynamicHDRReport()
        /// Spatial video decoded as two views: pairs handed out, and left views that came without a right one.
        var stereoPairs = 0
        var stereoSingles = 0
        var softwareConversion: SoftwarePictureConverter.Report?
    }

    private var diagnostics = Diagnostics()
    private let diagnosticsLock = NSLock()

    private func withDiagnostics<T>(_ body: (inout Diagnostics) -> T) -> T {
        diagnosticsLock.lock(); defer { diagnosticsLock.unlock() }
        return body(&diagnostics)
    }

    var hardwareFrames: Int { withDiagnostics { $0.hardwareFrames } }
    var softwareFrames: Int { withDiagnostics { $0.softwareFrames } }
    var copiedFrames: Int { withDiagnostics { $0.copiedFrames } }
    var sessionRebuilds: Int { withDiagnostics { $0.sessionRebuilds } }
    var outputPixelFormat: String { withDiagnostics { $0.outputPixelFormat } }
    var width: Int32 { withDiagnostics { $0.width } }
    var height: Int32 { withDiagnostics { $0.height } }
    /// Color tags and HDR metadata as the first decoded frame reported them.
    var observedColor: HDRMetadata? { withDiagnostics { $0.observedColor } }
    /// Which HDR attachments the pixel buffers carry (for diagnostics).
    var attachmentSummary: String { withDiagnostics { $0.attachmentSummary } }
    /// Threads libavcodec was given; 0 when the decoder sizes its own pool (libdav1d).
    var threadCount: Int { withDiagnostics { $0.threadCount } }
    /// libavcodec's name for the decoder in use ("hevc", "av1", "libdav1d"…).
    var decoderName: String { withDiagnostics { $0.decoderName } }
    var decodedFrames: Int { hardwareFrames + softwareFrames }

    // MARK: - Spatial video (MV-HEVC, both views)

    private let stereoLock = NSLock()
    private var wantsStereo = false
    private var stereoActive = false
    private var leftViewID: Int32?
    private var pendingLeft: Output?
    /// The key under which a picture's sample buffer carries the right view (a CVPixelBuffer).
    static let secondViewKey = "ReelSecondView" as CFString

    /// Asks for both views of a spatial video; takes effect at the next `flush()` (a seek), so the caller restarts the picture there.
    func setStereoViews(_ on: Bool) { stereoLock.lock(); wantsStereo = on; stereoLock.unlock() }
    var isStereoActive: Bool { stereoLock.lock(); defer { stereoLock.unlock() }; return stereoActive }
    var stereoPairs: Int { withDiagnostics { $0.stereoPairs } }
    var stereoSingles: Int { withDiagnostics { $0.stereoSingles } }

    /// Reopens the decoder to decode every view (software) or only the base one (hardware again). Runs while nothing decodes.
    private func applyStereoSwitch() {
        stereoLock.lock(); let want = wantsStereo; let active = stereoActive; stereoLock.unlock()
        pendingLeft = nil
        guard want != active, systemPath == nil, let parameters, let codec = context.pointee.codec else { return }
        guard codecName.lowercased().contains("hevc") || codecName.lowercased().contains("h.265") else { return }
        guard let replacement = try? Self.open(codec, parameters: parameters, timeBase: timeBase, attachHardware: !want && hardwareRequested, threadLimit: threadLimit, allViews: want) else { return }
        var old: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&old)
        context = replacement
        hardwareContext = !want && hardwareRequested && Self.hasVideoToolbox(codec)
        // (With all its threads from here on, both ways.)
        onOneThread = false; sinceKeyframe = []; wantsThreadsAtKeyframe = false
        leftViewID = nil
        stereoLock.lock(); stereoActive = want; stereoLock.unlock()
        recordDecoder()
        noteDecoderChange()
    }

    /// One decoded frame of a stereo run: the first view of a time starts a pair, the other one completes it.
    private func ingestStereo(_ f: UnsafeMutablePointer<AVFrame>) {
        let id = reel_frame_view_id(f)
        if leftViewID == nil { leftViewID = id }
        guard let output = makeOutput(f) else { return }
        if id == leftViewID {
            if let lone = pendingLeft { replayedOutputs.append(lone); withDiagnostics { $0.stereoSingles += 1 } }
            pendingLeft = output
        } else if let left = pendingLeft, let right = CMSampleBufferGetImageBuffer(output.sampleBuffer) {
            CMSetAttachment(left.sampleBuffer, key: Self.secondViewKey, value: right, attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
            replayedOutputs.append(left)
            pendingLeft = nil
            withDiagnostics { $0.stereoPairs += 1 }
        }
    }

    private func takePendingLeft() -> Output? {
        guard let lone = pendingLeft else { return nil }
        pendingLeft = nil
        withDiagnostics { $0.stereoSingles += 1 }
        return lone
    }
    /// The system decodes this stream (compressed samples go to the display layer); `receive()` returns undecoded samples.
    var passesCompressedSamples: Bool { systemPath != nil }
    /// Dolby Vision and HDR10+ facts: which path the picture takes and what was seen and attached (see DynamicHDRReport).
    var dynamicHDR: DynamicHDRReport { withDiagnostics { $0.dynamic } }
    /// What the deinterlacing stage has done so far.
    var deinterlaceReport: DeinterlaceReport { withDiagnostics { $0.deinterlace } }

    /// Whether VideoToolbox decoded the newest picture; false if software did; nil before any picture, and after a switch back to the
    /// hardware decoder until its first one.
    var usesHardware: Bool? { withDiagnostics { $0.pictureFromHardware } }

    /// Another decoder took over: the readout follows it at once. Software is certain from here; hardware shows with its first picture.
    private func noteDecoderChange() {
        let certain: Bool? = hardwareContext ? nil : false
        withDiagnostics { $0.pictureFromHardware = certain; $0.softwareConversion = nil }
    }

    /// Container-level color tags, used when the bitstream itself does not say (VP9 has no
    /// transfer field; Matroska Colour elements are then the only source).
    var containerColor: HDRMetadata?

    /// - Parameter systemDolbyVision: lets a Dolby Vision HEVC stream skip decoding here: its compressed samples go to the display
    ///   layer and the system decodes them with Dolby Vision applied. Only the playing engine sets it; callers that need pixel
    ///   buffers (thumbnails, frame export, probing) leave it off.
    /// - Parameter simulateHardwareFailure: tests only. Opens the hardware-only decoder without a
    ///   VideoToolbox device so the software fallback path runs.
    init(parameters: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational, frameRate: Double,
         startOffsetSeconds: Double, hardware: Bool, containerColor: HDRMetadata? = nil,
         simulateHardwareFailure: Bool = false, threadLimit: Int? = nil, applyRotation: Bool = true,
         deinterlace: DeinterlaceMode = .fromEnvironment, deinterlaceMethod: DeinterlaceMethod = .bwdif, systemDolbyVision: Bool = false,
         pixelShape: PixelShape = PixelShape()) throws {
        self.pixelShape = pixelShape
        deinterlaceMode = deinterlace
        self.deinterlaceMethod = deinterlaceMethod
        let order = parameters.pointee.field_order
        streamTaggedInterlaced = order == AV_FIELD_TT || order == AV_FIELD_BB || order == AV_FIELD_TB || order == AV_FIELD_BT
        quarterTurns = applyRotation ? ((Int((reel_par_rotation(parameters) / 90).rounded()) % 4) + 4) % 4 : 0
        flipped = applyRotation && reel_par_flipped(parameters) != 0
        self.containerColor = containerColor
        self.hardwareRequested = hardware
        self.threadLimit = threadLimit
        self.lowFrameRate = frameRate > 0 && frameRate < 12
        mayLeaveOut = Self.marksUnusedPictures(parameters)
        _ = FFmpeg.configure
        codecName = FFmpeg.codecName(parameters.pointee.codec_id)
        guard let standard = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw FFmpegError(-1, "No decoder for \(codecName)")
        }
        if let copy = avcodec_parameters_alloc() {
            if avcodec_parameters_copy(copy, parameters) >= 0 {
                self.parameters = copy
            } else {
                var unused: UnsafeMutablePointer<AVCodecParameters>? = copy
                avcodec_parameters_free(&unused)
            }
        }
        self.timeBase = timeBase
        startOffset = CMTime(seconds: startOffsetSeconds, preferredTimescale: 90_000)
        fallbackFrameDuration = frameRate > 0 ? CMTime(seconds: 1 / frameRate, preferredTimescale: 90_000) : CMTime(value: 1, timescale: 30)

        // Some codecs have two decoders: the one libavcodec picks first is software-only, and the
        // one that can drive VideoToolbox decodes nothing without it. Prefer the hardware one when
        // this Mac has the decoder block, and keep the other as a fallback.
        var codec = standard
        if hardware, let preferred = Self.hardwareOnlyDecoder(for: parameters.pointee.codec_id), preferred != standard {
            codec = preferred
            softwareFallback = standard
        }
        // A VideoToolbox decoder may run on one thread (see `open`); when it turns out to produce software pictures, the same codec is
        // reopened with its normal threads (`receive()`).
        let few = lowFrameRate || threadLimit == nil && Self.keepsFewPictures(parameters.pointee.codec_id)
        if hardware, few, softwareFallback == nil, !simulateHardwareFailure, Self.hasVideoToolbox(codec) {
            softwareFallback = codec
            reopensForSoftware = true
            errorsMeanRefusal = lowFrameRate
        }
        do {
            context = try Self.open(codec, parameters: parameters, timeBase: timeBase,
                                    attachHardware: hardware && !simulateHardwareFailure, threadLimit: threadLimit, singleThreadHardware: few)
        } catch {
            guard let fallback = softwareFallback else { throw error }
            softwareFallback = nil
            context = try Self.open(fallback, parameters: parameters, timeBase: timeBase, attachHardware: hardware, threadLimit: threadLimit, singleThreadHardware: few)
        }
        hardwareContext = hardware && !simulateHardwareFailure && Self.hasVideoToolbox(context.pointee.codec)
        onOneThread = few && hardwareContext && context.pointee.thread_count == 1
        recordDecoder()
        withDiagnostics { $0.deinterlace.mode = deinterlace; $0.deinterlace.streamTaggedInterlaced = streamTaggedInterlaced }
        let dolbyVision = DolbyVisionConfig.from(parameters: parameters)
        withDiagnostics { $0.dynamic.dolbyVision = dolbyVision }
        if systemDolbyVision {
            let made = CompressedVideoPath.make(parameters: parameters, timeBase: timeBase, startOffsetSeconds: startOffsetSeconds,
                                                frameRate: frameRate, container: containerColor, hardwareDecoding: hardware)
            systemPath = made.path
            systemPathSkipReason = made.path == nil && dolbyVision != nil ? made.reason : nil
            if made.path != nil {
                withDiagnostics { $0.dynamic.path = .systemDolbyVision; $0.decoderName = "system Dolby Vision decoder" }
            }
        } else if dolbyVision != nil {
            systemPathSkipReason = "the system Dolby Vision path was not requested"
        }
        if systemPath == nil, let reason = systemPathSkipReason, dolbyVision != nil {
            withDiagnostics { $0.dynamic.pathNote = reason }
        }
    }

    /// The decoder that reaches VideoToolbox for codecs whose default decoder cannot, when this
    /// Mac decodes the codec in hardware. Today that is AV1: libdav1d is found first and is
    /// software-only, while libavcodec's own "av1" decoder is hardware-only.
    /// libavcodec has a VideoToolbox hardware configuration for this decoder (H.264, HEVC, VP9, AV1, MPEG-1/2/4, ProRes, H.263).
    static func hasVideoToolbox(_ codec: UnsafePointer<AVCodec>) -> Bool {
        var i: Int32 = 0
        while let config = avcodec_get_hw_config(codec, i) {
            if config.pointee.device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX, config.pointee.methods & Int32(AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) != 0 { return true }
            i += 1
        }
        return false
    }

    /// Frame threads keep back as many pictures as there are threads (about 18): more to read and decode before the first picture of a
    /// start or a jump, and their memory. The chip does the decoding and loses nothing on one thread with HEVC and VP9; with 4K H.264 at
    /// twice the speed it does, so H.264 keeps its threads.
    private static func keepsFewPictures(_ id: AVCodecID) -> Bool { id == AV_CODEC_ID_HEVC || id == AV_CODEC_ID_VP9 }

    static func hardwareOnlyDecoder(for id: AVCodecID) -> UnsafePointer<AVCodec>? {
        guard id == AV_CODEC_ID_AV1, VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) else { return nil }
        return avcodec_find_decoder_by_name("av1")
    }

    private static func open(_ codec: UnsafePointer<AVCodec>, parameters: UnsafeMutablePointer<AVCodecParameters>,
                             timeBase: AVRational, attachHardware: Bool, threadLimit: Int? = nil, singleThreadHardware: Bool = false,
                             allViews: Bool = false) throws -> UnsafeMutablePointer<AVCodecContext> {
        let name = String(cString: codec.pointee.name)
        guard let ctx = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "Could not allocate the video decoder") }
        do {
            try FFmpeg.check(avcodec_parameters_to_context(ctx, parameters), "Could not configure the video decoder")
            ctx.pointee.pkt_timebase = timeBase
            // A low-frame-rate stream whose decoder hands its work to VideoToolbox gets one thread: frame threading would hold back as many pictures as
            // there are threads (about 18 on a Max chip: seconds of delay at a low frame rate, a late start and slow seeks) and the
            // chip, not the CPU, does the decoding. If the first picture then arrives from software, `receive()` reopens it with threads.
            let hardwareOnly = attachHardware && singleThreadHardware && hasVideoToolbox(codec)
            ctx.pointee.thread_count = Int32(threadLimit ?? ProcessInfo.processInfo.environment["REEL_SW_THREADS"].flatMap(Int.init) ?? (hardwareOnly ? 1 : 0))
            ctx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
            if attachHardware {
                var device: UnsafeMutablePointer<AVBufferRef>? = nil
                if av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0 {
                    ctx.pointee.hw_device_ctx = device
                    ctx.pointee.get_format = reel_get_format_videotoolbox
                }
            }
            // Spatial video (MV-HEVC): ask for every view; libavcodec decodes them in software and hands them out one after the other.
            var options: OpaquePointer?
            if allViews { av_dict_set(&options, "view_ids", "-1", 0) }
            defer { av_dict_free(&options) }
            let opened = allViews ? avcodec_open2(ctx, codec, &options) : avcodec_open2(ctx, codec, nil)
            try FFmpeg.check(opened, "Could not open the \(name) decoder")
        } catch {
            // A context that never becomes `context` is not freed by deinit; release it (and its hardware device) here.
            var failed: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&failed)
            throw error
        }
        return ctx
    }

    /// Replaces the VideoToolbox decoder with a new one of the same kind, at a keyframe, after damage broke its session.
    func reopenHardwareContext() {
        needsFreshSession = false
        guard let parameters else { return }
        // (The new one has all its threads, so it is right also if the chip no longer takes the stream.)
        onOneThread = false; sinceKeyframe = []; wantsThreadsAtKeyframe = false
        let codec = context.pointee.codec
        // The chip refuses to decode what is left of this stream (the system decoder does no error concealment, libavcodec does):
        // after two fresh sessions that still fail, the rest of the file is decoded in software, which shows the damaged pictures
        // with the damage hidden instead of freezing on the last good one.
        rebuildsWithoutAPicture += 1
        if rebuildsWithoutAPicture > 2 {
            // FFmpeg's own AV1 decoder decodes nothing without the chip: the software one kept beside it takes over.
            let hardwareOnly = codec == Self.hardwareOnlyDecoder(for: parameters.pointee.codec_id)
            guard let replacement = try? Self.open(hardwareOnly ? (softwareFallback ?? codec!) : codec!, parameters: parameters, timeBase: timeBase, attachHardware: false, threadLimit: threadLimit) else { return }
            var old: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&old)
            context = replacement
            hardwareContext = false
            if hardwareOnly { softwareFallback = nil; startupPackets = [] }
            recordDecoder()
            noteDecoderChange()
            NSLog("%@", "Reel: VideoToolbox cannot decode this damaged \(codecName) stream; decoding the rest with \(decoderName)")
            return
        }
        guard let replacement = try? Self.open(codec!, parameters: parameters, timeBase: timeBase, attachHardware: true, threadLimit: threadLimit) else { return }
        var old: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&old)
        context = replacement
        withDiagnostics { $0.sessionRebuilds += 1 }
    }

    private func recordDecoder() {
        let name = String(cString: context.pointee.codec.pointee.name)
        let threads = Int(context.pointee.thread_count)
        let width = context.pointee.width, height = context.pointee.height
        withDiagnostics {
            $0.decoderName = name
            $0.threadCount = threads
            $0.width = width
            $0.height = height
        }
    }

    /// Swaps the hardware-only decoder for the software one when it produced nothing: VideoToolbox
    /// refused the stream (a profile or size the chip does not decode). Runs on the decode thread.
    private func fallBackToSoftware() -> Bool {
        guard let fallback = softwareFallback, let parameters, decodedFrames == 0 else { return false }
        softwareFallback = nil
        reopensForSoftware = false
        guard let replacement = try? Self.open(fallback, parameters: parameters, timeBase: timeBase, attachHardware: false, threadLimit: threadLimit) else { return false }
        var old: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&old)
        context = replacement
        hardwareContext = false
        recordDecoder()
        noteDecoderChange()
        NSLog("%@", "Reel: VideoToolbox did not accept this \(codecName) stream; decoding with \(decoderName)")
        let replay = startupPackets
        startupPackets = []
        onOneThread = false
        sinceKeyframe = []
        send(again: replay)
        return true
    }

    /// Replaces the decoder on one thread with the usual one. Without `finishingWhatIsIn`, what was sent since the last key picture goes to
    /// the new one again (its first software picture is not out yet); with it, the old one hands out what it holds first.
    private func takeThreads(finishingWhatIsIn: Bool) {
        let replay = finishingWhatIsIn ? [] : sinceKeyframe
        onOneThread = false; sinceKeyframe = []; wantsThreadsAtKeyframe = false
        softwareFallback = nil; reopensForSoftware = false
        guard let parameters, let replacement = try? Self.open(context.pointee.codec, parameters: parameters, timeBase: timeBase, attachHardware: true, threadLimit: threadLimit) else { return }
        if finishingWhatIsIn, avcodec_send_packet(context, nil) >= 0 {
            while avcodec_receive_frame(context, frame.pointer) >= 0 { ingest(frame.pointer); frame.unref() }
        }
        var old: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&old)
        context = replacement
        recordDecoder()
        noteDecoderChange()
        NSLog("%@", "Reel: VideoToolbox no longer takes this \(codecName) stream; decoding on \(context.pointee.thread_count == 0 ? "all" : String(context.pointee.thread_count)) threads")
        send(again: replay)
    }

    /// A decoder takes only a few packets before it wants its frames read; collect them as the replay goes.
    private func send(again replay: [Packet]) {
        for packet in replay {
            var result = avcodec_send_packet(context, packet.pointer)
            var attempts = 0
            while result == REEL_AVERROR_EAGAIN, attempts < 64 {
                while avcodec_receive_frame(context, frame.pointer) >= 0 {
                    ingest(frame.pointer)
                    frame.unref()
                }
                result = avcodec_send_packet(context, packet.pointer)
                attempts += 1
            }
        }
        if inputEnded { _ = avcodec_send_packet(context, nil) }
    }

    deinit {
        deinterlacer = nil
        if let rotationSession { VTPixelRotationSessionInvalidate(rotationSession) }
        var ctx: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&ctx)
        avcodec_parameters_free(&parameters)
    }

    /// The next packet's picture is shown to nobody: it is left out if no other picture is made from it. True: the decoder was told so.
    /// Not before the first picture (the way to software replays what was sent until then), nor before the first one after a jump: H.264 that is refreshed
    /// bit by bit says how many pictures on it is whole, and libavcodec's frame threads forget that at the first picture left out. Nowhere it could cost another picture.
    @discardableResult func leaveOutNextIfUnused(_ unseen: Bool) -> Bool {
        let leaveOut = unseen && mayLeaveOut && !sawInterlaced && !stereoActive && systemPath == nil && deinterlaceMode != .forced && decodedFrames > 0 && gavePicture
        context.pointee.skip_frame = leaveOut ? AVDISCARD_NONREF : AVDISCARD_DEFAULT
        return leaveOut
    }

    /// When a packet's picture is shown, as its decoded frame would say; nil when the packet does not say.
    func presentationTime(of packet: Packet) -> CMTime? {
        packet.pts == REEL_AV_NOPTS_VALUE ? nil : FFmpeg.cmTime(packet.pts, timeBase) - startOffset
    }

    /// H.264 and HEVC mark the pictures nothing is made from. Field pictures are left alone (in H.264 the second field of a pair may be marked so
    /// though the first is not), and so is HEVC in temporal layers: there the mark only speaks for a picture's own layer.
    private static func marksUnusedPictures(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        let order = parameters.pointee.field_order
        switch parameters.pointee.codec_id {
        case AV_CODEC_ID_H264: return order == AV_FIELD_PROGRESSIVE
        case AV_CODEC_ID_HEVC:
            guard order == AV_FIELD_PROGRESSIVE || order == AV_FIELD_UNKNOWN, let data = parameters.pointee.extradata else { return false }
            return hevcHasOneLayer(Array(UnsafeBufferPointer(start: data, count: Int(parameters.pointee.extradata_size))))
        default: return false
        }
    }

    /// Every sequence parameter set in `extradata` (an "hvcC" box, or a bare stream's) says one temporal layer. False when there is none to read.
    static func hevcHasOneLayer(_ extradata: [UInt8]) -> Bool {
        var units: [ArraySlice<UInt8>] = []
        if extradata.count > 23, extradata[0] == 1 {
            var at = 23
            for _ in 0..<Int(extradata[22]) {
                guard at + 3 <= extradata.count else { return false }
                let count = Int(extradata[at + 1]) << 8 | Int(extradata[at + 2])
                at += 3
                for _ in 0..<count {
                    guard at + 2 <= extradata.count else { return false }
                    let length = Int(extradata[at]) << 8 | Int(extradata[at + 1])
                    at += 2
                    guard at + length <= extradata.count else { return false }
                    units.append(extradata[at..<at + length])
                    at += length
                }
            }
        } else if extradata.count > 4 {
            for i in 0..<extradata.count - 3 where extradata[i] == 0 && extradata[i + 1] == 0 && extradata[i + 2] == 1 {
                units.append(extradata[(i + 3)...])
            }
        }
        var found = false
        for unit in units where unit.count > 2 {
            let first = unit[unit.startIndex], second = unit[unit.startIndex + 1]
            // Type 33 of the base layer: sps_max_sub_layers_minus1 follows the set's number.
            guard (first >> 1) & 0x3f == 33, first & 1 == 0, second >> 3 == 0 else { continue }
            guard (unit[unit.startIndex + 2] >> 1) & 7 == 0 else { return false }
            found = true
        }
        return found
    }

    /// Nil drains the decoder at end of stream.
    func send(_ packet: Packet?) -> Int32 {
        if packet == nil { inputEnded = true }
        if let systemPath {
            // The system decodes: wrap the packet as it is. A packet that cannot be wrapped is skipped like a corrupt one.
            guard let packet else { return 0 }
            guard let made = systemPath.sample(for: packet) else { return -1 }
            systemQueue.append(made.output)
            withDiagnostics {
                $0.hardwareFrames += 1
                $0.pictureFromHardware = true
                $0.dynamic.framesSeen += 1
                $0.dynamic.systemSamples += 1
                if made.scan.hasRPU { $0.dynamic.rpuSeen += 1 }
                if made.scan.hasHDR10Plus { $0.dynamic.hdr10PlusSeen += 1 }
                if made.scan.hasAmbientViewing { $0.dynamic.ambientSeen += 1 }
            }
            return 0
        }
        if let packet, isLeading(packet) { return 0 }
        if needsFreshSession, hardwareContext, packet?.isKeyframe == true { reopenHardwareContext() }
        if wantsThreadsAtKeyframe, packet?.isKeyframe == true { takeThreads(finishingWhatIsIn: true) }
        let result = avcodec_send_packet(context, packet?.pointer)
        if result < 0, result != REEL_AVERROR_EAGAIN, result != REEL_AVERROR_EOF, hardwareContext, decodedFrames > 0 { needsFreshSession = true }
        // A packet refused with "send again" is sent a second time by the caller; record it once, when accepted.
        if onOneThread, let packet, result >= 0 {
            if packet.isKeyframe { sinceKeyframe = [packet] }
            else if !sinceKeyframe.isEmpty { sinceKeyframe.append(packet); if sinceKeyframe.count > 32 { sinceKeyframe = [] } }
        }
        if softwareFallback != nil, let packet, result != REEL_AVERROR_EAGAIN {
            if decodedFrames == 0, startupPackets.count < 32 { startupPackets.append(packet) } else { startupPackets = [] }
        }
        if result < 0, result != REEL_AVERROR_EAGAIN, result != REEL_AVERROR_EOF, errorsMeanRefusal, fallBackToSoftware() {
            // The replay already handed this packet to the software decoder.
            return 0
        }
        return result
    }

    /// Whether this H.264 key picture begins an open group: made from itself alone (its first slice is I), but not one behind which nothing from before it is
    /// used (NAL unit type 5). Films that are refreshed bit by bit have neither: their "key pictures" are P.
    private func beginsOpenGroup(_ packet: Packet) -> Bool {
        guard let data = packet.pointer.pointee.data else { return false }
        let size = Int(packet.pointer.pointee.size)
        func verdict(_ at: Int) -> Bool? {   // of the NAL unit that begins at `at`: nil when it is no slice
            guard at + 1 < size else { return nil }
            switch data[at] & 0x1f {
            case 1: return data[at + 1] & 0xf0 == 0xb0 || data[at + 1] == 0x88   // first_mb_in_slice 0, slice_type 2 or 7
            case 2...5: return false
            default: return nil
            }
        }
        var at = 0
        if let extra = context.pointee.extradata, context.pointee.extradata_size > 6, extra[0] == 1 {
            let bytes = Int(extra[4] & 3) + 1
            while at + bytes < size {
                if let answer = verdict(at + bytes) { return answer }
                at += bytes + (0..<bytes).reduce(0) { $0 << 8 | Int(data[at + $1]) }
            }
        } else {
            while at + 3 < size {
                guard data[at] == 0, data[at + 1] == 0, data[at + 2] == 1 else { at += 1; continue }
                if let answer = verdict(at + 3) { return answer }
                at += 3
            }
        }
        return false
    }

    /// Open groups in H.264: a run that begins at such a key picture gets pictures right behind it that are shown before it and made from pictures of the group
    /// before, which nobody read. None of them can come out, and one the chip fails on costs its session, and with it every picture up to the next key picture.
    private func isLeading(_ packet: Packet) -> Bool {
        guard context.pointee.codec_id == AV_CODEC_ID_H264, packet.pts != REEL_AV_NOPTS_VALUE else { return false }
        if runBegins {
            runBegins = false
            guard packet.isKeyframe, beginsOpenGroup(packet) else { return false }
            leadingBefore = packet.pts
            leadingLeft = 32
            // The chip keeps the pictures from before the jump until a picture that says it may forget them, and an open group has none: what follows would be
            // made from pictures of the old place. So it begins anew.
            if hardwareContext, decodedFrames > 0, let parameters,
               let replacement = try? Self.open(context.pointee.codec, parameters: parameters, timeBase: timeBase, attachHardware: true, threadLimit: threadLimit, singleThreadHardware: onOneThread) {
                var old: UnsafeMutablePointer<AVCodecContext>? = context
                avcodec_free_context(&old)
                context = replacement
                needsFreshSession = false
            }
            return false
        }
        guard let key = leadingBefore else { return false }
        if packet.pts < key, leadingLeft > 0 { leadingLeft -= 1; return true }
        leadingBefore = nil
        return false
    }

    func receive() -> Receive {
        if systemPath != nil {
            if !systemQueue.isEmpty { return .frame(systemQueue.removeFirst()) }
            return inputEnded ? .endOfStream : .needsInput
        }
        while true {
            if !replayedOutputs.isEmpty { return .frame(replayedOutputs.removeFirst()) }
            let r = avcodec_receive_frame(context, frame.pointer)
            if r == REEL_AVERROR_EAGAIN { return .needsInput }
            if r == REEL_AVERROR_EOF {
                if let lone = takePendingLeft() { return .frame(lone) }
                // The deinterlacer holds the last frame back until it sees what follows; release it.
                if drainDeinterlacer() { continue }
                return .endOfStream
            }
            if r < 0, hardwareContext, decodedFrames > 0 { needsFreshSession = true }
            if r < 0 { return errorsMeanRefusal && fallBackToSoftware() ? receive() : .failure(r) }
            if reopensForSoftware, decodedFrames == 0, frame.pointer.pointee.format != AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
                // The chip did not take this stream (or no device): the single-threaded context is the wrong one for software.
                frame.unref()
                if fallBackToSoftware() { return receive() }
                reopensForSoftware = false
                continue
            }
            if onOneThread, decodedFrames > 0, frame.pointer.pointee.format != AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
                // The chip took the film and now does not (a joined film, a new size or profile): software needs the threads.
                if !sinceKeyframe.isEmpty { frame.unref(); takeThreads(finishingWhatIsIn: false); continue }
                wantsThreadsAtKeyframe = true
            }
            if frame.pointer.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue { needsFreshSession = false; rebuildsWithoutAPicture = 0 }
            ingest(frame.pointer)
            frame.unref()
            if softwareFallback != nil, !replayedOutputs.isEmpty { startupPackets = [] }
        }
    }

    func flush() {
        runBegins = true; leadingBefore = nil
        gavePicture = false
        systemQueue = []
        startupPackets = []
        replayedOutputs = []
        sinceKeyframe = []
        inputEnded = false
        applyStereoSwitch()
        avcodec_flush_buffers(context)
        lastPresentationTime = nil
        // Frames before and after a seek are unrelated; the graph's memory of the previous one must go.
        deinterlacer = nil
        lastFedTimestamp = nil
        withDiagnostics { $0.deinterlace.spanFrames = 0; $0.deinterlace.spanStart = nil }
    }

    // MARK: - Deinterlacing

    /// Turns one decoded frame into zero or more outputs on `replayedOutputs` (the pending queue): straight
    /// through when it is progressive and no graph exists, through the graph otherwise.
    private func ingest(_ f: UnsafeMutablePointer<AVFrame>) {
        // Before the two-view branch: its software pictures must not inherit "hardware" from the last one-view picture.
        inputIsHardware = f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue
        gavePicture = true
        pixelShape.apply(to: f)
        if stereoActive { ingestStereo(f); return }
        let interlaced = reel_frame_interlaced(f) != 0
        let topFirst = reel_frame_top_field_first(f) != 0
        if interlaced { sawInterlaced = true }
        withDiagnostics {
            $0.deinterlace.decodedFrames += 1
            if interlaced { $0.deinterlace.interlacedFrames += 1 }
        }
        guard deinterlaceMode != .off, !deinterlaceFailed else {
            if let output = makeOutput(f) { replayedOutputs.append(output) }
            return
        }
        if let existing = deinterlacer, !existing.accepts(f) {
            // The stream changed shape: finish the old graph's frames first, then start over.
            _ = drainDeinterlacer()
            deinterlacer = nil
        }
        if deinterlacer == nil {
            guard interlaced || deinterlaceMode == .forced else {
                if let output = makeOutput(f) { replayedOutputs.append(output) }
                return
            }
            let timeBase = self.timeBase
            guard let created = Deinterlacer(sample: f, timeBase: timeBase, threads: threadLimit, method: deinterlaceMethod, allFrames: deinterlaceMode == .forced) else {
                deinterlaceFailed = true
                withDiagnostics { $0.deinterlace.failed = true }
                NSLog("%@", "Reel: could not start a deinterlacer for \(codecName); interlaced frames are shown as decoded")
                if let output = makeOutput(f) { replayedOutputs.append(output) }
                return
            }
            deinterlacer = created
            withDiagnostics { $0.deinterlace.method = created.filterName }
        }
        guard let graph = deinterlacer else { return }
        if interlaced || deinterlaceMode == .forced {
            withDiagnostics {
                $0.deinterlace.deinterlacedFrames += 1
                if topFirst { $0.deinterlace.topFieldFirstFrames += 1 }
            }
        }
        // Filters order frames by timestamp; number frames the demuxer left untimed.
        var ts = reel_frame_timestamp(f)
        if ts == REEL_AV_NOPTS_VALUE {
            let step = f.pointee.duration > 0 ? f.pointee.duration : max(1, Int64((fallbackFrameDuration.seconds * Double(timeBase.den) / Double(max(1, timeBase.num))).rounded()))
            ts = (lastFedTimestamp ?? -step) &+ step
        }
        lastFedTimestamp = ts
        f.pointee.pts = ts
        if graph.send(f) < 0 { return }
        collect(from: graph)
    }

    /// Moves every frame the graph has ready onto the output queue.
    private func collect(from graph: Deinterlacer) {
        let out = Frame()!
        while graph.receive(into: out.pointer) >= 0 {
            defer { out.unref() }
            let tb = graph.outputTimeBase
            // best_effort_timestamp was copied from the input frame in the input time base; only pts is valid here.
            let pts = FFmpeg.cmTime(out.pointer.pointee.pts, tb) - startOffset
            let duration = out.pointer.pointee.duration > 0 ? FFmpeg.cmTime(out.pointer.pointee.duration, tb) : nil
            if let output = makeOutput(out.pointer, presentationTime: pts, duration: duration) {
                replayedOutputs.append(output)
                withDiagnostics {
                    $0.deinterlace.outputFrames += 1
                    $0.deinterlace.spanFrames += 1
                    if $0.deinterlace.spanStart == nil { $0.deinterlace.spanStart = output.presentationTime.seconds }
                    $0.deinterlace.spanEnd = output.presentationTime.seconds
                }
            }
        }
    }

    /// Flushes the graph at end of stream or before a rebuild. True when it produced frames to hand out.
    private func drainDeinterlacer() -> Bool {
        guard let graph = deinterlacer else { return false }
        _ = graph.send(nil)
        let before = replayedOutputs.count
        collect(from: graph)
        // A drained graph accepts nothing more; the next frame (after a seek or reconfiguration) builds a new one.
        deinterlacer = nil
        lastFedTimestamp = nil
        return replayedOutputs.count > before
    }

    // MARK: - Frame → CMSampleBuffer

    /// - Parameters:
    ///   - presentationTime: the frame's time when the caller already worked it out (frames from the deinterlacer,
    ///     whose timestamps are in another time base); otherwise read from the frame.
    ///   - duration: likewise; otherwise the frame's own duration or the stream's nominal one.
    private func makeOutput(_ f: UnsafeMutablePointer<AVFrame>, presentationTime: CMTime? = nil, duration explicitDuration: CMTime? = nil) -> Output? {
        var pixelBuffer: CVPixelBuffer
        if f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let raw = reel_frame_pixel_buffer(f) else { return nil }
            pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeUnretainedValue()
            withDiagnostics { $0.hardwareFrames += 1; $0.pictureFromHardware = true }
        } else {
            guard let converted = convertToPixelBuffer(f) else { return nil }
            pixelBuffer = converted
            withDiagnostics { $0.copiedFrames += 1 }
            let hardware = inputIsHardware
            withDiagnostics {
                if hardware { $0.hardwareFrames += 1 } else { $0.softwareFrames += 1 }
                $0.pictureFromHardware = hardware
            }
        }
        if quarterTurns != 0 || flipped, let turned = rotate(pixelBuffer) { pixelBuffer = turned }
        if reel_frame_interlaced(f) != 0 { Self.attachFieldOrder(to: pixelBuffer, topFieldFirst: reel_frame_top_field_first(f) != 0) }
        let pixelFormat = fourCC(CVPixelBufferGetPixelFormatType(pixelBuffer))
        withDiagnostics {
            $0.width = Int32(CVPixelBufferGetWidth(pixelBuffer))
            $0.height = Int32(CVPixelBufferGetHeight(pixelBuffer))
            $0.outputPixelFormat = pixelFormat
        }
        // Color primaries, transfer, matrix, chroma siting and HDR metadata travel with the pixel buffer.
        av_vt_pixbuf_set_attachments(nil, pixelBuffer, f)
        if quarterTurns % 2 == 1 { Self.turnPixelShape(of: pixelBuffer) }
        if f.pointee.format != AV_PIX_FMT_VIDEOTOOLBOX.rawValue, let tag = converter.matrixTag { CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, tag, .shouldPropagate) }
        Self.ensureHDRAttachments(on: pixelBuffer, from: f)
        attachDynamicMetadata(to: pixelBuffer, from: f)
        if let containerColor { Self.applyContainerColor(containerColor, on: pixelBuffer, from: f) }
        if observedColor == nil {
            var observed = HDRMetadata.from(frame: f)
            if let containerColor { observed = observed.merged(container: containerColor) }
            let summary = Self.describeAttachments(of: pixelBuffer)
            withDiagnostics { $0.observedColor = observed; $0.attachmentSummary = summary }
        }

        Self.completeColor(of: pixelBuffer)
        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: pixelBuffer) {
            var description: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &description)
            formatDescription = description
        }
        guard let description = formatDescription else { return nil }

        let duration = explicitDuration ?? (f.pointee.duration > 0 ? FFmpeg.cmTime(f.pointee.duration, timeBase) : fallbackFrameDuration)
        let ts = reel_frame_timestamp(f)
        let pts: CMTime
        if let presentationTime {
            pts = presentationTime
        } else if ts != REEL_AV_NOPTS_VALUE {
            pts = FFmpeg.cmTime(ts, timeBase) - startOffset
        } else if let last = lastPresentationTime {
            pts = last + (lastDuration.isValid ? lastDuration : duration)
        } else {
            pts = .zero
        }
        lastPresentationTime = pts
        lastDuration = duration

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                              formatDescription: description, sampleTiming: &timing,
                                                              sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else { return nil }
        return Output(sampleBuffer: sampleBuffer, presentationTime: pts, duration: duration)
    }

    /// Told nothing, the layer reads every size as BT.601; the system's player and Reel's own pictures of the film do not. And the same three names are
    /// drawn darker when the color space they make is not with them (FFmpeg adds it only for what the picture itself names).
    private static func completeColor(of buffer: CVPixelBuffer) {
        FrameImaging.tagIfUntagged(buffer)
        guard CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil) == nil, CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) != nil,
              CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) != nil, let tags = CVBufferCopyAttachments(buffer, .shouldPropagate),
              let space = CVImageBufferCreateColorSpaceFromAttachments(tags)?.takeRetainedValue() else { return }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
    }

    /// Pixels that were wider than high are higher than wide in a picture on its side.
    private static func turnPixelShape(of buffer: CVPixelBuffer) {
        guard let shape = CVBufferCopyAttachment(buffer, kCVImageBufferPixelAspectRatioKey, nil) as? [CFString: Any],
              let x = shape[kCVImageBufferPixelAspectRatioHorizontalSpacingKey], let y = shape[kCVImageBufferPixelAspectRatioVerticalSpacingKey] else { return }
        CVBufferSetAttachment(buffer, kCVImageBufferPixelAspectRatioKey, [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: y, kCVImageBufferPixelAspectRatioVerticalSpacingKey: x] as CFDictionary, .shouldPropagate)
    }

    /// A copy of `source` turned by the display matrix, or nil when the system cannot do it (the frame then shows unturned).
    private func rotate(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let sideways = quarterTurns % 2 == 1
        let width = sideways ? CVPixelBufferGetHeight(source) : CVPixelBufferGetWidth(source)
        let height = sideways ? CVPixelBufferGetWidth(source) : CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        if rotatedPool == nil || rotatedPoolKey! != (format, width, height) {
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &created)
            rotatedPool = created
            rotatedPoolKey = (format, width, height)
        }
        if rotationSession == nil {
            var session: VTPixelRotationSession?
            guard VTPixelRotationSessionCreate(kCFAllocatorDefault, &session) == noErr, let session else { return nil }
            // Counterclockwise quarter turns: 1 = 90° CCW = 270° CW.
            let rotation = [kVTRotation_0, kVTRotation_CCW90, kVTRotation_180, kVTRotation_CW90][quarterTurns]
            VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_Rotation, value: rotation)
            if flipped { VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_FlipHorizontalOrientation, value: kCFBooleanTrue) }
            rotationSession = session
        }
        var created: CVPixelBuffer?
        guard let rotatedPool, let rotationSession,
              CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, rotatedPool, &created) == kCVReturnSuccess, let destination = created,
              VTPixelRotationSessionRotateImage(rotationSession, source, destination) == noErr
        else { return nil }
        return destination
    }

    /// Software frames are converted on the CPU into a buffer the display takes: NV12 / P010 for 4:2:0, and NV16 / P210 / NV24 / P410 where the picture
    /// is 4:2:2 or 4:4:4, with the range and the color tags kept (see SoftwarePictureConverter).
    private func convertToPixelBuffer(_ src: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let out = converter.convert(src, fromHardwareDecoder: inputIsHardware)
        withDiagnostics { $0.softwareConversion = converter.report }
        return out
    }

    /// What the CPU conversion has done so far (nil until a software frame was converted).
    var softwareConversion: SoftwarePictureConverter.Report? { withDiagnostics { $0.softwareConversion } }

    static let maximumDimension: Int32 = SoftwarePictureConverter.maximumDimension

    /// Tells the system a buffer still holds two interleaved fields (two fields per frame, which one is first in
    /// time). Only frames the deinterlacer did not process get it: after the stage the picture is progressive,
    /// and a buffer claiming fields would invite a second deinterlace downstream.
    static func attachFieldOrder(to pixelBuffer: CVPixelBuffer, topFieldFirst: Bool) {
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferFieldCountKey, 2 as CFNumber, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferFieldDetailKey,
                              (topFieldFirst ? kCVImageBufferFieldDetailTemporalTopFirst : kCVImageBufferFieldDetailTemporalBottomFirst) as CFString,
                              .shouldPropagate)
    }

    // MARK: - Dynamic HDR metadata

    /// Per-frame metadata FFmpeg exports on the decoded frame goes onto the pixel buffer under the keys and in the byte
    /// layouts the system's own decoder uses (measured; see CompressedVideoPath). Only what the frame carries: a buffer
    /// from a reused pool never keeps a previous frame's HDR10+ or RPU, and nothing is made up.
    private func attachDynamicMetadata(to pixelBuffer: CVPixelBuffer, from f: UnsafeMutablePointer<AVFrame>) {
        let hardware = f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue || inputIsHardware
        if ProcessInfo.processInfo.environment["REEL_DEBUG_SIDEDATA"] != nil {
            var line = "side data:"
            for i in 0..<Int(f.pointee.nb_side_data) { if let sd = f.pointee.side_data[i] { line += " \(sd.pointee.type.rawValue)(\(sd.pointee.size))" } }
            line += " | AVDynamicHDRPlus swift size \(MemoryLayout<AVDynamicHDRPlus>.size)"
            NSLog("%@", line)
        }
        let hdr10Plus = DynamicHDRPayload.hdr10Plus(from: f)
        let rpu = DynamicHDRPayload.dolbyVisionRPU(from: f)
        let ambient = DynamicHDRPayload.ambientViewing(from: f)
        var hdr10PlusAttached = false, rpuAttached = false, ambientAttached = false
        if let hdr10Plus {
            CVBufferSetAttachment(pixelBuffer, DynamicHDRPayload.hdr10PlusKey, hdr10Plus as CFData, .shouldPropagate)
            hdr10PlusAttached = true
        } else {
            CVBufferRemoveAttachment(pixelBuffer, DynamicHDRPayload.hdr10PlusKey)
        }
        if let rpu, Self.attachesDolbyVisionRPU, let config = withDiagnostics({ $0.dynamic.dolbyVision }), config.profile != 5 {
            CVBufferSetAttachment(pixelBuffer, DynamicHDRPayload.dolbyVisionRPUKey, rpu as CFData, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, DynamicHDRPayload.dolbyVisionCompatibilityKey, config.compatibilityID as CFNumber, .shouldPropagate)
            rpuAttached = true
        } else {
            CVBufferRemoveAttachment(pixelBuffer, DynamicHDRPayload.dolbyVisionRPUKey)
            CVBufferRemoveAttachment(pixelBuffer, DynamicHDRPayload.dolbyVisionCompatibilityKey)
        }
        if let ambient {
            if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferAmbientViewingEnvironmentKey, nil) == nil {
                CVBufferSetAttachment(pixelBuffer, kCVImageBufferAmbientViewingEnvironmentKey, ambient as CFData, .shouldPropagate)
            }
            ambientAttached = true
        }
        withDiagnostics {
            $0.dynamic.path = hardware ? .videoToolboxViaFFmpeg : .software
            $0.dynamic.framesSeen += 1
            if hdr10Plus != nil { $0.dynamic.hdr10PlusSeen += 1 }
            if hdr10PlusAttached { $0.dynamic.hdr10PlusAttached += 1 }
            if rpu != nil { $0.dynamic.rpuSeen += 1 }
            if rpuAttached { $0.dynamic.rpuAttached += 1 }
            if ambient != nil { $0.dynamic.ambientSeen += 1 }
            if ambientAttached { $0.dynamic.ambientAttached += 1 }
            if $0.dynamic.pathNote == nil, let dv = $0.dynamic.dolbyVision, dv.profile == 5 {
                $0.dynamic.pathNote = "profile 5 has no HDR-compatible base layer; only the system's Dolby Vision decoder shows it correctly"
            }
        }
    }

    /// Whether the Dolby Vision RPU is put on decoded pixel buffers of profile 8.x streams. Off until a check on a Dolby
    /// Vision display shows the display layer uses it there: the bytes are what the system decoder reports, but whether
    /// it acts on them when the picture was decoded elsewhere is not measurable without such a display.
    static var attachesDolbyVisionRPU: Bool { ProcessInfo.processInfo.environment["REEL_ATTACH_RPU"] == "1" }

    /// The system reported decode failures for samples sent on the system path.
    func noteSystemDecodeFailures(_ count: Int) { withDiagnostics { $0.dynamic.systemFailures += count } }

    /// Sets the note shown next to the path (fallback reasons).
    func setPathNote(_ note: String?) { withDiagnostics { $0.dynamic.pathNote = note } }

    func markPreRoll(_ output: Output, before target: CMTime) { CompressedVideoPath.markPreRoll(output, before: target) }

    // MARK: - HDR attachments

    /// FFmpeg tags primaries/transfer/matrix; the static HDR metadata (ST 2086 mastering
    /// display, CTA-861.3 light levels) is attached here when it is missing, in the SEI byte
    /// layouts CoreVideo expects, so the display layer can tone-map and drive EDR correctly.
    static func ensureHDRAttachments(on pixelBuffer: CVPixelBuffer, from f: UnsafeMutablePointer<AVFrame>) {
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) == nil,
           let sd = av_frame_get_side_data(f, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA),
           sd.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            let m = UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVMasteringDisplayMetadata.self)
            if let data = masteringDisplayPayload(m) {
                CVBufferSetAttachment(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, data as CFData, .shouldPropagate)
            }
        }
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferContentLightLevelInfoKey, nil) == nil,
           let sd = av_frame_get_side_data(f, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL),
           sd.pointee.size >= MemoryLayout<AVContentLightMetadata>.size {
            let l = UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVContentLightMetadata.self)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferContentLightLevelInfoKey, contentLightLevelPayload(l) as CFData, .shouldPropagate)
        }
    }

    /// Fills in transfer/primaries/matrix from the container when the frame left them unspecified.
    static func applyContainerColor(_ container: HDRMetadata, on pixelBuffer: CVPixelBuffer, from f: UnsafeMutablePointer<AVFrame>) {
        if f.pointee.color_trc == AVCOL_TRC_UNSPECIFIED, let transfer = container.transfer,
           let cv = HDRMetadata.transferNames.first(where: { $0.value == transfer })?.key {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, cv as CFString, .shouldPropagate)
        }
        if f.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED, let primaries = container.primaries,
           let cv = HDRMetadata.primariesNames.first(where: { $0.value == primaries })?.key {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, cv as CFString, .shouldPropagate)
        }
        if f.pointee.colorspace == AVCOL_SPC_UNSPECIFIED, let matrix = container.matrix,
           let cv = HDRMetadata.matrixNames.first(where: { $0.value == matrix })?.key {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, cv as CFString, .shouldPropagate)
        }
    }

    /// SMPTE ST 2086 payload as CoreVideo wants it: G, B, R chromaticities and the white point
    /// as big-endian uint16 in 0.00002 units, then max and min luminance as uint32 in 0.0001 cd/m².
    static func masteringDisplayPayload(_ m: AVMasteringDisplayMetadata) -> Data? {
        guard m.has_primaries != 0, m.has_luminance != 0 else { return nil }
        var data = Data(capacity: 24)
        func put16(_ r: AVRational) {
            let v = UInt16(clamping: FFmpeg.clampedInt64((FFmpeg.rationalDouble(r) * 50000).rounded()))
            data.append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xff)])
        }
        func put32(_ r: AVRational) {
            let v = UInt32(clamping: FFmpeg.clampedInt64((FFmpeg.rationalDouble(r) * 10000).rounded()))
            data.append(contentsOf: [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)])
        }
        // FFmpeg stores R, G, B; the SEI order is G, B, R.
        put16(m.display_primaries.1.0); put16(m.display_primaries.1.1)
        put16(m.display_primaries.2.0); put16(m.display_primaries.2.1)
        put16(m.display_primaries.0.0); put16(m.display_primaries.0.1)
        put16(m.white_point.0); put16(m.white_point.1)
        put32(m.max_luminance)
        put32(m.min_luminance)
        return data
    }

    /// CTA-861.3 payload: MaxCLL then MaxFALL as big-endian uint16.
    static func contentLightLevelPayload(_ l: AVContentLightMetadata) -> Data {
        let cll = UInt16(clamping: Int(l.MaxCLL)), fall = UInt16(clamping: Int(l.MaxFALL))
        return Data([UInt8(cll >> 8), UInt8(cll & 0xff), UInt8(fall >> 8), UInt8(fall & 0xff)])
    }

    /// "PQ · BT.2020 · BT.2020 matrix · mastering ✓ · CLL ✓" from the buffer's attachments.
    static func describeAttachments(of pixelBuffer: CVPixelBuffer) -> String {
        func string(_ key: CFString) -> String? { CVBufferCopyAttachment(pixelBuffer, key, nil) as? String }
        var parts: [String] = []
        if let t = string(kCVImageBufferTransferFunctionKey) { parts.append(Self.shortName(t)) }
        if let p = string(kCVImageBufferColorPrimariesKey) { parts.append(Self.shortName(p)) }
        if let m = string(kCVImageBufferYCbCrMatrixKey) { parts.append(Self.shortName(m) + " matrix") }
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) != nil { parts.append("mastering ✓") }
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferContentLightLevelInfoKey, nil) != nil { parts.append("CLL ✓") }
        return parts.joined(separator: " · ")
    }

    /// Every attachment key on a pixel buffer, with the size of data ones: for diagnostics that must show what the system gets.
    static func attachmentKeys(of pixelBuffer: CVPixelBuffer) -> String {
        var parts: [String] = []
        for mode in [CVAttachmentMode.shouldPropagate, .shouldNotPropagate] {
            guard let all = CVBufferCopyAttachments(pixelBuffer, mode) as? [String: Any] else { continue }
            for (key, value) in all.sorted(by: { $0.key < $1.key }) {
                if let data = value as? Data { parts.append("\(key)(\(data.count) B)") } else { parts.append(key) }
            }
        }
        return parts.joined(separator: ", ")
    }

    private static func shortName(_ cvName: String) -> String {
        if let transfer = HDRMetadata.transferNames[cvName] { return HDRMetadata.transferLabel(transfer) }
        if let primaries = HDRMetadata.primariesNames[cvName] { return HDRMetadata.primariesLabel(primaries) }
        if let matrix = HDRMetadata.matrixNames[cvName] { return HDRMetadata.primariesLabel(matrix) }
        return cvName
    }

    private func fourCC(_ code: OSType) -> String {
        let bytes = [UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff), UInt8((code >> 8) & 0xff), UInt8(code & 0xff)]
        return String(bytes: bytes, encoding: .ascii) ?? String(code)
    }
}
