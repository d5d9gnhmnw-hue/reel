import CFFmpeg
import CoreImage
import CoreVideo
import Foundation

/// The picture work in front of an output's own filters or encoder (the GIF, Stream to Network): the player's Video Adjustments (the same Metal
/// stage), then crop, mirror and turn, then the subtitle drawn in, all on the GPU through the stage Convert uses. Does nothing (and costs nothing)
/// when the owner changed nothing about the picture.
final class OutputPictureStage {
    /// The longest side a GIF picture may have.
    static let largestSide = 16384

    /// What the window changed: the shape and color of the picture, and the subtitles to draw in.
    struct Look: Equatable {
        var picture = ConvertPicture.neutral
        var adjustments: PictureAdjustments?
        var hasAdjustments: Bool { adjustments.map { !$0.isNeutral } ?? false }
        var isNeutral: Bool { picture.isNeutral && !hasAdjustments }
    }

    private let look: Look
    /// The picture's own size at the output (nil: the GIF's chosen width) and whether the output is 10 bit.
    private let fixedSize: (Int, Int)?
    private let tenBit: Bool
    private let gifWidth: Int
    private let burn: BurnInSource?
    /// HDR is brought down to standard range.
    private let toneMap: Bool
    private var stage: ColorStage?
    private var scratch: UnsafeMutablePointer<AVFrame>?
    private let scaler = RangeScaler()
    private(set) var width = 0, height = 0

    /// True when something has to be done to the picture before the GIF filters see it.
    init(look: Look, burn: BurnInSource?, gifWidth: Int = 0, fixedSize: (Int, Int)? = nil, tenBit: Bool = false, toneMap: Bool = false) {
        self.toneMap = toneMap
        self.look = look
        self.burn = burn
        self.gifWidth = gifWidth
        self.fixedSize = fixedSize
        self.tenBit = tenBit
    }

    convenience init(options: GifExporter.Options, burn: BurnInSource?) {
        self.init(look: Look(picture: options.picture, adjustments: options.adjustments), burn: burn, gifWidth: options.width)
    }

    deinit {
        var s: UnsafeMutablePointer<AVFrame>? = scratch
        av_frame_free(&s)
    }

    var adjustmentSummary: String { stage?.adjustmentSummary ?? "" }
    var isActive: Bool { !look.isNeutral || burn != nil || toneMap }

    /// The shown size of a `w` by `h` source after the crop and the turn (even numbers: the encoders want them). `sampleAspect` is the stored pixel
    /// shape (anamorphic video): the new picture has square pixels.
    static func shownSize(sourceWidth w: Int, sourceHeight h: Int, sampleAspect: Double = 1, picture: ConvertPicture) -> (Int, Int) {
        let s = PictureGeometry.evenSize(width: w, height: h, sampleAspect: sampleAspect, picture: picture, floor: PictureGeometry.minimumEncodedSide)
        return (s.width, s.height)
    }

    /// The size of the GIF for a source of `w` by `h`: the cropped, turned picture at the chosen width, even height.
    static func outputSize(sourceWidth w: Int, sourceHeight h: Int, sampleAspect: Double = 1, picture: ConvertPicture, width: Int) -> (Int, Int) {
        let s = PictureGeometry.shownSize(width: w, height: h, sampleAspect: sampleAspect, picture: picture)
        let height = max(2, Int((Double(width) * s.height / max(1, s.width)).rounded()) & ~1)
        // A thin crop at the chosen width would ask for a picture millions of pixels tall: the long side stays inside what the filters and encoders take.
        guard height > largestSide else { return (width, height) }
        return (max(2, Int((Double(largestSide) * s.width / max(1, s.height)).rounded()) & ~1), largestSide)
    }

    /// Hands `use` the picture the GIF filters should see: `frame` itself when nothing changes, else a new frame that is freed afterwards.
    /// `fileSeconds` is the picture's time in the file (what the subtitle track's own times are measured on).
    func run(_ frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational, fileSeconds: Double, _ use: (UnsafeMutablePointer<AVFrame>) throws -> Void) throws {
        guard isActive else { try use(frame); return }
        if stage == nil {
            let sar = Self.sampleAspect(of: frame)
            let (w, h) = fixedSize ?? Self.outputSize(sourceWidth: Int(frame.pointee.width), sourceHeight: Int(frame.pointee.height), sampleAspect: sar, picture: look.picture, width: gifWidth)
            width = w; height = h
            let spec = VideoEncode(encoder: tenBit ? "hevc_videotoolbox" : "gif", tenBit: tenBit, toneMap: toneMap, width: w, height: h, usesCoreImage: true)
            stage = ColorStage(spec: spec, picture: look.picture, adjustments: look.adjustments, burn: burn)
        }
        guard let stage else { try use(frame); return }
        let input = try normalized(frame)
        let made = try stage.process(input, timeBase: timeBase, timestampSeconds: fileSeconds)
        var owned: UnsafeMutablePointer<AVFrame>? = made
        defer { av_frame_free(&owned) }
        let out = made
        out.pointee.pts = frame.pointee.pts
        out.pointee.sample_aspect_ratio = AVRational(num: 1, den: 1)   // the stage's size already has square pixels
        try use(out)
    }

    /// The pixel shape a frame carries (1 when it says nothing).
    static func sampleAspect(of frame: UnsafeMutablePointer<AVFrame>) -> Double {
        let r = frame.pointee.sample_aspect_ratio
        return r.num > 0 && r.den > 0 ? Double(r.num) / Double(r.den) : 1
    }

    /// The stage reads VideoToolbox frames and nv12/p010 frames; anything else (a software decoder's yuv420p, say) goes through one conversion.
    private func normalized(_ frame: UnsafeMutablePointer<AVFrame>) throws -> UnsafeMutablePointer<AVFrame> {
        let f = frame.pointee.format
        if f == AV_PIX_FMT_VIDEOTOOLBOX.rawValue || f == AV_PIX_FMT_NV12.rawValue || f == AV_PIX_FMT_P010LE.rawValue { return frame }
        // A deep HDR picture is tone mapped from all its bits, not from 8.
        let deep = toneMap && (av_pix_fmt_desc_get(AVPixelFormat(rawValue: f)).map { $0.pointee.comp.0.depth > 8 } ?? false)
        let target = tenBit || deep ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12
        // swscale keeps the range the picture has (the labels and the pixel buffer's type are made from it).
        let full = ColorTags.isFullRange(frame)
        let w = frame.pointee.width, h = frame.pointee.height
        if scratch == nil || scratch!.pointee.width != w || scratch!.pointee.height != h || scratch!.pointee.format != target.rawValue {
            var old: UnsafeMutablePointer<AVFrame>? = scratch
            av_frame_free(&old)
            scratch = nil
            guard let made = av_frame_alloc() else { throw ConvertError.failed("Out of memory.") }
            made.pointee.format = target.rawValue
            made.pointee.width = w; made.pointee.height = h
            guard av_frame_get_buffer(made, 0) >= 0 else { var m: UnsafeMutablePointer<AVFrame>? = made; av_frame_free(&m); throw ConvertError.failed("Out of memory.") }
            scratch = made
        }
        guard let scratch else { throw ConvertError.failed("Out of memory.") }
        guard av_frame_make_writable(scratch) >= 0 else { throw ConvertError.failed("Out of memory.") }
        guard scaler.scale(frame, full: full, to: scratch, toFull: full) else { throw ConvertError.failed("Reel cannot convert this picture format.") }
        scratch.pointee.pts = frame.pointee.pts
        // Tone mapping starts from the film's own peak brightness.
        for type in [AV_FRAME_DATA_CONTENT_LIGHT_LEVEL, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA] where toneMap {
            av_frame_remove_side_data(scratch, type)
            guard let data = av_frame_get_side_data(frame, type), let copy = av_frame_new_side_data(scratch, type, data.pointee.size) else { continue }
            memcpy(copy.pointee.data, data.pointee.data, data.pointee.size)
        }
        scratch.pointee.color_range = full ? AVCOL_RANGE_JPEG : frame.pointee.color_range
        scratch.pointee.color_trc = frame.pointee.color_trc
        scratch.pointee.color_primaries = frame.pointee.color_primaries
        // An RGB picture has just been given its matrix by the scaler; what it leaves open goes with that matrix.
        if !ColorTags.isRGB(frame.pointee.format) {
            scratch.pointee.colorspace = frame.pointee.colorspace
        } else {
            let sd = scratch.pointee.colorspace == AVCOL_SPC_SMPTE170M
            if scratch.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { scratch.pointee.color_primaries = sd ? AVCOL_PRI_SMPTE170M : AVCOL_PRI_BT709 }
            if scratch.pointee.color_trc == AVCOL_TRC_UNSPECIFIED { scratch.pointee.color_trc = AVCOL_TRC_BT709 }
        }
        return scratch
    }
}
