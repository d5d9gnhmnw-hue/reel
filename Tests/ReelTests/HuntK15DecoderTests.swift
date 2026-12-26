import AppKit
import CFFmpeg
import Foundation
import XCTest
@testable import Reel

/// Lane K15: what a file with damaged pictures says about itself once it is made, and what a whole one does not say.
final class HuntK15DecoderTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("k15-decoder") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// Every picture of a file through the decoder Convert and the GIF share. `clock` can move the time of a packet.
    private func decode(_ url: URL, clock: (Int) -> Int64 = { _ in 0 }) throws -> (times: [Int64], leftOut: Bool, hardware: Bool, inVideoMemory: Int) {
        let demuxer = try Demuxer(url: url, sharesNetworkSession: false)
        let index = Int(av_find_best_stream(demuxer.context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)), stream = demuxer.stream(index)
        let codec = try XCTUnwrap(avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id))
        let decoder = try ExportPictureDecoder(codec, stream: stream, interrupt: IOInterruptToken())
        var times: [Int64] = [], inVideoMemory = 0
        func use(_ f: UnsafeMutablePointer<AVFrame>) { times.append(f.pointee.pts); if f.pointee.hw_frames_ctx != nil { inVideoMemory += 1 } }
        var n = 0
        while case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == index else { continue }
            if clock(n) != 0 { packet.pointer.pointee.pts += clock(n); packet.pointer.pointee.dts = REEL_AV_NOPTS_VALUE }
            n += 1
            try decoder.send(packet.pointer, use)
        }
        try decoder.send(nil, use)
        return (times, decoder.leftOut, decoder.isHardware, inVideoMemory)
    }

    func testDamageIsSaidAndAWholeFileSaysNothing() throws {
        let whole = scratch.appendingPathComponent("whole.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=6", "-c:v", "libx264", "-preset", "veryfast", "-g", "10", "-keyint_min", "10", "-sc_threshold", "0", "-bf", "0", "-pix_fmt", "yuv420p", "-y", whole.path])
        let good = try decode(whole)
        XCTAssertEqual(good.times.count, 150)
        XCTAssertFalse(good.leftOut)
        XCTAssertTrue(good.hardware)

        // One key picture is hit: the chip goes on by itself at the next one.
        let packets = try K15.packets(whole, "v:0")
        func hit(_ pictures: [Int], _ name: String) throws -> URL {
            var bytes = try Data(contentsOf: whole)
            for n in pictures { let at = packets[n].position + packets[n].size / 2; for i in 0..<300 { bytes[at + i] = UInt8((i * 73 + 19) & 0xFF) } }
            let url = scratch.appendingPathComponent(name)
            try bytes.write(to: url)
            return url
        }
        let one = try decode(try hit([50], "one.mkv"))
        XCTAssertTrue(one.leftOut)
        XCTAssertTrue(one.hardware)
        XCTAssertGreaterThan(one.times.count, 130)

        // The first key picture is hit: software does the film from its start and hides the damage. Nothing is missing, so nothing is said.
        let first = try decode(try hit([0], "first.mkv"))
        XCTAssertFalse(first.hardware, "the chip made nothing of the first picture")
        XCTAssertEqual(first.times.count, 150)
        XCTAssertFalse(first.leftOut)

        // A clock that starts over after the damage is no late picture: everything behind it still comes.
        let again = try decode(try hit([30], "again.mkv")) { $0 >= 100 ? -3000 : 0 }
        XCTAssertTrue(again.leftOut)
        XCTAssertEqual(again.times.suffix(50), good.times.suffix(50).map { $0 - 3000 })

        // Every key picture from the third second on: software goes on, and its pictures lie in video memory like the others.
        let many = try decode(try hit(Array(stride(from: 50, to: 150, by: 10)), "many.mkv"))
        XCTAssertTrue(many.leftOut)
        XCTAssertFalse(many.hardware, "the chip gave up")
        XCTAssertGreaterThan(many.times.count, 100, "50 before the damage, and what software makes of the last groups (a chip that works ahead is found out later)")
        XCTAssertEqual(many.inVideoMemory, many.times.count)
        XCTAssertEqual(many.times, many.times.sorted(), "no picture comes twice or out of order")
    }

    /// After a damaged HEVC picture the chip hands on one or two that it had held back, long after their turn: a picture from 0.6 s before flashed up in the new file.
    func testNoOldPictureComesAfterADamagedOne() throws {
        for open in [0, 1] {
            let whole = scratch.appendingPathComponent("late-\(open).mkv")
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=6", "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                           "-x265-params", "keyint=50:min-keyint=50:scenecut=0:bframes=4:open-gop=\(open):log-level=none", "-y", whole.path])
            let packets = try K15.packets(whole, "v:0"), good = try decode(whole)
            XCTAssertEqual(good.times.count, 150)
            XCTAssertEqual(good.times, good.times.sorted())
            for n in [36, 38, 40, 42, 44] {
                var bytes = try Data(contentsOf: whole)
                let p = packets[n]
                for i in 0..<min(200, p.size / 3) { bytes[p.position + p.size / 2 + i] = UInt8((i * 73 + 19) & 0xFF) }
                let hurt = scratch.appendingPathComponent("late-\(open)-\(n).mkv")
                try bytes.write(to: hurt)
                let made = try decode(hurt)
                let back = zip(made.times, made.times.dropFirst()).filter { $1 <= $0 }
                XCTAssertTrue(back.isEmpty, "open groups \(open), picture \(n) damaged: back in time \(back)")
                XCTAssertGreaterThan(made.times.count, 90, "open groups \(open), picture \(n) damaged: the rest is there")
            }
        }
    }

    /// The Conversions row shows two lines. A failed check takes the second, and the sentence was the third.
    @MainActor
    func testTheRowSaysItBesideAFailedCheck() async throws {
        let queue = ConversionQueue()
        queue.runner = { job, _ in   // nothing is converted: a film of another length stands in for the new file
            try FileManager.default.copyItem(at: X5.fixture("bands-sdr.mp4"), to: job.request.destination)
            var result = ConvertResult(url: job.request.destination, wallSeconds: 1, mediaSeconds: 123.4, bytes: 123_456_789_012, videoFrames: 30)
            result.leftOutPictures = true
            return result
        }
        let job = queue.enqueue(ConvertRequest(source: X5.fixture("cc-h264.ts"), destination: scratch.appendingPathComponent("row.mp4"), preset: .appleH264))
        let end = Date().addingTimeInterval(30)
        while !job.state.isFinal, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(job.state, .finished)
        XCTAssertFalse(job.failedChecks.isEmpty)
        let text = ConversionRow(job: job, queue: queue).statusText, lines = text.components(separatedBy: "\n")
        let line = try XCTUnwrap(lines.prefix(2).first { $0.contains("amaged pictures") }, "not in the two lines that show: \(text)")
        // The buttons and the margins of the row take 154 points.
        XCTAssertLessThan((line as NSString).size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .callout)]).width, ConversionsView.size.width - 154, line)
    }

    /// The GIF sheet shows two lines too, and a long file name filled both.
    @MainActor
    func testTheGIFSheetSaysItBeforeALongFileName() async throws {
        let whole = scratch.appendingPathComponent("sheet.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=3", "-c:v", "libx264", "-preset", "veryfast", "-g", "25", "-bf", "2", "-pix_fmt", "yuv420p", "-y", whole.path])
        let p = try K15.packets(whole, "v:0")[30]
        var bytes = try Data(contentsOf: whole)
        for i in 0..<40 { bytes[p.position + p.size / 2 + i] = UInt8((i * 73 + 19) & 0xFF) }
        try bytes.write(to: whole)
        let model = GifExportModel(source: whole, rangeStart: 0, rangeEnd: 3, aspect: 16.0 / 9)
        model.export(to: scratch.appendingPathComponent("A very long name for a small animated picture of a test film from a summer.gif"))
        let end = Date().addingTimeInterval(30)
        while model.isRunning, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        guard case .done(let text) = model.phase else { return XCTFail("\(model.phase)") }
        XCTAssertTrue(text.hasPrefix("Damaged pictures were left out."), text)
        XCTAssertTrue(text.contains("Saved A very long name"), text)
    }

    /// The GIF, the Conversions row and the command line say it from here.
    func testAGIFOfADamagedFileSaysSo() throws {
        let whole = scratch.appendingPathComponent("gif.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=3", "-c:v", "libx264", "-preset", "veryfast", "-g", "25", "-bf", "2", "-pix_fmt", "yuv420p", "-y", whole.path])
        var options = GifExporter.Options()
        options.width = 320; options.frameRate = 10; options.end = 3
        XCTAssertFalse(try GifExporter(source: whole, destination: scratch.appendingPathComponent("whole.gif"), options: options).run().leftOutPictures)
        let p = try K15.packets(whole, "v:0")[30]
        var bytes = try Data(contentsOf: whole)
        for i in 0..<40 { bytes[p.position + p.size / 2 + i] = UInt8((i * 73 + 19) & 0xFF) }
        let hurt = scratch.appendingPathComponent("hurt.mkv")
        try bytes.write(to: hurt)
        XCTAssertTrue(try GifExporter(source: hurt, destination: scratch.appendingPathComponent("hurt.gif"), options: options).run().leftOutPictures)
    }
}
