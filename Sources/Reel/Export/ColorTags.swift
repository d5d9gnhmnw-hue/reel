import CFFmpeg
import CoreVideo

/// What a decoded picture says about its colors, for everything Reel writes: the values, the labels on the pixel buffer and the labels in the
/// file must be the same three (four with the range).
enum ColorTags {
    /// Fields the picture leaves open are filled from what the container says (the player does the same: `applyContainerColor`). HEVC that names
    /// no colors in the video itself can still be HDR by its Matroska color elements.
    static func fill(_ frame: UnsafeMutablePointer<AVFrame>, from par: UnsafeMutablePointer<AVCodecParameters>) {
        if frame.pointee.color_trc == AVCOL_TRC_UNSPECIFIED { frame.pointee.color_trc = par.pointee.color_trc }
        if frame.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { frame.pointee.color_primaries = par.pointee.color_primaries }
        if frame.pointee.colorspace == AVCOL_SPC_UNSPECIFIED { frame.pointee.colorspace = par.pointee.color_space }
        if frame.pointee.color_range == AVCOL_RANGE_UNSPECIFIED { frame.pointee.color_range = par.pointee.color_range }
    }

    /// Whether the picture's codes run over the whole scale (black 0, white 255) and not 16 to 235.
    static func isFullRange(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        if frame.pointee.color_range == AVCOL_RANGE_JPEG { return true }
        switch AVPixelFormat(rawValue: frame.pointee.format) {
        case AV_PIX_FMT_YUVJ420P, AV_PIX_FMT_YUVJ422P, AV_PIX_FMT_YUVJ444P, AV_PIX_FMT_YUVJ440P, AV_PIX_FMT_YUVJ411P: return true
        default: return false
        }
    }

    /// Gives the encoder the colors the player reads an unnamed picture with: BT.2020 for HDR, else BT.709 from 1280 wide or 720 lines, BT.601 below.
    /// Named ones stay.
    static func nameBySize(_ encoder: UnsafeMutablePointer<AVCodecContext>, width: Int32, height: Int32) {
        guard encoder.pointee.colorspace == AVCOL_SPC_UNSPECIFIED else { return }
        if isHDR(encoder.pointee.color_trc) {
            encoder.pointee.colorspace = AVCOL_SPC_BT2020_NCL
            if encoder.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { encoder.pointee.color_primaries = AVCOL_PRI_BT2020 }
            return
        }
        let hd = height >= 720 || width >= 1280
        encoder.pointee.colorspace = hd ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M
        if encoder.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { encoder.pointee.color_primaries = hd ? AVCOL_PRI_BT709 : AVCOL_PRI_SMPTE170M }
        if encoder.pointee.color_trc == AVCOL_TRC_UNSPECIFIED { encoder.pointee.color_trc = AVCOL_TRC_BT709 }
    }

    /// RGB pictures, palettes included (their entries are RGB): no matrix of their own, so turning one into Y'CbCr has to choose one.
    static func isRGB(_ format: Int32) -> Bool {
        guard let d = av_pix_fmt_desc_get(AVPixelFormat(rawValue: format)) else { return false }
        return d.pointee.flags & UInt64(AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL) != 0
    }

    /// The matrix an RGB picture is turned into Y'CbCr with, by the player's own rule (`SoftwarePictureConverter.matrixCode`): a named one,
    /// else BT.709 from 1280 wide or 720 lines and BT.601 below.
    static func matrix(forRGB frame: AVFrame) -> (space: AVColorSpace, swsCode: Int32, filterName: String) {
        switch SoftwarePictureConverter.matrixCode(for: frame).swsCode {
        case 9: return (AVCOL_SPC_BT2020_NCL, 9, "bt2020nc")
        case 1: return (AVCOL_SPC_BT709, 1, "bt709")
        case 7: return (AVCOL_SPC_SMPTE240M, 7, "smpte240m")
        default: return (AVCOL_SPC_SMPTE170M, 5, "smpte170m")
        }
    }

    static func isHDR(_ transfer: AVColorTransferCharacteristic) -> Bool { transfer == AVCOL_TRC_SMPTE2084 || transfer == AVCOL_TRC_ARIB_STD_B67 }

    /// Writes what the frame names onto the buffer. What it leaves open stays as it was.
    static func tag(_ buffer: CVPixelBuffer, from frame: UnsafeMutablePointer<AVFrame>) {
        let f = frame.pointee
        // Codes 4 and 5 (Motion JPEG, European SD) are BT.601 like 6, but CoreVideo gives them a name Core Image does not know, and it then guesses.
        let matrix = f.colorspace == AVCOL_SPC_BT470BG || f.colorspace == AVCOL_SPC_FCC ? AVCOL_SPC_SMPTE170M : f.colorspace
        if matrix != AVCOL_SPC_UNSPECIFIED, let v = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(matrix.rawValue))?.takeUnretainedValue() {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, v, .shouldPropagate)
        }
        if f.color_primaries != AVCOL_PRI_UNSPECIFIED, let v = CVColorPrimariesGetStringForIntegerCodePoint(Int32(f.color_primaries.rawValue))?.takeUnretainedValue() {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, v, .shouldPropagate)
        }
        if f.color_trc != AVCOL_TRC_UNSPECIFIED, let v = CVTransferFunctionGetStringForIntegerCodePoint(Int32(f.color_trc.rawValue))?.takeUnretainedValue() {
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, v, .shouldPropagate)
        }
    }

    static let keys: [CFString] = [kCVImageBufferYCbCrMatrixKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey]

    static func values(of buffer: CVPixelBuffer) -> [CFString?] {
        keys.map { key in CVBufferCopyAttachment(buffer, key, nil).map { $0 as! CFString } }
    }

    /// Gives `buffer` exactly these three (a recycled buffer keeps what it had last).
    static func set(_ values: [CFString?], on buffer: CVPixelBuffer) {
        for (key, value) in zip(keys, values) {
            if let value { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) } else { CVBufferRemoveAttachment(buffer, key) }
        }
    }

    /// Labels `frame` from the buffer it carries. With `keeping`, a field that picture names stays as it is (its values were not converted).
    static func label(_ frame: UnsafeMutablePointer<AVFrame>, from buffer: CVPixelBuffer, keeping source: UnsafeMutablePointer<AVFrame>?) {
        let v = values(of: buffer)
        var matrix = v[0].map { AVColorSpace(rawValue: UInt32(CVYCbCrMatrixGetIntegerCodePointForString($0))) } ?? AVCOL_SPC_UNSPECIFIED
        var primaries = v[1].map { AVColorPrimaries(rawValue: UInt32(CVColorPrimariesGetIntegerCodePointForString($0))) } ?? AVCOL_PRI_UNSPECIFIED
        var transfer = v[2].map { AVColorTransferCharacteristic(rawValue: UInt32(CVTransferFunctionGetIntegerCodePointForString($0))) } ?? AVCOL_TRC_UNSPECIFIED
        if let source = source?.pointee {
            if source.colorspace != AVCOL_SPC_UNSPECIFIED { matrix = source.colorspace }
            if source.color_primaries != AVCOL_PRI_UNSPECIFIED { primaries = source.color_primaries }
            if source.color_trc != AVCOL_TRC_UNSPECIFIED { transfer = source.color_trc }
        }
        frame.pointee.colorspace = matrix
        frame.pointee.color_primaries = primaries
        frame.pointee.color_trc = transfer
    }
}

/// swscale with the range of each side given before it is set up: told afterwards (`sws_setColorspaceDetails`), a same-size conversion
/// between two video formats keeps the straight copy it chose and leaves the values as they were.
final class RangeScaler {
    private var context: UnsafeMutablePointer<SwsContext>?
    private var key: [Int32] = []

    deinit { sws_freeContext(context) }

    /// Fills `target` (which has its size, format and buffers) from `source`, several rows at a time: one thread takes 5 to 12 ms for the range of a 4K
    /// picture, too long for 60 pictures a second. The matrix stays as it is: only the size, the pixel format and the range change. An RGB source
    /// has none: one is chosen (`ColorTags.matrix(forRGB:)`) and `target` is labeled with it.
    func scale(_ source: UnsafeMutablePointer<AVFrame>, full: Bool, to target: UnsafeMutablePointer<AVFrame>, toFull: Bool) -> Bool {
        let chosen = ColorTags.isRGB(source.pointee.format) && !ColorTags.isRGB(target.pointee.format) ? ColorTags.matrix(forRGB: source.pointee) : nil
        guard let context = context(width: source.pointee.width, height: source.pointee.height, format: AVPixelFormat(rawValue: source.pointee.format), full: full,
                                    toWidth: target.pointee.width, toHeight: target.pointee.height, toFormat: AVPixelFormat(rawValue: target.pointee.format), toFull: toFull,
                                    matrix: chosen?.swsCode ?? 0)
        else { return false }
        if let chosen { target.pointee.colorspace = chosen.space }
        return sws_scale_frame(context, target, source) >= 0
    }

    private func context(width: Int32, height: Int32, format: AVPixelFormat, full: Bool, toWidth: Int32, toHeight: Int32, toFormat: AVPixelFormat, toFull: Bool,
                         matrix: Int32) -> UnsafeMutablePointer<SwsContext>? {
        let wanted: [Int32] = [width, height, format.rawValue, full ? 1 : 0, toWidth, toHeight, toFormat.rawValue, toFull ? 1 : 0, matrix]
        if wanted == key, context != nil { return context }
        sws_freeContext(context)
        context = sws_alloc_context()
        guard let context else { return nil }
        let options: [(String, Int32)] = [("srcw", width), ("srch", height), ("src_format", format.rawValue), ("src_range", full ? 1 : 0),
                                          ("dstw", toWidth), ("dsth", toHeight), ("dst_format", toFormat.rawValue), ("dst_range", toFull ? 1 : 0),
                                          ("sws_flags", Int32(SWS_BILINEAR.rawValue)), ("threads", 4)]
        for (name, value) in options { av_opt_set_int(UnsafeMutableRawPointer(context), name, Int64(value), 0) }
        guard sws_init_context(context, nil, nil) >= 0 else {
            sws_freeContext(context)
            self.context = nil
            return nil
        }
        // RGB into Y'CbCr: the matrix asked for, instead of swscale's own BT.601 for every size.
        if matrix != 0 {
            let table = sws_getCoefficients(matrix)
            sws_setColorspaceDetails(context, table, 1, table, toFull ? 1 : 0, 0, 1 << 16, 1 << 16)
        }
        key = wanted
        return context
    }
}
