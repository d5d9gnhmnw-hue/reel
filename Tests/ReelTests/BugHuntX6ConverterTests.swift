import CFFmpeg
import CoreVideo
import XCTest
@testable import Reel

/// Hunt X6, area 4: the software picture converter at odd and tiny sizes. A flat picture (one luma value, neutral chroma) must come out flat in
/// every row and column, including the last odd row and column, where bands and chroma rounding could leave garbage.
final class BugHuntX6ConverterTests: XCTestCase {
    func testFlatPicturesComeOutFlatAtOddAndTinySizes() throws {
        let formats: [AVPixelFormat] = [AV_PIX_FMT_YUV420P, AV_PIX_FMT_YUV422P, AV_PIX_FMT_YUV444P, AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_YUV422P10LE, AV_PIX_FMT_YUV444P10LE]
        let sizes: [(Int, Int)] = [(1, 1), (2, 1), (1, 2), (3, 3), (5, 7), (17, 9), (63, 65), (321, 181), (1281, 721), (2051, 1153), (4097, 3)]
        for format in formats { for (width, height) in sizes {
            let f = try XCTUnwrap(av_frame_alloc())
            var owned: UnsafeMutablePointer<AVFrame>? = f
            defer { av_frame_free(&owned) }
            f.pointee.format = format.rawValue; f.pointee.width = Int32(width); f.pointee.height = Int32(height)
            f.pointee.color_range = AVCOL_RANGE_MPEG; f.pointee.colorspace = AVCOL_SPC_BT709
            XCTAssertGreaterThanOrEqual(av_frame_get_buffer(f, 0), 0)
            let d = try XCTUnwrap(av_pix_fmt_desc_get(format))
            let deep = d.pointee.comp.0.depth > 8
            withUnsafeMutablePointer(to: &f.pointee.data) { dp in dp.withMemoryRebound(to: UnsafeMutablePointer<UInt8>?.self, capacity: 8) { planes in
                withUnsafePointer(to: &f.pointee.linesize) { lp in lp.withMemoryRebound(to: Int32.self, capacity: 8) { lines in
                    for i in 0..<3 {
                        guard let p = planes[i] else { continue }
                        let rows = i == 0 ? height : (height + (1 << Int(d.pointee.log2_chroma_h)) - 1) >> Int(d.pointee.log2_chroma_h)
                        for r in 0..<rows { for x in 0..<Int(lines[i]) {
                            // Luma 126 (8-bit) or 504 (10-bit); neutral chroma 128 / 512.
                            let value = i == 0 ? 126 : 128
                            if deep { let v = i == 0 ? 504 : 512; p[r * Int(lines[i]) + x] = x % 2 == 0 ? UInt8(v & 0xFF) : UInt8(v >> 8) } else { p[r * Int(lines[i]) + x] = UInt8(value) }
                        } }
                    }
                } }
            } }
            let converter = SoftwarePictureConverter()
            guard let out = converter.convert(f, fromHardwareDecoder: false) else { XCTFail("\(FFmpeg.pixelFormatName(format) ?? "?") \(width)x\(height): no picture"); continue }
            XCTAssertGreaterThanOrEqual(CVPixelBufferGetWidth(out), width); XCTAssertGreaterThanOrEqual(CVPixelBufferGetHeight(out), height)
            CVPixelBufferLockBaseAddress(out, .readOnly); defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
            let p0 = CVPixelBufferGetBaseAddressOfPlane(out, 0)!.assumingMemoryBound(to: UInt8.self), s0 = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
            func sample(_ p: UnsafePointer<UInt8>, _ stride: Int, _ row: Int, _ col: Int) -> Int { deep ? Int(p[row * stride + col * 2]) | Int(p[row * stride + col * 2 + 1]) << 8 : Int(p[row * stride + col]) }
            var lumaBad = 0, chromaBad = 0
            let expectedLuma = deep ? 504 << 6 : 126   // the 10-bit output formats keep the value in the high bits
            for r in 0..<height { for c in 0..<width where abs(sample(p0, s0, r, c) - expectedLuma) > (deep ? 256 : 1) { lumaBad += 1 } }
            let p1 = CVPixelBufferGetBaseAddressOfPlane(out, 1)!.assumingMemoryBound(to: UInt8.self), s1 = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
            let cw = (width + (CVPixelBufferGetWidth(out) == width ? 0 : 0) + (d.pointee.log2_chroma_w == 0 ? 0 : 1)) >> Int(d.pointee.log2_chroma_w)
            let ch = (height + (1 << Int(d.pointee.log2_chroma_h)) - 1) >> Int(d.pointee.log2_chroma_h)
            let expectedChroma = deep ? 512 << 6 : 128
            for r in 0..<min(ch, CVPixelBufferGetHeightOfPlane(out, 1)) { for c in 0..<min(cw * 2, CVPixelBufferGetWidthOfPlane(out, 1) * 2) where abs(sample(p1, s1, r, c) - expectedChroma) > (deep ? 256 : 1) { chromaBad += 1 } }
            XCTAssertEqual(lumaBad, 0, "\(FFmpeg.pixelFormatName(format) ?? "?") \(width)x\(height): luma off in \(lumaBad) samples")
            XCTAssertEqual(chromaBad, 0, "\(FFmpeg.pixelFormatName(format) ?? "?") \(width)x\(height): chroma off in \(chromaBad) samples")
        } }
    }

    /// Where an odd-width 4:2:0 10-bit picture goes wrong: the whole-picture swscale call itself, with no bands.
    func testPlainSwscaleOddWidthTenBit() throws {
        let width = 17, height = 9
        let f = try XCTUnwrap(av_frame_alloc()); var owned: UnsafeMutablePointer<AVFrame>? = f; defer { av_frame_free(&owned) }
        f.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue; f.pointee.width = Int32(width); f.pointee.height = Int32(height)
        XCTAssertGreaterThanOrEqual(av_frame_get_buffer(f, 0), 0)
        for (i, v) in [504, 512, 512].enumerated() {
            let plane = i == 0 ? f.pointee.data.0! : (i == 1 ? f.pointee.data.1! : f.pointee.data.2!)
            let line = Int(i == 0 ? f.pointee.linesize.0 : (i == 1 ? f.pointee.linesize.1 : f.pointee.linesize.2))
            for n in 0..<(line / 2 * (i == 0 ? height : 5)) { plane[n * 2] = UInt8(v & 0xFF); plane[n * 2 + 1] = UInt8(v >> 8) }
        }
        let sws = try XCTUnwrap(sws_getContext(Int32(width), Int32(height), AV_PIX_FMT_YUV420P10LE, Int32(width), Int32(height), AV_PIX_FMT_P010LE, Int32(SWS_BILINEAR.rawValue | SWS_ACCURATE_RND.rawValue), nil, nil, nil))
        defer { sws_freeContext(sws) }
        var y = [UInt8](repeating: 0, count: 64 * 2 * height), uv = [UInt8](repeating: 0, count: 64 * 2 * 5)
        let src: [UnsafePointer<UInt8>?] = [UnsafePointer(f.pointee.data.0), UnsafePointer(f.pointee.data.1), UnsafePointer(f.pointee.data.2), nil]
        let srcLines: [Int32] = [f.pointee.linesize.0, f.pointee.linesize.1, f.pointee.linesize.2, 0]
        y.withUnsafeMutableBufferPointer { yp in uv.withUnsafeMutableBufferPointer { uvp in
            var dst: [UnsafeMutablePointer<UInt8>?] = [yp.baseAddress, uvp.baseAddress, nil, nil]; var dl: [Int32] = [128, 128, 0, 0]
            _ = sws_scale(sws, src, srcLines, 0, Int32(height), &dst, &dl)
        } }
        let row0 = (0..<9).map { Int(uv[$0 * 4]) | Int(uv[$0 * 4 + 1]) << 8 }
        print("X6 swscale 17x9 420p10 -> p010 chroma row 0 (U values; expected 512<<6 = 32768): \(row0)")
    }
}
