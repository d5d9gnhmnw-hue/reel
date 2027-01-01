import AVFoundation
import CFFmpeg
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What a thumbnail or a saved frame is asked to be.
struct FrameRequest: Sendable {
    var seconds: Double
    /// Longest side in pixels; nil keeps the full resolution.
    var maxDimension: Int?
    /// Decode up to the exact frame (saving) instead of taking the nearest keyframe (hover previews).
    var exact: Bool
    /// Also produce a 10-bit PQ HEIC when the source is HDR.
    var wantsHDRData = false
}

/// One decoded picture, as a displayable SDR image and, for HDR sources on request, an HDR file body.
struct RenderedFrame: @unchecked Sendable {
    var image: CGImage
    var hdrHEIC: Data?
    var isHDR: Bool
    /// Timeline seconds of the frame that was actually decoded (nil when the generator does not say).
    var time: Double?
    /// The picture is what a projected (360 or 3D) window shows, captured from its own view; the stored turn and crop are not applied on top of it.
    /// Decided when the picture was made, not when it is written: the render of a flat frame takes a moment, and the projection can change meanwhile.
    var isProjectedView = false
}

struct FrameError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Pixel buffer → upright, aspect-correct, SDR `CGImage`. HDR (PQ and HLG) is tone-mapped to SDR
/// with Core Image's headroom filter so highlights compress instead of clipping or washing out.
enum FrameImaging {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func isHDR(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard let transfer = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String else { return false }
        return transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            || transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
    }

    /// Source range for tone mapping, relative to SDR white (203 nits): from MaxCLL, else the mastering display, else 1000 nits.
    static func peakHeadroom(_ pixelBuffer: CVPixelBuffer) -> Double {
        var nits = 0.0
        if let data = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferContentLightLevelInfoKey, nil) as? Data, data.count >= 2 {
            let maxCLL = Double(UInt16(data[data.startIndex]) << 8 | UInt16(data[data.startIndex + 1]))
            nits = maxCLL
        } else if let data = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data, data.count >= 20 {
            let i = data.startIndex + 16
            let raw = UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
            let maxLuminance = Double(raw) / 10000
            nits = maxLuminance
        }
        return headroom(peakNits: nits)
    }

    /// The source range for every HDR to standard range step. A stated peak of 50 nits or less says nothing and counts as 1000.
    /// Limited, because a larger source range pushes SDR white (203 nits) down to a dim gray: to 4 for a still picture, and to
    /// `videoLimit` for a converted video.
    static func headroom(peakNits: Double, limit: Double = 4) -> Double {
        let nits = peakNits > 50 ? peakNits : 1000
        return min(limit, max(1.5, nits / 203))
    }

    /// 1000 nits, what most HDR films are made for: their highlights up to there keep their detail in a converted video, and a film that
    /// states more is converted like one of them.
    static let videoLimit = 1000.0 / 203

    /// Orientation that turns a picture upright, given the stream's display rotation (degrees, counterclockwise).
    static func orientation(forRotation degrees: Double) -> CGImagePropertyOrientation {
        let normalized = ((Int((degrees / 90).rounded()) % 4) + 4) % 4
        switch normalized {
        case 1: return .left      // 90° counterclockwise
        case 2: return .down
        case 3: return .right     // 270° counterclockwise = 90° clockwise
        default: return .up
        }
    }

    /// Untagged video gets the usual guess (BT.601 matrix below HD, BT.709 from 1280 wide or 577 high up,
    /// primaries left as BT.709 so no gamut conversion is applied), so colors match what an untagged file decodes to elsewhere.
    static func tagIfUntagged(_ pixelBuffer: CVPixelBuffer) {
        guard CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) == nil else { return }
        let hd = CVPixelBufferGetWidth(pixelBuffer) >= 1280 || CVPixelBufferGetHeight(pixelBuffer) > 576
        // What names BT.2020 colors or an HDR curve and only leaves the matrix out is BT.2020 throughout.
        let wide = isHDR(pixelBuffer) || CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) as? String == kCVImageBufferColorPrimaries_ITU_R_2020 as String
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, (wide ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4), .shouldPropagate)
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) == nil {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, wide ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        }
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) == nil {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        }
    }

    /// The whole picture in another size, in whole pixels. At its edges it is scaled as if it went on, or the outermost lines would be half see-through.
    private static func scaled(_ image: CIImage, by factor: CGSize) -> CIImage {
        let from = image.extent, to = CGRect(x: 0, y: 0, width: max(1, (from.width * factor.width).rounded()), height: max(1, (from.height * factor.height).rounded()))
        let x = to.width / from.width, y = to.height / from.height
        return image.transformed(by: CGAffineTransform(translationX: -from.minX, y: -from.minY)).clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: y, kCIInputAspectRatioKey: x / y]).cropped(to: to)
    }

    static func render(_ pixelBuffer: CVPixelBuffer, rotation: Double, flipped: Bool = false, pixelAspect: Double, request: FrameRequest, time: Double?) -> RenderedFrame? {
        let pixelBuffer = DeepPicture.forCoreImage(pixelBuffer)
        tagIfUntagged(pixelBuffer)
        var image = CIImage(cvPixelBuffer: pixelBuffer, options: [.applyOrientationProperty: false])
        let hdr = isHDR(pixelBuffer)
        if pixelAspect > 0, abs(pixelAspect - 1) > 0.001 {
            image = scaled(image, by: CGSize(width: pixelAspect, height: 1))
        }
        // A mirrored display matrix: flip first, then turn (the order reel_par_rotation reads it in).
        if flipped { image = image.oriented(.upMirrored) }
        image = image.oriented(orientation(forRotation: rotation))
        if let limit = request.maxDimension {
            let longest = max(image.extent.width, image.extent.height)
            if longest > CGFloat(limit), longest > 0 {
                image = scaled(image, by: CGSize(width: CGFloat(limit) / longest, height: CGFloat(limit) / longest))
            }
        }
        let extent = image.extent.integral
        guard extent.width >= 1, extent.height >= 1, extent.width < 20000, extent.height < 20000 else { return nil }

        var heic: Data?
        if hdr, request.wantsHDRData, let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            heic = try? context.heif10Representation(of: image, colorSpace: pq, options: [:])
        }
        var display = image
        if hdr {
            display = image.applyingFilter("CIToneMapHeadroom", parameters: [
                "inputSourceHeadroom": peakHeadroom(pixelBuffer), "inputTargetHeadroom": 1.0,
            ])
        }
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = context.createCGImage(display, from: extent, format: .RGBA8, colorSpace: srgb) else { return nil }
        return RenderedFrame(image: cgImage, hdrHEIC: heic, isHDR: hdr, time: time)
    }
}

// MARK: - AVFoundation

/// Frames through `AVAssetImageGenerator`, for files the native engine plays. The system tone-maps HDR itself.
final class NativeFrameGenerator: @unchecked Sendable {
    private let generator: AVAssetImageGenerator

    init(url: URL) {
        let asset = AVURLAsset(url: SourceItems.addressForSystem(url), options: NetworkSource.assetOptions(for: url))
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
    }

    func cancel() { generator.cancelAllCGImageGeneration() }

    func frame(_ request: FrameRequest) async throws -> RenderedFrame {
        if request.exact {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        } else {
            // Any nearby sync sample will do for a preview, which is much cheaper than decoding to the exact frame.
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
        }
        if let limit = request.maxDimension { generator.maximumSize = CGSize(width: limit, height: limit) } else { generator.maximumSize = .zero }
        let time = CMTime(seconds: max(0, request.seconds), preferredTimescale: 600)
        let result = try await generator.image(at: time)
        return RenderedFrame(image: result.image, hdrHEIC: nil, isHDR: false, time: result.actualTime.seconds)
    }
}

// MARK: - FFmpeg

/// Frames from files only FFmpeg opens, and exact or HDR frames for any local file. Owns a demuxer and
/// decoder of its own (never the playing session's), opened lazily, read-only, with the same protocol
/// whitelist and interrupt token as the playing demuxer. Not thread-safe: use from one queue at a time.
final class FFmpegFrameGenerator: @unchecked Sendable {
    private let url: URL
    private var demuxer: Demuxer?
    private var decoder: VideoDecoder?
    private var streamIndex = 0
    private var rotation = 0.0
    private var flipped = false
    private var pixelAspect = 1.0
    private let interrupt = IOInterruptToken()
    private var usesHardware = true
    /// Keyframe previews stop after this many packets without a picture.
    private static let previewPacketLimit = 120
    private static let exactPacketLimit = 4000

    private let openLock = NSLock()
    private var _holdsDecoder = false
    /// Whether the decoder (and its two worker threads) is open right now. Readable from any thread (diagnostics: the soak counts these workers).
    var holdsDecoder: Bool { openLock.lock(); defer { openLock.unlock() }; return _holdsDecoder }
    /// Worker threads of the decoder `open()` makes (its thread limit).
    static let decoderWorkers = 2

    init(url: URL) { self.url = url }

    deinit { interrupt.cancel() }

    /// Abandons a blocking read from any thread; the generator is unusable afterwards.
    func abort() { interrupt.cancel() }

    private func open() throws {
        guard demuxer == nil else { return }
        // Local files only: a preview must never open a second connection to a server.
        guard url.isFileURL else { throw FrameError("Frames are only generated for local files") }
        let opened = try Demuxer(url: url, interrupt: interrupt)
        opened.joinTimeline()   // hover pictures of a recording with a jump in its clock come from the right place
        let info = MediaProbe.refined(opened.info, using: opened)
        guard let video = info.primaryVideo else { throw FrameError("No video stream") }
        opened.setActiveStreams([video.index])
        // One or two threads: previews must not compete with playback for cores.
        let decoder = try VideoDecoder(parameters: opened.codecParameters(video.index), timeBase: opened.timeBase(video.index),
                                       frameRate: opened.averageFrameRate(video.index), startOffsetSeconds: opened.startOffsetSeconds,
                                       hardware: usesHardware, containerColor: video.hdr, threadLimit: Self.decoderWorkers, applyRotation: false)
        streamIndex = video.index
        rotation = reel_stream_rotation(opened.stream(video.index))
        flipped = reel_stream_flipped(opened.stream(video.index)) != 0
        pixelAspect = video.sampleAspectRatio > 0 ? video.sampleAspectRatio : 1
        demuxer = opened
        self.decoder = decoder
        openLock.lock(); _holdsDecoder = true; openLock.unlock()
    }

    func frame(_ request: FrameRequest, isCancelled: () -> Bool = { false }) throws -> RenderedFrame {
        // The video chip cannot start at every key picture (one that is no complete restart): it then gives nothing, or only a picture seconds later.
        do {
            let made = try attempt(request, from: request.seconds, isCancelled: isCancelled)
            guard usesHardware, request.exact, let time = made.time, time > request.seconds + 1 else { return made }
        } catch let error as FrameError {
            guard usesHardware, decoder != nil else { throw error }
        }
        usesHardware = false
        demuxer = nil
        decoder = nil
        // Further back for an exact one: such a picture is whole only when a few seconds more are decoded.
        return try attempt(request, from: request.exact ? request.seconds - 5 : request.seconds, isCancelled: isCancelled)
    }

    private func attempt(_ request: FrameRequest, from start: Double, isCancelled: () -> Bool) throws -> RenderedFrame {
        try open()
        guard let demuxer, let decoder else { throw FrameError("Not open") }
        try demuxer.seek(to: max(0, start))
        decoder.flush()
        // A bare picture stream has no index and is read from the top, however far away the place is.
        let limit = !request.exact ? Self.previewPacketLimit : demuxer.info.isRawPictures ? Int.max : Self.exactPacketLimit
        let target = request.seconds
        var best: VideoDecoder.Output?
        var packets = 0
        var drained = false

        /// Takes every frame the decoder has ready; returns the output to use once one qualifies.
        /// An exact picture is the last one that begins at or before the place: in MKV, WebM and TS the length a picture states
        /// says nothing about how long it stands (a still states that of any other picture), so only the next one's time counts.
        /// The window's layer is as strict: after Next Frame the clock can stand a few hundred-thousandths of a second before a picture, which is
        /// then not shown yet. (A millionth is allowed for the rounding of the numbers.)
        func collect() -> VideoDecoder.Output? {
            while true {
                switch decoder.receive() {
                case .frame(let output):
                    if !request.exact { return output }
                    let time = output.presentationTime.seconds
                    if time > target + 0.000001 { return best ?? output }
                    best = output
                    if time >= target - 0.000001 { return output }
                case .needsInput, .endOfStream, .failure: return nil
                }
            }
        }

        readLoop: while packets < limit {
            if isCancelled() { throw CancellationError() }
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == streamIndex else { continue }
                packets += 1
                var result = decoder.send(packet)
                var retries = 0
                while result == REEL_AVERROR_EAGAIN, retries < 8 {
                    if let hit = collect() { return try make(hit, request) }
                    result = decoder.send(packet)
                    retries += 1
                }
                if let hit = collect() { return try make(hit, request) }
            case .endOfStream, .failure:
                break readLoop
            }
        }
        // Frame-threaded decoders hold frames back until drained.
        if !drained { drained = true; _ = decoder.send(nil) }
        if let hit = collect() { return try make(hit, request) }
        if let best { return try make(best, request) }
        throw FrameError("No picture decoded")
    }

    private func make(_ output: VideoDecoder.Output, _ request: FrameRequest) throws -> RenderedFrame {
        guard let buffer = CMSampleBufferGetImageBuffer(output.sampleBuffer),
              let rendered = FrameImaging.render(buffer, rotation: rotation, flipped: flipped, pixelAspect: pixelAspect, request: request, time: output.presentationTime.seconds)
        else { throw FrameError("Could not convert the picture") }
        return rendered
    }
}
