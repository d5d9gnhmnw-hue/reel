import CFFmpeg
import CoreImage
import CoreVideo
import Foundation

/// The GPU stage between the decoder and the hardware encoder, used only when the picture itself has to change: HDR to standard range
/// (Core Image tone mapping), a subtitle drawn into the picture, or the owner's rotation, mirror and crop. Pictures come in as
/// VideoToolbox frames (no copy) or memory frames (one copy into a pixel buffer), and leave as VideoToolbox frames.
final class ColorStage {
    private let spec: VideoEncode
    private let picture: ConvertPicture
    private let burn: BurnInSource?
    private let context: CIContext
    private var pool: CVPixelBufferPool?
    private var framesContext: UnsafeMutablePointer<AVBufferRef>?
    private var uploadBuffer: CVPixelBuffer?
    /// The player's own Video Adjustments stage (Metal), run on the decoded picture before anything turns, crops or scales it, so a converted
    /// file carries exactly what the window shows. Nil when no sliders are set: nothing is created and no frame is touched.
    private let adjustments: PictureAdjustments?
    private let processor: PictureProcessor?
    private(set) var adjustedFrames = 0
    /// Of those, frames that went to the encoder straight from the adjustment stage.
    private(set) var directFrames = 0
    private(set) var unadjustedFrames = 0
    private(set) var adjustmentNote = ""

    convenience init(spec: VideoEncode, request: ConvertRequest, burn: BurnInSource? = nil) {
        self.init(spec: spec, picture: request.picture, adjustments: request.adjustments, burn: burn)
    }

    init(spec: VideoEncode, picture: ConvertPicture, adjustments: PictureAdjustments?, burn: BurnInSource? = nil) {
        self.spec = spec
        self.picture = picture
        self.burn = burn
        let a = adjustments.flatMap { $0.isNeutral ? nil : $0 }
        self.adjustments = a
        self.processor = a == nil ? nil : PictureProcessor()
        self.context = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh])
    }

    deinit {
        var f: UnsafeMutablePointer<AVBufferRef>? = framesContext
        av_buffer_unref(&f)
    }

    /// "Video Adjustments applied to 240 frames on the GPU (0.31 ms a frame)", or the reason frames went through as they were.
    var adjustmentSummary: String {
        guard let adjustments, let processor else { return "" }
        var text = "Video Adjustments (\(adjustments.activeNames)): \(adjustedFrames) frames"
        if adjustedFrames > 0 { text += String(format: ", %.2f ms a frame on the GPU", processor.report.averageGPUMilliseconds) + (directFrames == adjustedFrames ? ", straight to the encoder" : ", then through Core Image") }
        if unadjustedFrames > 0 { text += ", \(unadjustedFrames) frames left as they were (\(adjustmentNote))" }
        return text
    }

    enum StageError: LocalizedError {
        case noBuffer, noContext, renderFailed
        var errorDescription: String? { "The graphics chip could not work on a picture of this video." }
    }

    /// Set from the first picture: ProRes holds 4:2:2, so a source with a chroma sample on every row keeps it through this stage.
    private var keepsChromaRows = false
    private var outputFormat: OSType {
        guard spec.tenBit, !spec.toneMap else { return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
        return keepsChromaRows ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }

    /// Core Image was handed a `DeepPicture` copy: its caches are told to let go after each frame.
    private var gavePooledCopy = false

    /// A new frame (the caller frees it) holding the changed picture. `frame` is untouched.
    func process(_ frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational, timestampSeconds: Double) throws -> UnsafeMutablePointer<AVFrame> {
        let result = try autoreleasepool { try render(frame, timeBase: timeBase, timestampSeconds: timestampSeconds) }
        // Core Image keeps the surfaces it has read until it is told to let go; with the adjustment stage in front they are the stage's pooled
        // buffers, so the pool would run dry after a dozen frames. Everything that held one is out of scope by now.
        if processor != nil || gavePooledCopy { context.clearCaches() }
        return result
    }

    private func render(_ frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational, timestampSeconds: Double) throws -> UnsafeMutablePointer<AVFrame> {
        var input = DeepPicture.readable(try inputBuffer(from: frame))
        ColorTags.tag(input, from: frame)
        Self.tagUntagged(input)
        // The three the values are written with, before anything else gets the picture.
        let inputTags = ColorTags.values(of: input)
        if pool == nil, framesContext == nil {
            keepsChromaRows = spec.encoder == "prores_videotoolbox" && PictureFormat(pixelFormat: CVPixelBufferGetPixelFormatType(input))?.chromaStepY == 1
        }
        if let adjustments, let processor {
            if let adjusted = processor.process(input, adjustments) {
                input = adjusted
                adjustedFrames += 1
                // Nothing else to do to the picture: the stage's own output goes to the encoder as it is, in its own Y'CbCr values (no trip through
                // RGB, so nothing is clipped or rounded twice, and the file is exactly what the window draws).
                if picture.isNeutral, burn == nil, !spec.toneMap, CVPixelBufferGetWidth(adjusted) == spec.width, CVPixelBufferGetHeight(adjusted) == spec.height,
                   CVPixelBufferGetPixelFormatType(adjusted) == outputFormat {
                    directFrames += 1
                    return try wrap(adjusted, like: frame, converted: false)
                }
            } else {
                unadjustedFrames += 1
                adjustmentNote = processor.report.lastNote
            }
        }
        // The adjustment stage above keeps 16 bits; Core Image is given 10, which it reads exactly.
        let readable = DeepPicture.forCoreImage(input)
        if readable !== input { gavePooledCopy = true }
        input = readable
        // Colors are managed (decoded to linear light and encoded again) only where the work needs light itself: tone mapping, or a subtitle drawn on
        // an HDR picture (so its white is SDR white). Everything else (turn, crop, scale, adjustments, a subtitle on an SDR picture) works on the
        // encoded values as they are: the round trip through a color space is not an identity (it brightened SDR pictures by about 5 %).
        // A picture that says it is standard range is left alone, whatever the container says: tone mapping would only dim it.
        let toneMap = spec.toneMap && Self.isHDR(frame)
        let managed = toneMap || (burn != nil && Self.isHDR(frame))
        var image = CIImage(cvPixelBuffer: input, options: managed ? headroomOptions(for: frame) : [.colorSpace: NSNull()])
        let extent = image.extent

        // Crop (fractions of the picture, from the top left).
        if !PictureGeometry.isWhole(picture.crop) {
            // The kept pixels (shared with the plan's sizes), from the top left; Core Image counts rows from the bottom.
            let kept = PictureGeometry.cropPixels(width: Int(extent.width), height: Int(extent.height), crop: picture.crop)
            let rect = CGRect(x: extent.minX + kept.minX, y: extent.minY + extent.height - kept.maxY, width: kept.width, height: kept.height)
            image = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        }
        // Mirror, then turn clockwise by whole quarter turns.
        if picture.flipHorizontal { image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -image.extent.width, y: 0)) }
        if picture.flipVertical { image = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -image.extent.height)) }
        let quarter = ((picture.rotationDegrees / 90) % 4 + 4) % 4
        for _ in 0..<quarter {
            // Clockwise in a y-up space: (x, y) → (y, -x).
            image = image.transformed(by: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0))
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        // Resize to the plan's size.
        let target = CGSize(width: spec.width, height: spec.height)
        if abs(image.extent.width - target.width) > 0.5 || abs(image.extent.height - target.height) > 0.5 {
            let scale = CGAffineTransform(scaleX: target.width / image.extent.width, y: target.height / image.extent.height)
            if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
                let k = min(target.width / image.extent.width, target.height / image.extent.height)
                lanczos.setValue(image, forKey: kCIInputImageKey)
                lanczos.setValue(k, forKey: kCIInputScaleKey)
                lanczos.setValue(max(1, (target.width / image.extent.width) / max(k, 0.0001)), forKey: kCIInputAspectRatioKey)
                image = lanczos.outputImage ?? image.transformed(by: scale)
            } else {
                image = image.transformed(by: scale)
            }
            image = image.cropped(to: CGRect(origin: .zero, size: target))
        }
        // HDR to standard range.
        if toneMap {
            let filter = CIFilter(name: "CIToneMapHeadroom")
            filter?.setValue(image, forKey: kCIInputImageKey)
            filter?.setValue(Self.sourceHeadroom(frame), forKey: "inputSourceHeadroom")
            filter?.setValue(1.0, forKey: "inputTargetHeadroom")
            if let mapped = filter?.outputImage { image = mapped }
        }
        if let burn, let overlay = burn.overlay(at: timestampSeconds, size: target) {
            image = overlay.composited(over: image)
        }

        let output = try outputBuffer()
        // The tags go on first: Core Image reads the Y'CbCr matrix and the transfer function from the buffer it writes into.
        if managed {
            Self.attach(to: output, toneMap: toneMap, frame: frame)
        } else {
            // The values go through as they are, so the labels do too.
            ColorTags.set(inputTags, on: output)
        }
        // One render, waited for: the encoder reads the buffer as soon as this returns.
        let destination = CIRenderDestination(pixelBuffer: output)
        destination.isFlipped = true
        if managed {
            // The space the tags on the output describe, the one Core Image reads the input with: the round trip is then the identity.
            destination.colorSpace = CVImageBufferCreateColorSpaceFromAttachments(CVBufferCopyAttachments(output, .shouldPropagate)!)?.takeRetainedValue() ?? Self.outputColorSpace(frame)
        } else {
            destination.colorSpace = nil
        }
        do {
            let task = try context.startTask(toRender: image, from: CGRect(origin: .zero, size: target), to: destination, at: .zero)
            try task.waitUntilCompleted()
        } catch {
            NSLog("%@", "Reel: Core Image could not render a picture for the new file: \(error)")
            throw StageError.renderFailed
        }
        return try wrap(output, like: frame, converted: managed)
    }

    // MARK: Colors

    private func headroomOptions(for frame: UnsafeMutablePointer<AVFrame>) -> [CIImageOption: Any] { [:] }

    /// Peak brightness of the source relative to standard-range white, from the file's light level or mastering display; the same rule as a
    /// saved frame (`FrameImaging.headroom`), limited to 1000 nits.
    static func sourceHeadroom(_ frame: UnsafeMutablePointer<AVFrame>) -> Double {
        var peak = 0.0
        if let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL), sd.pointee.size >= MemoryLayout<AVContentLightMetadata>.size {
            peak = Double(sd.pointee.data.withMemoryRebound(to: AVContentLightMetadata.self, capacity: 1) { $0.pointee }.MaxCLL)
        } else if let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA), sd.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            let m = sd.pointee.data.withMemoryRebound(to: AVMasteringDisplayMetadata.self, capacity: 1) { $0.pointee }
            if m.has_luminance != 0, m.max_luminance.den != 0 { peak = Double(m.max_luminance.num) / Double(m.max_luminance.den) }
        }
        return FrameImaging.headroom(peakNits: peak, limit: FrameImaging.videoLimit)
    }

    /// A picture that names no color matrix is read the way the player reads it: BT.2020 for HDR, else BT.709 from 720 lines up, BT.601 below. Without this Core Image
    /// decides on its own and the file's colors differ from the window's (a saturated red came out 17 codes lower).
    static func tagUntagged(_ buffer: CVPixelBuffer) {
        guard CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) == nil else { return }
        if let curve = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String,
           curve == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String || curve == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            if CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) == nil {
                CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            }
            return
        }
        let hd = CVPixelBufferGetHeight(buffer) >= 720 || CVPixelBufferGetWidth(buffer) >= 1280
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        if CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) == nil {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, hd ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_SMPTE_C, .shouldPropagate)
        }
        if CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) == nil {
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        }
    }

    static func isHDR(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        frame.pointee.color_trc == AVCOL_TRC_SMPTE2084 || frame.pointee.color_trc == AVCOL_TRC_ARIB_STD_B67
    }

    static func outputColorSpace(_ frame: UnsafeMutablePointer<AVFrame>) -> CGColorSpace {
        switch frame.pointee.color_trc {
        case AVCOL_TRC_SMPTE2084: return CGColorSpace(name: CGColorSpace.itur_2100_PQ) ?? CGColorSpaceCreateDeviceRGB()
        case AVCOL_TRC_ARIB_STD_B67: return CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpaceCreateDeviceRGB()
        default: return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        }
    }

    static func attach(to buffer: CVPixelBuffer, toneMap: Bool, frame: UnsafeMutablePointer<AVFrame>) {
        func set(_ key: CFString, _ value: CFString) { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) }
        if toneMap {
            set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2)
            set(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)
            set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            return
        }
        switch frame.pointee.color_trc {
        case AVCOL_TRC_SMPTE2084:
            set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020)
            set(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
            set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        case AVCOL_TRC_ARIB_STD_B67:
            set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020)
            set(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
            set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        default:
            set(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2)
            set(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)
            set(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
    }

    // MARK: Buffers

    private func inputBuffer(from frame: UnsafeMutablePointer<AVFrame>) throws -> CVPixelBuffer {
        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue, let raw = frame.pointee.data.3 {
            return Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeUnretainedValue()
        }
        // A picture in memory (p210le, p010le or nv12): copy it into a pixel buffer the GPU can read.
        let tenBit = frame.pointee.format == AV_PIX_FMT_P010LE.rawValue
        // The buffer's type says which range its codes have: a full-range picture labeled video range loses both ends.
        let full = ColorTags.isFullRange(frame)
        let format = frame.pointee.format == AV_PIX_FMT_P210LE.rawValue ? (full ? kCVPixelFormatType_422YpCbCr10BiPlanarFullRange : kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
            : tenBit ? (full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            : (full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        var buffer = uploadBuffer
        if buffer == nil || CVPixelBufferGetWidth(buffer!) != Int(frame.pointee.width) || CVPixelBufferGetHeight(buffer!) != Int(frame.pointee.height)
            || CVPixelBufferGetPixelFormatType(buffer!) != format {
            var made: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
            guard CVPixelBufferCreate(kCFAllocatorDefault, Int(frame.pointee.width), Int(frame.pointee.height), format, attrs as CFDictionary, &made) == kCVReturnSuccess, let made else {
                throw StageError.noBuffer
            }
            uploadBuffer = made
            buffer = made
        }
        guard let buffer else { throw StageError.noBuffer }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<2 {
            guard let dst = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { throw StageError.noBuffer }
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
            let srcPointer = plane == 0 ? frame.pointee.data.0 : frame.pointee.data.1
            let srcStride = Int(plane == 0 ? frame.pointee.linesize.0 : frame.pointee.linesize.1)
            guard let srcPointer else { throw StageError.noBuffer }
            let bytes = min(dstStride, srcStride)
            for row in 0..<rows { memcpy(dst + row * dstStride, srcPointer + row * srcStride, bytes) }
        }
        // A recycled buffer keeps its last picture's tags; an HDR picture that names no matrix has BT.2020's.
        ColorTags.set([nil, nil, nil], on: buffer)
        if Self.isHDR(frame) { Self.attach(to: buffer, toneMap: false, frame: frame) }
        ColorTags.tag(buffer, from: frame)
        return buffer
    }

    private func outputBuffer() throws -> CVPixelBuffer {
        if pool == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: outputFormat,
                kCVPixelBufferWidthKey: spec.width,
                kCVPixelBufferHeightKey: spec.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var made: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &made) == kCVReturnSuccess else { throw StageError.noBuffer }
            pool = made
        }
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess, let buffer else { throw StageError.noBuffer }
        return buffer
    }

    /// An AVFrame that carries `buffer` as a VideoToolbox frame.
    private func wrap(_ buffer: CVPixelBuffer, like source: UnsafeMutablePointer<AVFrame>, converted: Bool) throws -> UnsafeMutablePointer<AVFrame> {
        if framesContext == nil {
            var device: UnsafeMutablePointer<AVBufferRef>?
            guard av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0, let device else { throw StageError.noContext }
            defer { var d: UnsafeMutablePointer<AVBufferRef>? = device; av_buffer_unref(&d) }
            guard let frames = av_hwframe_ctx_alloc(device) else { throw StageError.noContext }
            frames.pointee.data.withMemoryRebound(to: AVHWFramesContext.self, capacity: 1) { c in
                c.pointee.format = AV_PIX_FMT_VIDEOTOOLBOX
                c.pointee.sw_format = spec.tenBit && !spec.toneMap ? (keepsChromaRows ? AV_PIX_FMT_P210LE : AV_PIX_FMT_P010LE) : AV_PIX_FMT_NV12
                c.pointee.width = Int32(spec.width)
                c.pointee.height = Int32(spec.height)
            }
            var f: UnsafeMutablePointer<AVBufferRef>? = frames
            guard av_hwframe_ctx_init(frames) >= 0 else { av_buffer_unref(&f); throw StageError.noContext }
            framesContext = frames
        }
        guard let out = av_frame_alloc() else { throw StageError.noContext }
        out.pointee.format = AV_PIX_FMT_VIDEOTOOLBOX.rawValue
        out.pointee.width = Int32(spec.width)
        out.pointee.height = Int32(spec.height)
        out.pointee.hw_frames_ctx = av_buffer_ref(framesContext)
        let retained = Unmanaged.passRetained(buffer).toOpaque()
        out.pointee.data.3 = retained.assumingMemoryBound(to: UInt8.self)
        out.pointee.buf.0 = av_buffer_create(retained.assumingMemoryBound(to: UInt8.self), 1, { _, data in
            if let data { Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(data)).release() }
        }, nil, 0)
        out.pointee.pts = source.pointee.pts
        out.pointee.pkt_dts = source.pointee.pkt_dts
        out.pointee.duration = source.pointee.duration
        out.pointee.sample_aspect_ratio = AVRational(num: 1, den: 1)
        ColorTags.label(out, from: buffer, keeping: converted ? nil : source)
        out.pointee.color_range = AVCOL_RANGE_MPEG
        return out
    }
}

/// Several subtitle tracks drawn into the same picture (the chosen one and the second one), in order.
final class CompositeBurn: BurnInSource {
    private let parts: [BurnInSource]
    init(_ parts: [BurnInSource]) { self.parts = parts }
    func overlay(at seconds: Double, size: CGSize) -> CIImage? {
        var result: CIImage?
        for part in parts {
            guard let layer = part.overlay(at: seconds, size: size) else { continue }
            result = result.map { layer.composited(over: $0) } ?? layer
        }
        return result
    }
}

/// A subtitle drawn into the picture: gives the overlay (a transparent image the size of the output) for a moment of the video.
protocol BurnInSource: AnyObject {
    func overlay(at seconds: Double, size: CGSize) -> CIImage?
}
