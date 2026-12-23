import CoreVideo
import Foundation

/// The pixel layouts the picture stage works on: the two-plane formats VideoToolbox and the software path produce, 4:2:0, 4:2:2 and 4:4:4, 8, 10
/// and 16 bit, video and full range (16 bit has video range only). Anything else is passed on untouched (and the statistics say so).
struct PictureFormat: Equatable {
    let pixelFormat: OSType
    let bitDepth: Int
    let fullRange: Bool
    /// How many luma samples share one chroma sample, across and down.
    let chromaStepX: Int
    let chromaStepY: Int

    init?(pixelFormat: OSType) {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: self.init(pixelFormat, 8, false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: self.init(pixelFormat, 8, true)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: self.init(pixelFormat, 10, false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: self.init(pixelFormat, 10, true)
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange: self.init(pixelFormat, 8, false, 2, 1)
        case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange: self.init(pixelFormat, 8, true, 2, 1)
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange: self.init(pixelFormat, 8, false, 1, 1)
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange: self.init(pixelFormat, 8, true, 1, 1)
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: self.init(pixelFormat, 10, false, 2, 1)
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange: self.init(pixelFormat, 10, true, 2, 1)
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange: self.init(pixelFormat, 10, false, 1, 1)
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: self.init(pixelFormat, 10, true, 1, 1)
        case kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange: self.init(pixelFormat, 16, false, 2, 1)
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange: self.init(pixelFormat, 16, false, 1, 1)
        default: return nil
        }
    }

    private init(_ f: OSType, _ d: Int, _ full: Bool, _ x: Int = 2, _ y: Int = 2) { pixelFormat = f; bitDepth = d; fullRange = full; chromaStepX = x; chromaStepY = y }

    var maxCode: Double { Double((1 << bitDepth) - 1) }
    /// A texture value (0...1) times this is the code value (ten-bit codes sit in the top bits of 16).
    var textureScale: Double { bitDepth == 8 ? 255 : (bitDepth == 16 ? 65535 : 65535.0 / 64.0) }
    private var shift: Double { Double(1 << (bitDepth - 8)) }
    var lumaBlack: Double { fullRange ? 0 : 16 * shift }
    var lumaRange: Double { fullRange ? maxCode : 219 * shift }
    var chromaMid: Double { 128 * shift }
    var chromaRange: Double { fullRange ? maxCode : 224 * shift }
    /// Short name for the statistics: "10-bit video range".
    var label: String { "\(bitDepth)-bit \(fullRange ? "full" : "video") range" + (chromaStepY == 2 ? "" : (chromaStepX == 2 ? " 4:2:2" : " 4:4:4")) }
}

/// What the file says about its transfer function; decides where contrast pivots.
enum PictureTransfer: Equatable {
    case sdr, pq, hlg

    /// The middle of the encoded range for contrast: half of the code range for SDR and HLG, the reference-white code (203 nits) for PQ.
    var pivot: Double { self == .pq ? 0.5807 : 0.5 }

    init(attachment: CFTypeRef?) {
        guard let text = attachment as? String else { self = .sdr; return }
        if text == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) { self = .pq }
        else if text == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) { self = .hlg }
        else { self = .sdr }
    }
}

/// The picture stage's arithmetic on code values, written once as plain Swift. The GPU kernel does the same steps in the same order; the tests
/// compare the two and check the properties (identity at neutral, monotonic contrast and gamma, hue keeping brightness, saturation 0 gray).
///
/// WORKING SPACE. Everything happens on the file's own Y'CbCr code values, the perceptual space the picture was made in: gamma-encoded for SDR,
/// PQ or HLG encoded for HDR. No conversion to RGB or to linear light is needed (and none is done), so the HDR tags, the range and the 10 bits are
/// carried through untouched. Saturation scales Cb and Cr, which is exactly the same as moving R'G'B' toward its own Y' (that is why gray comes out
/// with the file's own luma weights, BT.709 or BT.2020), and hue turns Cb and Cr around the gray axis, which leaves Y' alone.
enum PictureMath {
    /// How far the full brightness slider moves the signal (share of the range).
    static let brightnessReach = 0.3
    static let sharpenReach = 2.0

    /// One luma code in, one out (colors only; the filters need neighbors and live in the kernel).
    static func luma(_ code: Double, _ a: PictureAdjustments, format f: PictureFormat, transfer: PictureTransfer) -> Double {
        var n = min(max((code - f.lumaBlack) / f.lumaRange, 0), 1)
        if a.gamma != 1 { n = pow(n, 1 / a.gamma) }
        if a.contrast != 1 { n = (n - transfer.pivot) * a.contrast + transfer.pivot }
        if a.brightness != 0 { n += a.brightness * brightnessReach }
        n = min(max(n, 0), 1)
        return (f.lumaBlack + n * f.lumaRange).rounded()
    }

    /// One Cb, Cr pair in, one out.
    static func chroma(_ cb: Double, _ cr: Double, _ a: PictureAdjustments, format f: PictureFormat) -> (cb: Double, cr: Double) {
        guard a.saturation != 1 || a.hue != 0 else { return (cb, cr) }
        let u = (cb - f.chromaMid) / f.chromaRange, v = (cr - f.chromaMid) / f.chromaRange
        let theta = a.hue * .pi / 180
        let c = cos(theta), s = sin(theta)
        let u2 = min(max((u * c - v * s) * a.saturation, -0.5), 0.5)
        let v2 = min(max((u * s + v * c) * a.saturation, -0.5), 0.5)
        return ((f.chromaMid + u2 * f.chromaRange).rounded(), (f.chromaMid + v2 * f.chromaRange).rounded())
    }
}
