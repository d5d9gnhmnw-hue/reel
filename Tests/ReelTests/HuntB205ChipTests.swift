import XCTest
@testable import Reel

/// Lane B205: the one run with the chip's own encoder. Ten seconds of film, pictures from 0 to 2 s and from 8 to 10 s, streamed converted from 4 s.
final class HuntB205ChipTests: XCTestCase {
    func testTheChipsStreamFromAStillHasThePictureAtOnce() throws {
        let scratch = try X5.scratch("b205chip")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let film = scratch.appendingPathComponent("still.mkv"), out = scratch.appendingPathComponent("tv.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=10", "-vf", "select='lt(t,1.95)+gte(t,7.95)'", "-fps_mode", "vfr",
                       "-c:v", "libx264", "-bf", "0", "-g", "10", "-pix_fmt", "yuv420p", "-y", film.path])
        var plan = StreamPlan.make(info: try Demuxer(url: film).info)
        plan.video = .encode(codec: .h264, reason: "the test asks")
        let store = StreamStore()
        let producer = FileStreamProducer(url: film, plan: plan, store: store, startAt: 4, paced: false)
        producer.start()
        XCTAssertTrue(producer.waitUntilFinished(timeout: 40))
        XCTAssertNil(producer.stats.failure)
        var data = try XCTUnwrap(store.initializationData)
        for i in 0..<store.segmentCount { data.append(try XCTUnwrap(store.segment(i))) }
        try data.write(to: out)
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", out.path]
        p.standardOutput = pipe
        try p.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let shown = text.split(separator: "\n").compactMap { Double($0.split(separator: ",").first ?? "") }.sorted()
        print("B205 chip \(producer.stats.encoderName): \(shown.count) pictures, the first at \(shown.first ?? -1), the second at \(shown.dropFirst().first ?? -1)")
        XCTAssertEqual(producer.stats.encoderName, "h264_videotoolbox")
        XCTAssertEqual(shown.count, 21)
        XCTAssertEqual(shown.first ?? 99, 0.1, accuracy: 0.05)
        XCTAssertEqual(shown.dropFirst().first ?? 99, 4.1, accuracy: 0.05)
    }
}
