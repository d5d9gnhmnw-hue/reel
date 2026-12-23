import CFFmpeg
import CoreMedia
import CoreVideo
import XCTest
@testable import Reel

/// Lane Z, item 2: real files through the extended engine's own decoder. Generated with Homebrew ffmpeg; each is 1 s at 320x180.
final class SoftwareDecodeFormatTests: XCTestCase {
    private func make(_ name: String, _ args: [String]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-swdec-\(UUID().uuidString.prefix(6))-\(name)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=1"] + args + [url.path]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw reelSkip("ffmpeg could not build \(name)") }
        return url
    }

    private struct Result { var format: OSType; var matrix: String?; var primaries: String?; var transfer: String?; var software: Int; var hardware: Int; var conversion: SoftwarePictureConverter.Report?; var width: Int; var height: Int }

    private func decodeFirst(_ url: URL) throws -> Result {
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index), frameRate: demuxer.averageFrameRate(video.index),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, hardware: true, containerColor: video.hdr)
        var first: CVPixelBuffer?
        loop: while first == nil {
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == video.index else { continue }
                var sent = decoder.send(packet)
                var tries = 0
                while sent == REEL_AVERROR_EAGAIN, tries < 50 { if case .frame(let o) = decoder.receive() { first = CMSampleBufferGetImageBuffer(o.sampleBuffer) }; sent = decoder.send(packet); tries += 1 }
                if first == nil, case .frame(let o) = decoder.receive() { first = CMSampleBufferGetImageBuffer(o.sampleBuffer) }
            case .endOfStream:
                _ = decoder.send(nil)
                if case .frame(let o) = decoder.receive() { first = CMSampleBufferGetImageBuffer(o.sampleBuffer) }
                break loop
            case .failure: break loop
            }
        }
        let b = try XCTUnwrap(first, "no picture decoded")
        func s(_ k: CFString) -> String? { CVBufferCopyAttachment(b, k, nil) as? String }
        return Result(format: CVPixelBufferGetPixelFormatType(b), matrix: s(kCVImageBufferYCbCrMatrixKey), primaries: s(kCVImageBufferColorPrimariesKey), transfer: s(kCVImageBufferTransferFunctionKey),
                      software: decoder.softwareFrames, hardware: decoder.hardwareFrames, conversion: decoder.softwareConversion,
                      width: CVPixelBufferGetWidth(b), height: CVPixelBufferGetHeight(b))
    }

    private let pq = ["-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc"]

    /// 4:4:4 10-bit PQ BT.2020 (HEVC): chroma whole, PQ and BT.2020 tags kept (never tone mapped), the row names the conversion.
    func testHEVCFourFourFourPQKeepsItsTags() throws {
        let url = try make("444pq.mkv", ["-vf", "format=yuv444p10le", "-c:v", "libx265", "-x265-params", "log-level=none:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc", "-pix_fmt", "yuv444p10le"] + pq)
        let r = try decodeFirst(url)
        if r.software == 0 { throw reelSkip("this Mac decodes 4:4:4 HEVC in hardware; the software conversion is not used (hardware frames \(r.hardware))") }
        XCTAssertEqual(r.format, kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(r.transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        XCTAssertEqual(r.primaries, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(r.matrix, kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
        let report = try XCTUnwrap(r.conversion)
        XCTAssertTrue(report.line.contains("P410"), report.line)
        XCTAssertTrue(report.why.contains("4:4:4 kept"), report.why)
    }

    func testHEVCFourTwoTwoTenBitIsP210() throws {
        let url = try make("422.mkv", ["-vf", "format=yuv422p10le", "-c:v", "libx265", "-x265-params", "log-level=none", "-pix_fmt", "yuv422p10le"])
        let r = try decodeFirst(url)
        if r.software == 0 { throw reelSkip("hardware decoded this 4:2:2 file (\(r.hardware) frames); nothing to convert") }
        XCTAssertEqual(r.format, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
        XCTAssertTrue(try XCTUnwrap(r.conversion).line.contains("P210"))
    }

    func testHEVCTwelveBitFourFourFourKeepsTwelveBits() throws {
        let url = try make("444-12.mkv", ["-vf", "format=yuv444p12le", "-c:v", "libx265", "-x265-params", "log-level=none", "-pix_fmt", "yuv444p12le"])
        let r = try decodeFirst(url)
        if r.software == 0 { throw reelSkip("hardware decoded this 12-bit file") }
        XCTAssertEqual(r.format, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange)
        XCTAssertTrue(try XCTUnwrap(r.conversion).why.contains("all 12 bits kept"))
    }

    func testEightBitFourFourFourH264() throws {
        let url = try make("444.mkv", ["-vf", "format=yuv444p", "-c:v", "libx264", "-pix_fmt", "yuv444p"])
        let r = try decodeFirst(url)
        if r.software == 0 { throw reelSkip("hardware decoded this 4:4:4 H.264 file") }
        XCTAssertEqual(r.format, kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
    }

    /// Motion JPEG is full range by its nature; the buffer must be full range with the values untouched.
    func testMotionJPEGIsFullRange() throws {
        let url = try make("mjpeg.avi", ["-vf", "format=yuvj420p", "-c:v", "mjpeg", "-q:v", "3"])
        let r = try decodeFirst(url)
        XCTAssertGreaterThan(r.software, 0)
        XCTAssertEqual(r.format, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    }

    /// RGB (a lossless screen recording): turned into 4:4:4 Y'CbCr with a stated matrix instead of being left for the display to guess.
    func testRGBVideoGetsAStatedMatrix() throws {
        let url = try make("rgb.mkv", ["-vf", "format=gbrp", "-c:v", "ffv1", "-pix_fmt", "gbrp"])
        let r = try decodeFirst(url)
        XCTAssertEqual(r.format, kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        XCTAssertNotNil(r.matrix, "an RGB source has no matrix of its own; the converter states the one it used")
        XCTAssertTrue(try XCTUnwrap(r.conversion).why.contains("RGB turned into 4:4:4"))
    }
}
