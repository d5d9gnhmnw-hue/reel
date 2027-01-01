import CFFmpeg
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

/// One picture from a video file, for Quick Look: the thumbnail in the Finder and the poster in the preview. Used by the two Quick Look extensions
/// inside Reel.app, which cannot share code with the app's own player (an app extension is a separate program), so this is a small, self-contained
/// reader built only for this job, with limits the player does not need:
///
/// - local regular files only (never a network address, a device or a pipe), and `protocol_whitelist=file`;
/// - only containers on `allowedContainers` (so a playlist, a `concat` list or a stream description can never lead to another file);
/// - never opens a subtitle, sidecar or any other file beside the video;
/// - at most `timeLimit` seconds (default 4) and at most 400 packets, then it gives up; the decoder uses two threads;
/// - the picture is scaled to `maxDimension` before it is kept (a 4K frame is never held as a 4K image).
///
/// Colors are read the way the app's own previews read them: the file's matrix and range (untagged: BT.709 from 1280 wide or above 576 lines,
/// else BT.601), and HDR (PQ, HLG) tone-mapped to standard range with the same rule as a saved frame.
public enum PosterExtractor {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notALocalFile, notAllowedContainer(String), openFailed, noVideo, tooLarge, timedOut, noPicture

        public var description: String {
            switch self {
            case .notALocalFile: return "Only files on this Mac get a preview."
            case .notAllowedContainer(let name): return "Not a video container Reel previews (\(name))."
            case .openFailed: return "The file could not be read."
            case .noVideo: return "There is no picture in this file."
            case .tooLarge: return "The picture is too large to preview."
            case .timedOut: return "Reading the file took too long."
            case .noPicture: return "No picture could be decoded."
            }
        }
    }

    public struct Poster {
        public let image: CGImage
        /// Where in the video the picture is from, in seconds.
        public let seconds: Double
        /// Pixel size of the video itself (not of `image`).
        public let videoSize: CGSize
        public let packetsRead: Int
        /// How long the whole extraction took, in seconds.
        public let elapsed: Double
        public let container: String
    }

    /// The containers a preview opens: the ones Reel adds to the Finder that the system cannot show itself, plus the common ones AVFoundation shows
    /// poorly. FFmpeg's names for them.
    public static let allowedContainers: Set<String> = [
        "matroska,webm", "avi", "mpegts", "mpeg", "ogg", "flv", "asf", "rm", "mxf", "nut", "ivf", "yuv4mpegpipe", "mov,mp4,m4a,3gp,3g2,mj2", "dv", "mpegvideo",
    ]

    /// Most pixels a picture may have before it is refused (twice 8K).
    public static let maximumPixels = 7680 * 4320 * 2
    public static let packetLimit = 400

    /// Tests force the order of the time limit's timer and the end of the work with these.
    struct Hooks: Sendable {
        var timerFired: @Sendable () -> Void
        var beforeReturn: @Sendable () -> Void
        var flagFreed: @Sendable () -> Void
    }
    nonisolated(unsafe) static var hooks: Hooks?

    public static func isRegularLocalFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var info = stat()
        guard stat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG && info.st_size > 0
    }

    public static func poster(for url: URL, maxDimension: Int = 1024, timeLimit: Double = 4) throws -> Poster {
        let started = Date()
        guard isRegularLocalFile(url) else { throw Failure.notALocalFile }
        let limit = max(0.2, min(timeLimit, 30))
        let dimension = max(16, min(maxDimension, 4096))

        // The interrupt flag FFmpeg polls inside blocking reads; set from a timer so a stalled disk cannot hold the extension.
        let flag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        flag.initialize(to: 0)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + limit)
        timer.setEventHandler { hooks?.timerFired(); flag.pointee = 1 }
        // Freed by the cancel handler, which runs after any handler already under way: cancel() alone does not wait for one.
        timer.setCancelHandler { flag.deallocate(); hooks?.flagFreed() }
        timer.resume()
        defer { timer.cancel() }
        func expired() -> Bool { Date().timeIntervalSince(started) > limit || flag.pointee != 0 }

        guard let allocated = avformat_alloc_context() else { throw Failure.openFailed }
        allocated.pointee.interrupt_callback.callback = reel_interrupt_callback
        allocated.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(flag)
        var options: OpaquePointer?
        av_dict_set(&options, "protocol_whitelist", "file", 0)
        // Refused before it is read: a list renamed as a video would otherwise open what it names before the check below.
        av_dict_set(&options, "format_whitelist", allowedContainers.sorted().joined(separator: ","), 0)
        av_dict_set(&options, "probesize", "5000000", 0)
        av_dict_set(&options, "analyzeduration", "3000000", 0)
        var context: UnsafeMutablePointer<AVFormatContext>? = allocated
        let openResult = avformat_open_input(&context, url.path, nil, &options)
        av_dict_free(&options)
        guard openResult >= 0, let format = context else { throw flag.pointee != 0 ? Failure.timedOut : Failure.openFailed }
        defer { var c: UnsafeMutablePointer<AVFormatContext>? = format; avformat_close_input(&c) }

        let containerName = format.pointee.iformat.map { String(cString: $0.pointee.name) } ?? ""
        guard allowedContainers.contains(containerName) else { throw Failure.notAllowedContainer(containerName) }
        guard avformat_find_stream_info(format, nil) >= 0 else { throw flag.pointee != 0 ? Failure.timedOut : Failure.openFailed }

        var decoderPointer: UnsafePointer<AVCodec>?
        let streamIndex = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, &decoderPointer, 0)
        guard streamIndex >= 0, let decoder = decoderPointer, let stream = format.pointee.streams[Int(streamIndex)] else { throw Failure.noVideo }
        // A cover picture attached to a music file is not a video.
        if stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 { throw Failure.noVideo }
        guard let parameters = stream.pointee.codecpar else { throw Failure.noVideo }
        let width = Int(parameters.pointee.width), height = Int(parameters.pointee.height)
        guard width > 0, height > 0 else { throw Failure.noVideo }
        guard width * height <= maximumPixels else { throw Failure.tooLarge }
        // Dolby Vision profile 5 stores no ordinary Y'CbCr: a picture made from its values would have wrong colors, so there is none.
        guard !isDolbyVisionProfileFive(parameters) else { throw Failure.noPicture }

        var codecOwner: UnsafeMutablePointer<AVCodecContext>? = avcodec_alloc_context3(decoder)
        guard let codec = codecOwner else { throw Failure.openFailed }
        defer { avcodec_free_context(&codecOwner) }
        guard avcodec_parameters_to_context(codec, parameters) >= 0 else { throw Failure.openFailed }
        codec.pointee.thread_count = 2
        codec.pointee.skip_loop_filter = AVDISCARD_ALL
        guard avcodec_open2(codec, decoder, nil) >= 0 else { throw Failure.openFailed }

        // A tenth of the way in (at most a minute): past logos and black openings, and cheap to reach.
        let durationSeconds = format.pointee.duration > 0 ? Double(format.pointee.duration) / Double(AV_TIME_BASE) : 0
        let target = durationSeconds > 0 ? min(durationSeconds * 0.1, 60) : 0
        if target > 0.5 {
            let timestamp = Int64(target * Double(AV_TIME_BASE))
            if av_seek_frame(format, -1, timestamp, AVSEEK_FLAG_BACKWARD) >= 0 { avcodec_flush_buffers(codec) }
        }

        var packetOwner: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        guard let packet = packetOwner else { throw Failure.openFailed }
        defer { av_packet_free(&packetOwner) }
        var frameOwner: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let frame = frameOwner else { throw Failure.openFailed }
        defer { av_frame_free(&frameOwner) }

        var packets = 0
        var got = false
        readLoop: while packets < packetLimit {
            if expired() { throw Failure.timedOut }
            let read = av_read_frame(format, packet)
            if read < 0 { break }
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == streamIndex else { continue }
            packets += 1
            if avcodec_send_packet(codec, packet) < 0 { continue }
            while true {
                let received = avcodec_receive_frame(codec, frame)
                if received == 0 { got = true; break readLoop }
                if received == REEL_AVERROR_EAGAIN || received == REEL_AVERROR_EOF { break }
                break readLoop
            }
        }
        if !got {
            // Decoders that work in several threads hold the last pictures until asked.
            _ = avcodec_send_packet(codec, nil)
            got = avcodec_receive_frame(codec, frame) == 0
        }
        guard got else { throw expired() ? Failure.timedOut : Failure.noPicture }

        let frameSeconds: Double = {
            guard frame.pointee.pts != REEL_AV_NOPTS_VALUE else { return 0 }
            let base = stream.pointee.time_base
            return Double(frame.pointee.pts) * Double(base.num) / Double(base.den)
        }()
        let image = try convert(frame, parameters: parameters, stated: stream.pointee.sample_aspect_ratio, maxDimension: dimension)
        hooks?.beforeReturn()
        return Poster(image: image, seconds: max(0, frameSeconds), videoSize: CGSize(width: width, height: height), packetsRead: packets,
                      elapsed: Date().timeIntervalSince(started), container: containerName)
    }

    private static func isDolbyVisionProfileFive(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        let p = parameters.pointee
        guard let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF),
              sd.pointee.size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size else { return false }
        return UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVDOVIDecoderConfigurationRecord.self).dv_profile == 5
    }

    /// The decoded frame as a picture no larger than `maxDimension` on its longer side, with non-square pixels made square. What the frame
    /// leaves unsaid about its colors comes from the container.
    private static func convert(_ frame: UnsafeMutablePointer<AVFrame>, parameters: UnsafeMutablePointer<AVCodecParameters>, stated: AVRational, maxDimension: Int) throws -> CGImage {
        let sourceWidth = Int(frame.pointee.width), sourceHeight = Int(frame.pointee.height)
        guard sourceWidth > 0, sourceHeight > 0 else { throw Failure.noPicture }
        // The container's own word goes first (VP9 and AV1 pictures have none).
        let aspect = stated.num > 0 && stated.den > 0 && stated.num != stated.den ? stated : parameters.pointee.sample_aspect_ratio
        let squareWidth = aspect.num > 0 && aspect.den > 0 ? Double(sourceWidth) * Double(aspect.num) / Double(aspect.den) : Double(sourceWidth)
        let scale = min(1, Double(maxDimension) / max(squareWidth, Double(sourceHeight)))
        let outWidth = max(2, Int((squareWidth * scale).rounded())), outHeight = max(2, Int((Double(sourceHeight) * scale).rounded()))
        let transfer = frame.pointee.color_trc != AVCOL_TRC_UNSPECIFIED ? frame.pointee.color_trc : parameters.pointee.color_trc
        if transfer == AVCOL_TRC_SMPTE2084 || transfer == AVCOL_TRC_ARIB_STD_B67 {
            return try convertHDR(frame, parameters: parameters, transfer: transfer, width: outWidth, height: outHeight)
        }
        return try convertSDR(frame, parameters: parameters, width: outWidth, height: outHeight)
    }

    /// swscale's code for the frame's Y'CbCr matrix (it assumes BT.601 for everything unless told).
    private static func matrixCode(_ frame: UnsafeMutablePointer<AVFrame>, _ parameters: UnsafeMutablePointer<AVCodecParameters>) -> Int32 {
        let space = frame.pointee.colorspace != AVCOL_SPC_UNSPECIFIED ? frame.pointee.colorspace : parameters.pointee.color_space
        switch space {
        case AVCOL_SPC_BT709: return SWS_CS_ITU709
        case AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M: return SWS_CS_ITU601
        case AVCOL_SPC_SMPTE240M: return SWS_CS_SMPTE240M
        case AVCOL_SPC_FCC: return SWS_CS_FCC
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: return SWS_CS_BT2020
        // The app's rule for untagged pictures (FrameImaging.tagIfUntagged).
        default: return frame.pointee.width >= 1280 || frame.pointee.height > 576 ? SWS_CS_ITU709 : SWS_CS_ITU601
        }
    }

    private static func isFullRange(_ frame: UnsafeMutablePointer<AVFrame>, _ parameters: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        let range = frame.pointee.color_range != AVCOL_RANGE_UNSPECIFIED ? frame.pointee.color_range : parameters.pointee.color_range
        if range == AVCOL_RANGE_JPEG { return true }
        let format = AVPixelFormat(rawValue: frame.pointee.format)
        return [AV_PIX_FMT_YUVJ420P, AV_PIX_FMT_YUVJ422P, AV_PIX_FMT_YUVJ444P, AV_PIX_FMT_YUVJ440P, AV_PIX_FMT_YUVJ411P].contains(format)
    }

    private static func scale(_ frame: UnsafeMutablePointer<AVFrame>, to format: AVPixelFormat, width: Int, height: Int, matrix: Int32,
                              sourceFullRange: Bool, destinationFullRange: Bool,
                              planes: [UnsafeMutablePointer<UInt8>?], strides: [Int32]) throws {
        let sourceHeight = frame.pointee.height
        guard let scaler = sws_getContext(frame.pointee.width, sourceHeight, AVPixelFormat(rawValue: frame.pointee.format),
                                          Int32(width), Int32(height), format, Int32(SWS_BILINEAR.rawValue | SWS_ACCURATE_RND.rawValue), nil, nil, nil)
        else { throw Failure.noPicture }
        defer { sws_freeContext(scaler) }
        let table = sws_getCoefficients(matrix)
        _ = sws_setColorspaceDetails(scaler, table, sourceFullRange ? 1 : 0, table, destinationFullRange ? 1 : 0, 0, 1 << 16, 1 << 16)
        var destination = planes, destinationStride = strides
        let sourceData: [UnsafePointer<UInt8>?] = [UnsafePointer(frame.pointee.data.0), UnsafePointer(frame.pointee.data.1), UnsafePointer(frame.pointee.data.2), UnsafePointer(frame.pointee.data.3)]
        let sourceStride: [Int32] = [frame.pointee.linesize.0, frame.pointee.linesize.1, frame.pointee.linesize.2, frame.pointee.linesize.3]
        let result: Int32 = sourceData.withUnsafeBufferPointer { sd in
            sourceStride.withUnsafeBufferPointer { ss in
                sws_scale(scaler, sd.baseAddress, ss.baseAddress, 0, sourceHeight, &destination, &destinationStride)
            }
        }
        guard result > 0 else { throw Failure.noPicture }
    }

    private static func convertSDR(_ frame: UnsafeMutablePointer<AVFrame>, parameters: UnsafeMutablePointer<AVCodecParameters>,
                                   width: Int, height: Int) throws -> CGImage {
        let stride = width * 4
        var pixels = Data(count: stride * height)
        try pixels.withUnsafeMutableBytes { buffer in
            try scale(frame, to: AV_PIX_FMT_BGRA, width: width, height: height, matrix: matrixCode(frame, parameters),
                      sourceFullRange: isFullRange(frame, parameters), destinationFullRange: true,
                      planes: [buffer.bindMemory(to: UInt8.self).baseAddress, nil, nil, nil], strides: [Int32(stride), 0, 0, 0])
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw Failure.noPicture }
        return image
    }

    private static let toneMapper = CIContext(options: [.cacheIntermediates: false])

    /// The scaled picture stays in its own 10-bit values, tagged as it is, and Core Image maps it down to standard range.
    private static func convertHDR(_ frame: UnsafeMutablePointer<AVFrame>, parameters: UnsafeMutablePointer<AVCodecParameters>,
                                   transfer: AVColorTransferCharacteristic, width: Int, height: Int) throws -> CGImage {
        let w = width + width % 2, h = height + height % 2
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attributes, &made) == kCVReturnSuccess,
              let buffer = made else { throw Failure.noPicture }
        CVPixelBufferLockBaseAddress(buffer, [])
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            try scale(frame, to: AV_PIX_FMT_P010LE, width: w, height: h, matrix: SWS_CS_BT2020,
                      sourceFullRange: isFullRange(frame, parameters), destinationFullRange: false,
                      planes: [CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
                               CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self), nil, nil],
                      strides: [Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)), Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)), 0, 0])
        }
        func tag(_ key: CFString, _ value: CFString) { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) }
        tag(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020)
        tag(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        tag(kCVImageBufferTransferFunctionKey, transfer == AVCOL_TRC_SMPTE2084 ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_2100_HLG)
        let picture = CIImage(cvPixelBuffer: buffer)
        let mapped = picture.applyingFilter("CIToneMapHeadroom", parameters: [
            "inputSourceHeadroom": headroom(frame, parameters), "inputTargetHeadroom": 1.0,
        ])
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let image = toneMapper.createCGImage(mapped, from: picture.extent, format: .RGBA8, colorSpace: srgb) else { throw Failure.noPicture }
        return image
    }

    /// The app's rule for the source range (FrameImaging.headroom): MaxCLL, else the mastering display, else 1000 nits, capped at 4 times SDR white.
    private static func headroom(_ frame: UnsafeMutablePointer<AVFrame>, _ parameters: UnsafeMutablePointer<AVCodecParameters>) -> Double {
        func side(_ frameType: AVFrameSideDataType, _ packetType: AVPacketSideDataType, size: Int) -> UnsafeRawPointer? {
            if let sd = av_frame_get_side_data(frame, frameType), sd.pointee.size >= size { return UnsafeRawPointer(sd.pointee.data) }
            let p = parameters.pointee
            if let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, packetType), sd.pointee.size >= size { return UnsafeRawPointer(sd.pointee.data) }
            return nil
        }
        var peak = 0.0
        if let light = side(AV_FRAME_DATA_CONTENT_LIGHT_LEVEL, AV_PKT_DATA_CONTENT_LIGHT_LEVEL, size: MemoryLayout<AVContentLightMetadata>.size) {
            peak = Double(light.loadUnaligned(as: AVContentLightMetadata.self).MaxCLL)
        } else if let display = side(AV_FRAME_DATA_MASTERING_DISPLAY_METADATA, AV_PKT_DATA_MASTERING_DISPLAY_METADATA, size: MemoryLayout<AVMasteringDisplayMetadata>.size) {
            let m = display.loadUnaligned(as: AVMasteringDisplayMetadata.self)
            if m.has_luminance != 0, m.max_luminance.den != 0 { peak = Double(m.max_luminance.num) / Double(m.max_luminance.den) }
        }
        let nits = peak > 50 ? peak : 1000
        return min(4, max(1.5, nits / 203))
    }
}
