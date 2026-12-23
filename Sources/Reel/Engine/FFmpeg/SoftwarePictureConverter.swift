import CFFmpeg
import CoreVideo
import Foundation

/// Turns a picture the software decoder produced into a pixel buffer the display layer takes, keeping what the picture is: 4:2:2 and 4:4:4 stay
/// 4:2:2 and 4:4:4 (the display takes them as P210/P410 and their 8-bit forms), the range (limited or full) is never changed, the color tags and
/// HDR data stay on the picture, and nothing is tone mapped. Pictures deeper than 10 bit in 4:2:2, 4:4:4 or RGB go into 16-bit two-plane buffers,
/// so no code is rounded away (4:2:0 has no 16-bit buffer and stays 10-bit; full range has no 16-bit buffer either). Planar RGB (a screen recording, say) is turned into 4:4:4 Y'CbCr with a stated matrix.
/// Everything here runs on the CPU, so it counts and times itself for the statistics row "Software path".
/// A flag the bands of one picture can raise from several threads.
final class ManagedFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func set() { lock.lock(); raised = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return raised }
}

final class SoftwarePictureConverter {
    /// What a source format becomes.
    struct Target: Equatable {
        var av: AVPixelFormat
        /// The pixel buffer format for limited / full range.
        var limited: OSType
        var full: OSType
        var name: String          // "NV12", "P010", "NV16", "P210", "NV24", "P410", "P216", "P416"
        var chroma: String        // "4:2:0", "4:2:2", "4:4:4"
        var bits: Int             // 8, 10 or 16
        func cv(fullRange: Bool) -> OSType { fullRange ? full : limited }
        static func == (a: Target, b: Target) -> Bool { a.av == b.av && a.limited == b.limited }
    }

    static let nv12 = Target(av: AV_PIX_FMT_NV12, limited: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, name: "NV12", chroma: "4:2:0", bits: 8)
    static let p010 = Target(av: AV_PIX_FMT_P010LE, limited: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, name: "P010", chroma: "4:2:0", bits: 10)
    static let nv16 = Target(av: AV_PIX_FMT_NV16, limited: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, name: "NV16", chroma: "4:2:2", bits: 8)
    static let p210 = Target(av: AV_PIX_FMT_P210LE, limited: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, full: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, name: "P210", chroma: "4:2:2", bits: 10)
    static let nv24 = Target(av: AV_PIX_FMT_NV24, limited: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, name: "NV24", chroma: "4:4:4", bits: 8)
    static let p410 = Target(av: AV_PIX_FMT_P410LE, limited: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, full: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, name: "P410", chroma: "4:4:4", bits: 10)

    static let p216 = Target(av: AV_PIX_FMT_P216LE, limited: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, full: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, name: "P216", chroma: "4:2:2", bits: 16)
    static let p416 = Target(av: AV_PIX_FMT_P416LE, limited: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, full: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, name: "P416", chroma: "4:4:4", bits: 16)

    /// The shape of a source format, as the converter needs it.
    struct SourceShape: Equatable {
        var name: String
        var chromaWidthShift: Int
        var chromaHeightShift: Int
        var bits: Int
        var isRGB: Bool
        var hasAlpha: Bool
        var isGray: Bool
        var isPaletted: Bool
        /// The old "yuvj" formats mean full range by their name.
        var impliesFullRange: Bool
    }

    static func shape(of format: AVPixelFormat) -> SourceShape {
        let name = FFmpeg.pixelFormatName(format) ?? "format \(format.rawValue)"
        guard let d = av_pix_fmt_desc_get(format) else {
            return SourceShape(name: name, chromaWidthShift: 1, chromaHeightShift: 1, bits: 8, isRGB: false, hasAlpha: false, isGray: false, isPaletted: false, impliesFullRange: false)
        }
        let flags = UInt64(d.pointee.flags)
        let rgb = flags & UInt64(AV_PIX_FMT_FLAG_RGB) != 0
        let pal = flags & UInt64(AV_PIX_FMT_FLAG_PAL) != 0
        let gray = d.pointee.nb_components <= 2 && !rgb && !pal
        return SourceShape(name: name, chromaWidthShift: Int(d.pointee.log2_chroma_w), chromaHeightShift: Int(d.pointee.log2_chroma_h), bits: Int(d.pointee.comp.0.depth),
                           isRGB: rgb, hasAlpha: flags & UInt64(AV_PIX_FMT_FLAG_ALPHA) != 0, isGray: gray, isPaletted: pal, impliesFullRange: name.hasPrefix("yuvj"))
    }

    /// Where a source goes. 4:2:0 (and anything odd: 4:1:1, gray, a palette) is what the display always took; 4:2:2 and 4:4:4 keep their chroma. Deeper
    /// than 10 bit 4:2:2, 4:4:4 and RGB keep their bits in a 16-bit buffer, unless the range is full (no such buffer exists); 4:2:0 and gray stay 10-bit.
    static func target(for s: SourceShape, fullRange: Bool = false) -> Target {
        let deep = s.bits > 8
        let wide = s.bits > 10 && !fullRange
        if s.isRGB { return deep ? (s.bits > 10 ? p416 : p410) : nv24 }
        if s.isGray || s.isPaletted { return deep ? p010 : nv12 }
        switch (s.chromaWidthShift, s.chromaHeightShift) {
        case (0, 0), (0, 1): return deep ? (wide ? p416 : p410) : nv24
        case (1, 0): return deep ? (wide ? p216 : p210) : nv16
        default: return deep ? p010 : nv12
        }
    }

    /// The layout of a source that can go into the target by moving codes (no filter, no matrix): planar Y'CbCr, little endian, 4:2:2 or 4:4:4,
    /// with no more bits than the target holds. Returns the number of bits to move each 16-bit code up, or nil for libswscale.
    static func directShift(source: AVPixelFormat, shape s: SourceShape, target t: Target) -> Int? {
        guard !s.isRGB, !s.isGray, !s.isPaletted, t.chroma != "4:2:0", s.chromaHeightShift == 0, s.chromaWidthShift <= 1,
              (s.chromaWidthShift == 1) == (t.chroma == "4:2:2"), let d = av_pix_fmt_desc_get(source) else { return nil }
        let flags = UInt64(d.pointee.flags)
        guard flags & UInt64(AV_PIX_FMT_FLAG_PLANAR) != 0, flags & UInt64(AV_PIX_FMT_FLAG_BE | AV_PIX_FMT_FLAG_BITSTREAM | AV_PIX_FMT_FLAG_FLOAT) == 0 else { return nil }
        let c = d.pointee.comp
        let step: Int32 = s.bits > 8 ? 2 : 1
        guard c.0.plane == 0, c.1.plane == 1, c.2.plane == 2, c.0.shift == 0, c.1.shift == 0, c.2.shift == 0,
              c.0.step == step, c.1.step == step, c.2.step == step else { return nil }
        // 8-bit pictures stay with libswscale: it is exact for them and measured faster here.
        return t.bits > 8 && s.bits > 8 && s.bits <= (t.bits == 16 ? 16 : 10) ? 16 - s.bits : nil
    }

    /// Planar RGB deeper than 8 bit ('gbrp10', 'gbrp12' ...) is matrixed here as well: rounded once from the source codes, which libswscale does not
    /// manage at 16 bit, and several times faster.
    static func isDeepPlanarRGB(source: AVPixelFormat, shape s: SourceShape) -> Bool {
        guard s.isRGB, s.bits > 8, let d = av_pix_fmt_desc_get(source) else { return false }
        let flags = UInt64(d.pointee.flags)
        guard flags & UInt64(AV_PIX_FMT_FLAG_PLANAR) != 0, flags & UInt64(AV_PIX_FMT_FLAG_BE | AV_PIX_FMT_FLAG_BITSTREAM | AV_PIX_FMT_FLAG_FLOAT) == 0 else { return false }
        let c = d.pointee.comp
        // FFmpeg lists red, green, blue; the planes are green, blue, red.
        return c.0.plane == 2 && c.1.plane == 0 && c.2.plane == 1 && c.0.step == 2 && c.1.step == 2 && c.2.step == 2 && c.0.shift == 0 && c.1.shift == 0 && c.2.shift == 0
    }

    /// Offset and the three weights for Y, Cb and Cr in limited range, from full-range RGB codes of `sourceBits` to codes of `targetBits`.
    static func rgbMatrix(code: Int32, sourceBits: Int, targetBits: Int) -> [Float] {
        let (kr, kb): (Double, Double) = code == 9 ? (0.2627, 0.0593) : (code == 5 ? (0.299, 0.114) : (code == 7 ? (0.212, 0.087) : (0.2126, 0.0722)))
        let kg = 1 - kr - kb
        let unit = Double(1 << (targetBits - 8)), input = Double((1 << sourceBits) - 1)
        let luma = 219 * unit / input, chroma = 224 * unit / input
        let u = chroma / (2 * (1 - kb)), v = chroma / (2 * (1 - kr))
        return [16 * unit, luma * kr, luma * kg, luma * kb,
                128 * unit, -u * kr, -u * kg, u * (1 - kb),
                128 * unit, v * (1 - kr), -v * kg, -v * kb].map(Float.init)
    }

    /// One band of a direct conversion: rows `y ..< y + rows` of the source into both planes.
    private static func copyBand(y: Int, rows: Int, frame f: AVFrame, shift: Int, chromaWidthShift: Int,
                                 luma: UnsafeMutablePointer<UInt8>, lumaStride: Int, chroma: UnsafeMutablePointer<UInt8>, chromaStride: Int, chromaColumns: Int) {
        let width = Int(f.width)
        guard let sy = f.data.0, let su = f.data.1, let sv = f.data.2 else { return }
        let sourceColumns = (width + chromaWidthShift) >> chromaWidthShift
        let columns = min(sourceColumns, chromaColumns)
        for row in y..<(y + rows) {
            let l = sy + row * Int(f.linesize.0), u = su + row * Int(f.linesize.1), v = sv + row * Int(f.linesize.2)
            let dl = luma + row * lumaStride, dc = chroma + row * chromaStride
            let out = UnsafeMutableRawPointer(dc).assumingMemoryBound(to: UInt16.self)
            reel_shift_u16(UnsafeRawPointer(l).assumingMemoryBound(to: UInt16.self), UnsafeMutableRawPointer(dl).assumingMemoryBound(to: UInt16.self), Int32(width), Int32(shift))
            reel_interleave_u16(UnsafeRawPointer(u).assumingMemoryBound(to: UInt16.self), UnsafeRawPointer(v).assumingMemoryBound(to: UInt16.self), out, Int32(columns), Int32(shift))
            // A plane wider than the source (never with the sizes CoreVideo makes today) repeats the last pair.
            for column in columns..<max(columns, chromaColumns) where columns > 0 { memcpy(dc + column * 4, dc + (columns - 1) * 4, 4) }
        }
    }

    /// The standard one-line facts for the statistics row and `--decode-test`.
    struct Report: Equatable {
        var source = ""
        var target = ""
        var chroma = ""
        var note = ""
        var frames = 0
        var averageMilliseconds = 0.0
        var lastMatrix = ""
        /// Short, for the statistics row: "yuv444p10le → P410 (4:4:4, 10-bit) · CPU 3.1 ms a picture".
        var line: String {
            var text = "\(source) → \(target)"
            if frames > 0 { text += String(format: " · CPU %.1f ms a picture", averageMilliseconds) }
            return text
        }
        /// Why, in plain words ("software conversion because ..."), for the detail row and the reports.
        var why: String { note }
    }

    private(set) var report = Report()
    /// Set when the last picture was RGB: the matrix it was turned into Y'CbCr with. The caller puts it on the buffer AFTER the frame's own color tags
    /// (an RGB frame has none a display can use, and writing the frame's tags would erase it).
    private(set) var matrixTag: CFString?
    private var pool: CVPixelBufferPool?
    private var poolKey: (OSType, Int32, Int32)?
    private var totalNanoseconds: UInt64 = 0
    /// Frames this converter was asked for pictures of the same format, so the report's reason is built once.
    private var announced: String?
    static let maximumDimension: Int32 = 16384

    deinit { for c in contexts.values { sws_freeContext(c) } }

    /// A plain sentence on why this picture needed a conversion on the CPU.
    static func reason(source s: SourceShape, target t: Target, fromHardwareDecoder: Bool, fullRange: Bool) -> String {
        var parts: [String] = []
        if fromHardwareDecoder { parts.append("deinterlacing works in memory") }
        else { parts.append("the display cannot take software-decoded \(s.name) as it is") }
        if s.isRGB { parts.append("RGB turned into \(t.chroma) Y'CbCr") }
        else { parts.append(t.chroma == "4:2:0" ? "kept as \(t.chroma)" : "\(t.chroma) kept, not reduced to 4:2:0") }
        parts.append(fullRange ? "full range kept" : "limited range kept")
        if s.bits > t.bits, t.bits == 10 { parts.append("\(s.bits)-bit is shown at 10-bit") }
        if t.bits == 16, s.bits < 16 { parts.append("all \(s.bits) bits kept in a 16-bit picture") }
        if s.hasAlpha { parts.append("transparency not shown") }
        return parts.joined(separator: " · ")
    }

    /// Which matrix a Y'CbCr picture made from RGB uses: what the frame says, else by size (BT.709 from 720 lines up, BT.601 below).
    static func matrixCode(for frame: AVFrame) -> (swsCode: Int32, tag: CFString, name: String) {
        switch frame.colorspace {
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: return (9, kCVImageBufferYCbCrMatrix_ITU_R_2020, "BT.2020")
        case AVCOL_SPC_BT709: return (1, kCVImageBufferYCbCrMatrix_ITU_R_709_2, "BT.709")
        case AVCOL_SPC_SMPTE170M, AVCOL_SPC_BT470BG: return (5, kCVImageBufferYCbCrMatrix_ITU_R_601_4, "BT.601")
        case AVCOL_SPC_SMPTE240M: return (7, kCVImageBufferYCbCrMatrix_SMPTE_240M_1995, "SMPTE 240M")
        default: return frame.height >= 720 || frame.width >= 1280 ? (1, kCVImageBufferYCbCrMatrix_ITU_R_709_2, "BT.709") : (5, kCVImageBufferYCbCrMatrix_ITU_R_601_4, "BT.601")
        }
    }

    /// One conversion context per slice height. A big picture is converted in horizontal bands on several cores at once (each band is a small
    /// picture of its own: a conversion that keeps the size has no vertical filter, so the bands do not depend on each other). A 4K 4:4:4 picture
    /// is 25 million samples; one core cannot do 60 of those a second.
    private var contexts: [Int: UnsafeMutablePointer<SwsContext>] = [:]   // by band number and height: a context is never used by two threads
    private var contextsKey: (Int32, Int32, Int32)?   // width, source format, target format

    private func context(band: Int, width: Int32, sliceHeight: Int32, source: AVPixelFormat, target: AVPixelFormat, flags: Int32) -> UnsafeMutablePointer<SwsContext>? {
        let key = (width, source.rawValue, target.rawValue)
        if let k = contextsKey, k != key { for c in contexts.values { sws_freeContext(c) }; contexts = [:] }
        contextsKey = key
        let slot = band * 100_000 + Int(sliceHeight)
        if let c = contexts[slot] { return c }
        guard let c = sws_getContext(width, sliceHeight, source, width, sliceHeight, target, flags, nil, nil, nil) else { return nil }
        contexts[slot] = c
        return c
    }

    /// Bands of at least `minimumRows` rows, at most one per core (up to four), each starting on an even row so 4:2:0 chroma lines up.
    static func bands(height: Int, width: Int) -> [(y: Int, rows: Int)] {
        let count = width * height <= 1920 * 1080 ? 1 : min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
        guard count > 1 else { return [(0, height)] }
        let rows = ((height + count - 1) / count + 1) & ~1
        var out: [(Int, Int)] = []
        var y = 0
        while y < height { out.append((y, min(rows, height - y))); y += rows }
        return out
    }

    /// The converted picture (nil if memory or the format refuses). RGB sources get the matrix tag set here, since the frame has none a display could use.
    func convert(_ src: UnsafeMutablePointer<AVFrame>, fromHardwareDecoder: Bool) -> CVPixelBuffer? {
        let f = src.pointee
        guard f.width > 0, f.height > 0, f.width <= Self.maximumDimension, f.height <= Self.maximumDimension else { return nil }
        let srcFormat = AVPixelFormat(rawValue: f.format)
        let s = Self.shape(of: srcFormat)
        let fullRange = s.isRGB ? false : (f.color_range == AVCOL_RANGE_JPEG || s.impliesFullRange)
        let t = Self.target(for: s, fullRange: fullRange)
        let cv = t.cv(fullRange: fullRange)
        if poolKey == nil || poolKey! != (cv, f.width, f.height) || pool == nil {
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: cv, kCVPixelBufferWidthKey: f.width, kCVPixelBufferHeightKey: f.height,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &created)
            pool = created
            poolKey = (cv, f.width, f.height)
        }
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &made) == kCVReturnSuccess, let pixelBuffer = made else { return nil }

        let flags = Int32(SWS_BILINEAR.rawValue | SWS_ACCURATE_RND.rawValue | SWS_FULL_CHR_H_INT.rawValue | SWS_FULL_CHR_H_INP.rawValue)
        // No range or matrix change on the way: a limited-range picture stays limited, a full-range one stays full. Only RGB gets a matrix.
        var matrix = Self.matrixCode(for: f)
        let table = sws_getCoefficients(matrix.swsCode)
        let bands = Self.bands(height: Int(f.height), width: Int(f.width))
        let direct = Self.directShift(source: srcFormat, shape: s, target: t)
        let matrixed: [Float]? = Self.isDeepPlanarRGB(source: srcFormat, shape: s) && t.chroma == "4:4:4" && t.bits >= s.bits
            ? Self.rgbMatrix(code: matrix.swsCode, sourceBits: s.bits, targetBits: t.bits) : nil
        var jobs: [(sws: UnsafeMutablePointer<SwsContext>, y: Int, rows: Int)] = []
        for (n, band) in bands.enumerated() where direct == nil && matrixed == nil {
            guard let c = context(band: n, width: f.width, sliceHeight: Int32(band.rows), source: srcFormat, target: t.av, flags: flags) else { return nil }
            sws_setColorspaceDetails(c, table, s.isRGB ? 1 : (fullRange ? 1 : 0), table, fullRange ? 1 : 0, 0, 1 << 16, 1 << 16)
            jobs.append((c, band.y, band.rows))
        }

        let start = DispatchTime.now().uptimeNanoseconds
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let dst0 = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let dst1 = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let dstStride0 = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0), dstStride1 = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let srcPlanes: [UnsafePointer<UInt8>?] = [UnsafePointer(f.data.0), UnsafePointer(f.data.1), UnsafePointer(f.data.2), UnsafePointer(f.data.3)]
        let srcStride: [Int32] = [f.linesize.0, f.linesize.1, f.linesize.2, f.linesize.3]
        // Chroma rows start at y >> shift of the SOURCE (RGB and 4:4:4 have none); the target's chroma shift is that of the target.
        let srcShift = s.isRGB ? 0 : s.chromaHeightShift, dstShift = t.chroma == "4:2:0" ? 1 : 0
        let failed = ManagedFailure()
        let chromaColumns = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let work: (Int) -> Void = { n in
            if let direct {
                Self.copyBand(y: bands[n].y, rows: bands[n].rows, frame: f, shift: direct, chromaWidthShift: s.chromaWidthShift,
                              luma: dst0, lumaStride: dstStride0, chroma: dst1, chromaStride: dstStride1, chromaColumns: chromaColumns)
                return
            }
            if let matrixed {
                let width = Int(f.width)
                guard let g = f.data.0, let b = f.data.1, let r = f.data.2 else { failed.set(); return }
                for row in bands[n].y..<(bands[n].y + bands[n].rows) {
                    reel_rgb_to_yuv444_u16(UnsafeRawPointer(g + row * Int(f.linesize.0)).assumingMemoryBound(to: UInt16.self),
                                           UnsafeRawPointer(b + row * Int(f.linesize.1)).assumingMemoryBound(to: UInt16.self),
                                           UnsafeRawPointer(r + row * Int(f.linesize.2)).assumingMemoryBound(to: UInt16.self),
                                           UnsafeMutableRawPointer(dst0 + row * dstStride0).assumingMemoryBound(to: UInt16.self),
                                           UnsafeMutableRawPointer(dst1 + row * dstStride1).assumingMemoryBound(to: UInt16.self),
                                           Int32(width), matrixed, t.bits == 16 ? 65535 : 1023, t.bits == 16 ? 0 : 6)
                }
                return
            }
            let job = jobs[n]
            var sd: [UnsafePointer<UInt8>?] = [nil, nil, nil, nil]
            for i in 0..<4 {
                guard let p = srcPlanes[i] else { continue }
                let shift = i == 1 || i == 2 ? srcShift : 0
                sd[i] = p + (job.y >> shift) * Int(srcStride[i])
            }
            var dd: [UnsafeMutablePointer<UInt8>?] = [dst0 + job.y * dstStride0, dst1 + (job.y >> dstShift) * dstStride1, nil, nil]
            var dl: [Int32] = [Int32(dstStride0), Int32(dstStride1), 0, 0]
            let r = sd.withUnsafeBufferPointer { sdp in srcStride.withUnsafeBufferPointer { ssp in sws_scale(job.sws, sdp.baseAddress, ssp.baseAddress, 0, Int32(job.rows), &dd, &dl) } }
            if r <= 0 { failed.set() }
        }
        if bands.count == 1 { work(0) } else { DispatchQueue.concurrentPerform(iterations: bands.count, execute: work) }
        let result = failed.value ? 0 : 1
        guard result > 0 else { return nil }
        // libswscale leaves the last chroma column of an odd-width picture at zero when it writes 10-bit 4:2:0 / 4:2:2 (a green edge): repeat the column
        // before it, or neutral for a one-pixel-wide picture.
        if direct == nil, t.bits == 10, t.chroma != "4:4:4", f.width % 2 == 1 {
            let columns = (Int(f.width) + 1) / 2, rows = t.chroma == "4:2:0" ? (Int(f.height) + 1) / 2 : Int(f.height)
            for row in 0..<rows {
                let line = dst1.advanced(by: row * dstStride1).withMemoryRebound(to: UInt16.self, capacity: columns * 2) { $0 }
                if columns > 1 { line[(columns - 1) * 2] = line[(columns - 2) * 2]; line[(columns - 1) * 2 + 1] = line[(columns - 2) * 2 + 1] }
                else { line[0] = 0x8000; line[1] = 0x8000 }
            }
        }
        totalNanoseconds += DispatchTime.now().uptimeNanoseconds - start

        matrixTag = s.isRGB ? matrix.tag : nil
        if s.isRGB {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, matrix.tag, .shouldPropagate)
            matrix.name += " (chosen: the picture is RGB)"
        }
        report.frames += 1
        report.averageMilliseconds = Double(totalNanoseconds) / 1e6 / Double(report.frames)
        if announced != s.name + t.name + (fullRange ? "f" : "l") {
            announced = s.name + t.name + (fullRange ? "f" : "l")
            report.source = s.name
            report.target = "\(t.name) (\(t.chroma), \(t.bits)-bit)"
            report.chroma = t.chroma
            report.note = Self.reason(source: s, target: t, fromHardwareDecoder: fromHardwareDecoder, fullRange: fullRange) + (s.isRGB ? " · matrix \(matrix.name)" : "")
        }
        return pixelBuffer
    }
}
