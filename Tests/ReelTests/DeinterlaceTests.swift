import AVFoundation
import CFFmpeg
import CoreMedia
import CoreVideo
import XCTest
@testable import Reel

/// Interlaced video in the extended engine: per-frame detection, deinterlacing at field rate, combing,
/// timestamps, seeks, end of file, 10-bit/HDR tags, rotation, and the diagnostics that report it.
/// Fixtures (made by tools/make-interlaced-fixtures.sh, all testsrc2 with really separate fields):
///   interlaced-mpeg2-tff.ts    576i25 MPEG-2, top field first
///   interlaced-mpeg2-bff.mkv   576i25 MPEG-2, bottom field first
///   interlaced-h264-1080i.mkv  1080i29.97 H.264, top field first (software decode: VideoToolbox refuses interlaced H.264)
///   progressive-tagged-interlaced.mkv  progressive MPEG-2 frames in a stream tagged top-field-first
///   interlaced-h264-10bit-hdr.mkv  10-bit HDR10, top field first
///   interlaced-mpeg2-rotated.mkv   interlaced MPEG-2 with a 90 degree display matrix
@MainActor
final class DeinterlaceTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    // MARK: - Helpers

    /// What one decoded frame looked like to the test.
    private struct Seen {
        var pts: Double
        var duration: Double
        var comb: Double
        var width: Int
        var height: Int
        var format: OSType
        var attachments: [String: Bool]
        var fieldCount: Int?
    }

    /// Decodes a whole file (or the first `limit` outputs) with the same demuxer + decoder the extended engine uses.
    private func decode(_ url: URL, mode: DeinterlaceMode, limit: Int = .max, applyRotation: Bool = true,
                        seekTo: Double? = nil, hardware: Bool = true, measureComb: Bool = false) throws -> (frames: [Seen], decoder: VideoDecoder) {
        let demuxer = try Demuxer(url: url)
        // Not MediaProbe.refined: it decodes a keyframe and rewinds with seek(to: 0), which in a small MPEG-TS file
        // lands after the first group of pictures.
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index),
                                       frameRate: demuxer.averageFrameRate(video.index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                       hardware: hardware, containerColor: video.hdr, applyRotation: applyRotation, deinterlace: mode)
        if let seekTo {
            try demuxer.seek(to: seekTo)
            decoder.flush()
        }
        var frames: [Seen] = []
        func drain() {
            while frames.count < limit, case .frame(let output) = decoder.receive() {
                frames.append(Self.describe(output, measure: measureComb && frames.count % 3 == 0))
            }
        }
        loop: while frames.count < limit {
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == video.index else { continue }
                var sent = decoder.send(packet)
                var attempts = 0
                while sent == REEL_AVERROR_EAGAIN, attempts < 64 { drain(); sent = decoder.send(packet); attempts += 1 }
                drain()
            case .endOfStream:
                _ = decoder.send(nil); drain(); break loop
            case .failure(let code):
                XCTFail("read failed: \(code)"); break loop
            }
        }
        return (frames, decoder)
    }

    private static func describe(_ output: VideoDecoder.Output, measure: Bool = true) -> Seen {
        let buffer = CMSampleBufferGetImageBuffer(output.sampleBuffer)!
        func has(_ key: CFString) -> Bool { CVBufferCopyAttachment(buffer, key, nil) != nil }
        return Seen(pts: output.presentationTime.seconds, duration: output.duration.seconds, comb: measure ? combing(buffer) : -1,
                    width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                    format: CVPixelBufferGetPixelFormatType(buffer),
                    attachments: ["transfer": has(kCVImageBufferTransferFunctionKey), "primaries": has(kCVImageBufferColorPrimariesKey),
                                  "matrix": has(kCVImageBufferYCbCrMatrixKey), "light": has(kCVImageBufferContentLightLevelInfoKey)],
                    fieldCount: (CVBufferCopyAttachment(buffer, kCVImageBufferFieldCountKey, nil) as? NSNumber)?.intValue)
    }

    /// Combing score of a picture, in percent of its pixels: the share of luma samples that sit more than a threshold
    /// above (or below) BOTH the row above and the row below. Interlaced content with motion weaves two moments into
    /// alternate rows, so moving edges turn into teeth that satisfy this; real picture detail (a line one row thick
    /// aside) rarely does. Compare scores on the same kind of content, never in absolute terms.
    private static func combing(_ buffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), height > 2 else { return 0 }
        let sixteenBit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        func luma(_ x: Int, _ y: Int) -> Int {
            if sixteenBit {
                return Int(base.load(fromByteOffset: y * stride + x * 2, as: UInt16.self) >> 8)
            }
            return Int(base.load(fromByteOffset: y * stride + x, as: UInt8.self))
        }
        var teeth = 0
        let threshold = 12
        for y in 1..<(height - 1) {
            for x in 0..<width {
                let above = luma(x, y - 1), here = luma(x, y), below = luma(x, y + 1)
                if (here - above > threshold && here - below > threshold) || (above - here > threshold && below - here > threshold) { teeth += 1 }
            }
        }
        return 100 * Double(teeth) / Double(width * (height - 2))
    }

    /// Mean combing over frames that have motion on screen (skips the first moments and the last ones near the drain).
    private func meanComb(_ frames: [Seen]) -> Double {
        let middle = frames.dropFirst(frames.count / 5).dropLast(frames.count / 5).filter { $0.comb >= 0 }
        return middle.map(\.comb).reduce(0, +) / Double(max(1, middle.count))
    }

    // MARK: - Combing

    /// The headline number: woven fields comb about three times a progressive picture (measured: see the
    /// printed ratios); after the stage the score is back to the progressive level.
    func testCombingDropsToProgressiveLevel() throws {
        let baseline = meanComb(try decode(fixture("progressive-tagged-interlaced.mkv"), mode: .automatic, measureComb: true).frames)
        XCTAssertGreaterThan(baseline, 0)
        for name in ["interlaced-mpeg2-tff.ts", "interlaced-mpeg2-bff.mkv", "interlaced-h264-1080i.mkv"] {
            let off = meanComb(try decode(fixture(name), mode: .off, measureComb: true).frames)
            let on = meanComb(try decode(fixture(name), mode: .automatic, measureComb: true).frames)
            print(String(format: "combing %@: progressive baseline %.3f%%, interlaced as decoded %.3f%% (%.1fx), deinterlaced %.3f%% (%.2fx)",
                         name, baseline, off, off / baseline, on, on / baseline))
            XCTAssertGreaterThan(off, baseline * 2, "\(name): the fixture must comb without the stage, or the test proves nothing")
            XCTAssertLessThan(on, baseline * 1.5, "\(name): combing after the stage must be near the progressive level")
            XCTAssertLessThan(on, off / 2, "\(name)")
        }
    }

    // MARK: - Detection

    /// Frames the decoder flags progressive are never touched, whatever the container tag says.
    func testProgressiveFramesInAnInterlacedTaggedStreamPassUntouched() throws {
        let url = fixture("progressive-tagged-interlaced.mkv")
        let demuxer = try Demuxer(url: url)
        XCTAssertEqual(demuxer.info.primaryVideo?.fieldOrderHint, "tff", "the fixture's tag must say interlaced")
        let on = try decode(url, mode: .automatic, measureComb: true)
        let off = try decode(url, mode: .off, measureComb: true)
        let report = on.decoder.deinterlaceReport
        XCTAssertEqual(report.interlacedFrames, 0)
        XCTAssertEqual(report.deinterlacedFrames, 0)
        XCTAssertEqual(report.method, "", "no graph may be built for a stream without interlaced frames")
        XCTAssertEqual(on.frames.count, off.frames.count)
        XCTAssertEqual(on.frames.count, 50, "same rate as the source: one frame per frame")
        XCTAssertEqual(meanComb(on.frames), meanComb(off.frames), accuracy: 1e-9, "pixels must be identical")
        XCTAssertEqual(report.summary, "Off (progressive frames in a stream tagged interlaced)")
    }

    func testInterlacedFramesAreCountedAndTheOrderIsRead() throws {
        let tff = try decode(fixture("interlaced-mpeg2-tff.ts"), mode: .automatic).decoder.deinterlaceReport
        XCTAssertEqual(tff.interlacedFrames, 50)
        XCTAssertEqual(tff.deinterlacedFrames, 50)
        XCTAssertEqual(tff.topFieldFirstFrames, 50)
        XCTAssertTrue(tff.isActive)
        let bff = try decode(fixture("interlaced-mpeg2-bff.mkv"), mode: .automatic).decoder.deinterlaceReport
        XCTAssertEqual(bff.deinterlacedFrames, 50)
        XCTAssertEqual(bff.topFieldFirstFrames, 0)
        XCTAssertTrue(bff.summary.hasSuffix("bottom field first"), bff.summary)
    }

    func testProbeReadsTheFieldOrderHint() throws {
        XCTAssertEqual(try Demuxer(url: fixture("interlaced-mpeg2-tff.ts")).info.primaryVideo?.fieldOrderHint, "tff")
        XCTAssertEqual(try Demuxer(url: fixture("interlaced-mpeg2-bff.mkv")).info.primaryVideo?.fieldOrderHint, "bff")
        XCTAssertNil(try Demuxer(url: fixture("pattern-h264-aac.mkv")).info.primaryVideo.flatMap { $0.fieldOrderHint == "tff" || $0.fieldOrderHint == "bff" ? $0.fieldOrderHint : nil })
    }

    /// A progressive file never builds a graph and reports Off.
    func testProgressiveFileReportsOff() throws {
        let result = try decode(fixture("pattern-h264-aac.mkv"), mode: .automatic)
        XCTAssertEqual(result.decoder.deinterlaceReport.interlacedFrames, 0)
        XCTAssertEqual(result.decoder.deinterlaceReport.summary, "Off (progressive)")
        XCTAssertEqual(result.decoder.deinterlaceReport.outputFrames, 0)
    }

    // MARK: - Cadence and timestamps

    /// One output per field, evenly spaced, each lasting one field, and the drain at the end delivers the last frame's fields.
    func testDoubleRateTimestampsAndEndOfFile() throws {
        let result = try decode(fixture("interlaced-mpeg2-tff.ts"), mode: .automatic)
        let frames = result.frames
        XCTAssertEqual(frames.count, 100, "50 interlaced frames make 100 field frames, every one delivered at end of file")
        XCTAssertEqual(frames.first?.pts ?? -1, 0, accuracy: 0.001)
        for (a, b) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(b.pts - a.pts, 0.02, accuracy: 0.0005, "frames must be one field apart (50 fields/s)")
            XCTAssertEqual(a.duration, 0.02, accuracy: 0.0005)
        }
        XCTAssertEqual(frames.last?.pts ?? 0, 99 * 0.02, accuracy: 0.001)
        let rate = try XCTUnwrap(result.decoder.deinterlaceReport.outputRate)
        XCTAssertEqual(rate, 50, accuracy: 0.2)
        XCTAssertEqual(result.decoder.deinterlaceReport.summary, "On · bwdif · \(String(format: "%.2f", rate)) fields/s · top field first")
    }

    func test1080iRunsAtFieldRate() throws {
        let result = try decode(fixture("interlaced-h264-1080i.mkv"), mode: .automatic)
        XCTAssertEqual(result.frames.count, 120)
        let rate = try XCTUnwrap(result.decoder.deinterlaceReport.outputRate)
        XCTAssertEqual(rate, 59.94, accuracy: 0.3)
        XCTAssertEqual(result.frames.first?.height, 1080)
        XCTAssertEqual(result.frames.first?.format, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        for (a, b) in zip(result.frames, result.frames.dropFirst()) { XCTAssertGreaterThan(b.pts, a.pts) }
    }

    /// After a seek the graph starts over: no frame from before the seek comes out, timestamps restart near the target,
    /// and the stream still plays to its end.
    func testSeekRestartsTheGraph() throws {
        let url = fixture("interlaced-mpeg2-bff.mkv")   // Matroska has cues; seeking in a tiny MPEG-TS is imprecise
        let demuxer = try Demuxer(url: url)
        let video = try XCTUnwrap(demuxer.info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index),
                                       frameRate: demuxer.averageFrameRate(video.index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                       hardware: true, deinterlace: .automatic)
        func run(packets: Int) -> [Double] {
            var times: [Double] = []
            var read = 0
            while read < packets {
                guard case .packet(let packet) = demuxer.readPacket() else { break }
                guard packet.streamIndex == video.index else { continue }
                read += 1
                _ = decoder.send(packet)
                while case .frame(let output) = decoder.receive() { times.append(output.presentationTime.seconds) }
            }
            return times
        }
        let before = run(packets: 20)
        XCTAssertFalse(before.isEmpty)
        try demuxer.seek(to: 1.0)
        decoder.flush()
        let after = run(packets: 20)
        XCTAssertFalse(after.isEmpty, "frames must come out after a seek")
        XCTAssertGreaterThan(after[0], 0.6, "nothing from before the seek may come out afterwards")
        for (a, b) in zip(after, after.dropFirst()) { XCTAssertEqual(b - a, 0.02, accuracy: 0.0005) }
        // Seeking back repeatedly keeps working, and the report restarts its rate measurement.
        for target in [0.2, 1.5, 0.0] {
            try demuxer.seek(to: target)
            decoder.flush()
            XCTAssertFalse(run(packets: 12).isEmpty, "seek to \(target)")
        }
    }

    /// Output frame count at the end of a drain after a seek to the tail: nothing is lost in the graph.
    func testDrainAfterSeekToTheTailDeliversEverything() throws {
        let result = try decode(fixture("interlaced-mpeg2-tff.ts"), mode: .automatic, seekTo: 1.6)
        XCTAssertGreaterThan(result.frames.count, 0)
        XCTAssertEqual(result.frames.last?.pts ?? 0, 99 * 0.02, accuracy: 0.001, "the last field of the file must be delivered")
        XCTAssertEqual(result.frames.count % 2, 0, "whole frames only: both fields of every frame")
    }

    // MARK: - Tags and rotation

    func testTenBitHDRSurvivesTheStage() throws {
        let on = try decode(fixture("interlaced-h264-10bit-hdr.mkv"), mode: .automatic)
        let off = try decode(fixture("interlaced-h264-10bit-hdr.mkv"), mode: .off)
        XCTAssertTrue(on.decoder.deinterlaceReport.isActive)
        XCTAssertEqual(on.frames.count, off.frames.count * 2)
        for frame in on.frames {
            XCTAssertEqual(frame.format, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, "still P010")
            XCTAssertEqual(frame.attachments["transfer"], true)
            XCTAssertEqual(frame.attachments["primaries"], true)
            XCTAssertEqual(frame.attachments["matrix"], true)
        }
        // The light-level SEI rides on the first frame only (as decoded); it must come through the graph too.
        XCTAssertEqual(on.frames.first?.attachments["light"], true)
        XCTAssertEqual(off.frames.first?.attachments["light"], true)
        XCTAssertEqual(on.decoder.attachmentSummary, off.decoder.attachmentSummary)
        XCTAssertEqual(on.decoder.observedColor?.format, .hdr10)
        // No field attachments on deinterlaced frames; the undeinterlaced ones carry two fields.
        XCTAssertTrue(on.frames.allSatisfy { $0.fieldCount == nil })
        XCTAssertTrue(off.frames.allSatisfy { $0.fieldCount == 2 })
    }

    /// Hardware-decoded interlaced frames are copied out and deinterlaced without a crash, and still count as hardware decoding.
    func testHardwareDecodedInterlacedHEVC() throws {
        let result = try decode(fixture("interlaced-hevc.mkv"), mode: .automatic)
        let report = result.decoder.deinterlaceReport
        XCTAssertTrue(report.isActive)
        XCTAssertEqual(report.method, "bwdif (copied from VideoToolbox)")
        XCTAssertEqual(result.decoder.usesHardware, true)
        XCTAssertEqual(result.frames.count, report.interlacedFrames * 2)
        XCTAssertEqual(try XCTUnwrap(report.outputRate), 50, accuracy: 0.5)
    }

    func testRotationComposesWithDeinterlacing() throws {
        let on = try decode(fixture("interlaced-mpeg2-rotated.mkv"), mode: .automatic)
        let flat = try decode(fixture("interlaced-mpeg2-rotated.mkv"), mode: .automatic, applyRotation: false)
        XCTAssertEqual(flat.frames.first?.width, 352)
        XCTAssertEqual(on.frames.first?.width, 288, "turned upright")
        XCTAssertEqual(on.frames.first?.height, 352)
        XCTAssertEqual(on.frames.count, 50, "25 interlaced frames make 50 field frames")
        XCTAssertTrue(on.decoder.deinterlaceReport.isActive)
    }

    func testThumbnailsAndSavedFramesAreDeinterlaced() throws {
        let generator = FFmpegFrameGenerator(url: fixture("interlaced-mpeg2-tff.ts"))
        let frame = try generator.frame(FrameRequest(seconds: 1.0, maxDimension: nil, exact: true))
        XCTAssertGreaterThan(frame.image.width, 0)
        let combed = try decodeCombing(of: frame.image)
        let progressive = FFmpegFrameGenerator(url: fixture("progressive-tagged-interlaced.mkv"))
        let reference = try decodeCombing(of: try progressive.frame(FrameRequest(seconds: 1.0, maxDimension: nil, exact: true)).image)
        XCTAssertLessThan(combed, max(reference * 2, 0.3), "a saved frame must not be combed (\(combed)% vs progressive \(reference)%)")
    }

    private func decodeCombing(of image: CGImage) throws -> Double {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let base = CVPixelBufferGetBaseAddress(pixels)!
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        func green(_ x: Int, _ y: Int) -> Int { Int(base.load(fromByteOffset: y * stride + x * 4 + 1, as: UInt8.self)) }
        var teeth = 0
        for y in 1..<(image.height - 1) {
            for x in 0..<image.width {
                let a = green(x, y - 1), h = green(x, y), b = green(x, y + 1)
                if (h - a > 12 && h - b > 12) || (a - h > 12 && b - h > 12) { teeth += 1 }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return 100 * Double(teeth) / Double(image.width * (image.height - 2))
    }

    // MARK: - Engine integration

    private final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The statistics overlay's row, pause/step/seek and the end of file, through the real engine.
    func testEngineReportsDeinterlacingAndStepsByField() throws {
        let events = Events()
        let engine = try HybridEngine(url: fixture("interlaced-mpeg2-bff.mkv"), options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 4 }
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, 4)
        engine.play()
        spin(5) { engine.currentTime > 0.5 }
        let row = try XCTUnwrap(engine.statistics().deinterlacing)
        XCTAssertTrue(row.hasPrefix("On · bwdif · 50.0"), row)
        XCTAssertTrue(row.hasSuffix("fields/s · bottom field first"), row)
        // Frame step moves one field (0.02 s), not one frame: from wherever in a field the clock stopped to the beginning of the next one, then field by field.
        // (This asked for 0.02 s from the place of the pause, which may be anywhere in the field: right only while the pause came early in it.)
        engine.pause()
        spin(0.3)
        let before = engine.currentTime
        engine.stepFrame(forward: true)
        spin(0.3)
        let field = ((before + 0.000_001) / 0.02).rounded(.down) * 0.02
        XCTAssertEqual(engine.currentTime, field + 0.02, accuracy: 0.0015, "from \(before)")
        engine.stepFrame(forward: true)
        spin(0.3)
        XCTAssertEqual(engine.currentTime, field + 0.04, accuracy: 0.0015, "from \(before)")
        // Seek while paused, then play to the end.
        engine.seek(to: 1.2)
        spin(3) { engine.firstFrameSpan.map { $0.start <= 1.2 && $0.end > 1.2 } ?? false }
        let span = try XCTUnwrap(engine.firstFrameSpan)
        XCTAssertLessThanOrEqual(span.start, 1.2 + 0.001)
        XCTAssertGreaterThan(span.end, 1.2)
        engine.play()
        spin(6) { events.reachedEnd }
        XCTAssertTrue(events.reachedEnd, "end of file must still be reached")
        XCTAssertEqual(engine.statistics().droppedFrames ?? 0, 0)
        engine.shutdown()
    }

    func testEngineReportsProgressiveForAProgressiveFile() throws {
        let engine = try HybridEngine(url: fixture("progressive-tagged-interlaced.mkv"), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 4 }
        XCTAssertEqual(engine.statistics().deinterlacing, "Off (progressive frames in a stream tagged interlaced)")
        engine.shutdown()
    }

    func testReportSummaries() {
        var report = DeinterlaceReport()
        XCTAssertEqual(report.summary, "Waiting for the first frame")
        report.decodedFrames = 10
        XCTAssertEqual(report.summary, "Off (progressive)")
        report.mode = .off
        XCTAssertEqual(report.summary, "Off (disabled)")
        report.mode = .automatic
        report.failed = true
        XCTAssertTrue(report.summary.hasPrefix("Unavailable"))
        report.failed = false
        report.method = "bwdif"
        report.interlacedFrames = 10; report.deinterlacedFrames = 10; report.topFieldFirstFrames = 10
        report.outputFrames = 20; report.spanFrames = 20; report.spanStart = 0; report.spanEnd = 19 / 59.94
        XCTAssertEqual(report.summary, "On · bwdif · 59.94 fields/s · top field first")
        report.decodedFrames = 40
        XCTAssertTrue(report.summary.hasSuffix("25% of frames interlaced"), report.summary)
    }
}
