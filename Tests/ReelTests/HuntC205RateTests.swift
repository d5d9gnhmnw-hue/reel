import XCTest
@testable import Reel

/// Lane C205: a browser's own recording states neither a rate nor a picture length (FFmpeg then says 1000 a second); that is no rate. A real high rate is one.
@MainActor
final class HuntC205RateTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("c205rate") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// A recording as a browser writes it: uneven times in milliseconds, the track's stated picture length taken out.
    private func browser(codec: [String] = ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "500k"], name: String = "browser.webm") throws -> URL {
        let made = scratch.appendingPathComponent("made-" + name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=6", "-vf", "settb=1/1000,setpts='floor(N*1000/30+random(1)*14)'", "-fps_mode", "passthrough", "-enc_time_base", "1/1000"]
                      + codec + ["-y", made.path])
        let file = try AdvO1Case.MKV(made)
        var bytes = file.data
        for tracks in file.all(0x1654_AE6B) { for t in file.kids(tracks) { for n in file.kids(t) where n.id == 0x23E383 {
            bytes[n.at] = 0xEC; bytes[n.at + 1] = 0x80 | UInt8(n.end - n.at - 2); for i in n.at + 2..<n.end { bytes[i] = 0 }
        } } }
        let url = scratch.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func times(_ url: URL) throws -> [Double] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(whereSeparator: { ",\n".contains($0) }).compactMap { Double($0) }.sorted()
    }

    func testARecordingThatStatesNoRateHasNone() throws {
        for (name, codec) in [("browser.webm", ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8"]), ("browser.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"])] {
            let url = try browser(codec: codec, name: name)
            let video = try XCTUnwrap(MediaProbe.probe(url).primaryVideo)
            let demuxer = try Demuxer(url: url, interrupt: IOInterruptToken())
            print("C205 \(name): rate \(video.frameRate), steady \(video.steadyFrameRate), demuxer \(demuxer.averageFrameRate(video.index))")
            XCTAssertLessThanOrEqual(video.frameRate, 240, name)
            XCTAssertLessThanOrEqual(demuxer.averageFrameRate(video.index), 240, name)
        }
    }

    func testRealHighRatesStay() throws {
        for rate in [24, 120, 240, 480, 960] {
            for (ext, codec) in [("mp4", ["-c:v", "libx264", "-preset", "ultrafast"]), ("mkv", ["-c:v", "libx264", "-preset", "ultrafast"])] {
                let url = scratch.appendingPathComponent("r\(rate).\(ext)")
                try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=\(rate):duration=1"] + codec + ["-pix_fmt", "yuv420p", "-y", url.path])
                let video = try XCTUnwrap(MediaProbe.probe(url).primaryVideo)
                let demuxer = try Demuxer(url: url, interrupt: IOInterruptToken())
                XCTAssertEqual(video.frameRate, Double(rate), accuracy: 0.5, "\(rate) \(ext)")
                XCTAssertEqual(demuxer.averageFrameRate(video.index), Double(rate), accuracy: 0.5, "\(rate) \(ext)")
            }
        }
    }

    func testNextFrameGoesToTheNextPicture() throws {
        let url = try browser()
        let stated = try times(url), first = stated.first ?? 0
        let all = stated.map { $0 - first }   // (the clock begins with the film's first picture)
        // In a window: a layer without one takes no more pictures while the clock stands, and Next Frame then ends at the few it has.
        var windows: [NSWindow] = []
        defer { windows.forEach { $0.close() } }
        let e = try N205.open(url, windows: &windows)
        defer { e.shutdown() }
        e.seek(to: 1)
        K6.spin(8) { e.firstFrameSpan != nil && e.lastSeekFirstFrameMs != nil }
        let from = all.lastIndex { $0 <= e.currentTime + 0.0006 } ?? 0
        for _ in 0..<20 { e.stepFrame(forward: true); K6.spin(0.005) }
        K6.spin(3) { all.lastIndex { $0 <= e.currentTime + 0.0006 } == from + 20 }
        K6.spin(0.3)
        let to = all.lastIndex { $0 <= e.currentTime + 0.0006 } ?? 0
        print("C205 step: 20 presses moved \(to - from) pictures")
        XCTAssertEqual(to - from, 20, "one picture a press")
    }

    func testTheSizeShownIsOfTheRightOrder() throws {
        let url = try browser()
        let info = try MediaProbe.probe(url)
        let request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("e.mp4"), preset: .appleHEVC)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        print("C205 estimate: \(plan.estimatedBytes / 1000) kB for \(info.duration) s, rate \(info.primaryVideo?.frameRate ?? 0)")
        XCTAssertLessThan(plan.estimatedBytes, 300_000)
    }

    /// The check after converting, with libx264 in the place of the chip's encoder.
    func testTheConvertedRecordingPassesItsLengthCheck() throws {
        let url = try browser(codec: ["-c:v", "ffv1", "-pix_fmt", "yuv420p"], name: "browser.mkv")
        let info = try MediaProbe.probe(url)
        let request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("e.mp4"), preset: .appleHEVC)
        var plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        for i in plan.tracks.indices { if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = "libx264"; v.tenBit = false; plan.tracks[i].action = .encodeVideo(v) } }
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        let failed = ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds)
            .filter { !$0.passed && $0.name != "Picture codec" && $0.name != "HEVC tag" }.map { "\($0.name): \($0.detail)" }
        print("C205 converted: failed \(failed)")
        XCTAssertEqual(failed, [])
    }
}
