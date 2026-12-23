import CoreVideo
import Foundation
@testable import Reel

/// Synthetic decoded frames with known markers, so tests can say "looking toward X must show marker Y".
enum ProjectionFixtures {
    typealias RGB = (r: Double, g: Double, b: Double)

    /// The six markers on the sphere: a direction, its color, and a name.
    static let markers: [(name: String, dir: SIMD3<Double>, color: RGB)] = [
        ("front", [0, 0, 1], (0.1, 0.8, 0.1)),
        ("right", [1, 0, 0], (0.9, 0.1, 0.1)),
        ("back", [0, 0, -1], (0.9, 0.1, 0.9)),
        ("left", [-1, 0, 0], (0.1, 0.9, 0.9)),
        ("up", [0, 1, 0], (0.95, 0.95, 0.95)),
        ("down", [0, -1, 0], (0.95, 0.9, 0.1)),
    ]
    static let background: RGB = (0.3, 0.3, 0.45)

    /// The color of the sphere in a direction: a marker disc of 25 degrees around each axis, a dim background elsewhere.
    static func sphereColor(_ d: SIMD3<Double>) -> RGB {
        let n = d / (d * d).sum().squareRoot()
        for m in markers where (n * m.dir).sum() > cos(25.0 * .pi / 180) { return m.color }
        return background
    }

    /// Direction of the middle of equirectangular pixel (x, y) of a 360 frame.
    static func equirectDirection(x: Int, y: Int, width: Int, height: Int, halfSphere: Bool = false) -> SIMD3<Double> {
        let u = (Double(x) + 0.5) / Double(width), v = (Double(y) + 0.5) / Double(height)
        let lon = halfSphere ? (u - 0.5) * .pi : (u - 0.5) * 2 * .pi
        let lat = (0.5 - v) * .pi
        return [cos(lat) * sin(lon), sin(lat), cos(lat) * cos(lon)]
    }

    static func equirect(width: Int, height: Int, halfSphere: Bool = false, format: String = "420v", hdr: HDRKind = .none) -> CVPixelBuffer {
        makeBuffer(width: width, height: height, format: format, hdr: hdr) { x, y in
            sphereColor(equirectDirection(x: x, y: y, width: width, height: height, halfSphere: halfSphere))
        }
    }

    enum HDRKind { case none, pq, hlg }

    private static func fourCC(_ s: String) -> OSType { s.utf8.reduce(0) { ($0 << 8) | OSType($1) } }

    /// A frame whose pixel (x, y) is `color(x, y)` (encoded RGB 0...1), as YCbCr 4:2:0 video range (or BGRA).
    static func makeBuffer(width: Int, height: Int, format: String = "420v", hdr: HDRKind = .none, color: (Int, Int) -> RGB) -> CVPixelBuffer {
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        var out: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, fourCC(format), attrs as CFDictionary, &out)
        precondition(status == kCVReturnSuccess, "CVPixelBufferCreate \(status)")
        let buffer = out!
        let matrix2020 = hdr != .none
        let (kr, kb) = matrix2020 ? (0.2627, 0.0593) : (0.2126, 0.0722)
        let kg = 1 - kr - kb
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if format == "BGRA" {
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height { for x in 0..<width {
                let c = color(x, y)
                let o = y * stride + x * 4
                base[o] = UInt8((c.b * 255).rounded()); base[o + 1] = UInt8((c.g * 255).rounded()); base[o + 2] = UInt8((c.r * 255).rounded()); base[o + 3] = 255
            } }
        } else {
            let wide = format.hasPrefix("x") || format.hasPrefix("xf")
            let full = format == "420f" || format.hasPrefix("xf")
            let yPlane = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
            let cPlane = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            func codes(_ c: RGB) -> (y: Double, cb: Double, cr: Double) {
                let yn = kr * c.r + kg * c.g + kb * c.b
                let cb = (c.b - yn) / (2 * (1 - kb)), cr = (c.r - yn) / (2 * (1 - kr))
                if wide {
                    return full ? (yn * 1023, 512 + cb * 1023, 512 + cr * 1023) : (64 + 876 * yn, 512 + 896 * cb, 512 + 896 * cr)
                }
                return full ? (yn * 255, 128 + cb * 255, 128 + cr * 255) : (16 + 219 * yn, 128 + 224 * cb, 128 + 224 * cr)
            }
            for y in 0..<height { for x in 0..<width {
                let v = codes(color(x, y)).y.rounded()
                if wide { yPlane.advanced(by: y * yStride + x * 2).assumingMemoryBound(to: UInt16.self).pointee = UInt16(max(0, min(1023, v))) << 6 }
                else { yPlane.advanced(by: y * yStride + x).assumingMemoryBound(to: UInt8.self).pointee = UInt8(max(0, min(255, v))) }
            } }
            for cy in 0..<(height / 2) { for cx in 0..<(width / 2) {
                // Chroma of the 2x2 block's average.
                var cbSum = 0.0, crSum = 0.0
                for dy in 0..<2 { for dx in 0..<2 { let k = codes(color(cx * 2 + dx, cy * 2 + dy)); cbSum += k.cb; crSum += k.cr } }
                let cb = (cbSum / 4).rounded(), cr = (crSum / 4).rounded()
                if wide {
                    let p = cPlane.advanced(by: cy * cStride + cx * 4).assumingMemoryBound(to: UInt16.self)
                    p[0] = UInt16(max(0, min(1023, cb))) << 6; p[1] = UInt16(max(0, min(1023, cr))) << 6
                } else {
                    let p = cPlane.advanced(by: cy * cStride + cx * 2).assumingMemoryBound(to: UInt8.self)
                    p[0] = UInt8(max(0, min(255, cb))); p[1] = UInt8(max(0, min(255, cr)))
                }
            } }
        }
        tag(buffer, hdr: hdr)
        return buffer
    }

    static func tag(_ buffer: CVPixelBuffer, hdr: HDRKind) {
        switch hdr {
        case .none:
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        case .pq, .hlg:
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                                  hdr == .pq ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
        }
    }
}
