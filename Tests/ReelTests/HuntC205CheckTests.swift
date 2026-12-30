import AVFoundation
import CoreImage
import XCTest
@testable import Reel

/// From the check of lane C205: Save Frame after Next Frame, "at most N a second" on a recording that names no rate, and films whose average is known.
@MainActor
final class HuntC205CheckTests: XCTestCase {
    private var scratch: URL!
    private var windows: [NSWindow] = []
    override func setUpWithError() throws { scratch = try X5.scratch("c205check") }
    override func tearDownWithError() throws {
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = []
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Save Frame after Next Frame

    /// Every picture carries its number: ten blocks of 32 columns in its top 40 lines, black or white.
    private func film(_ name: String, rate: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(rate):duration=4",
                       "-vf", "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'",
                       "-c:v", "libx264", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    private static let images = CIContext()
    private func number(_ image: CGImage) throws -> Int {
        let w = 320, h = 180
        var px = [UInt8](repeating: 0, count: w * h * 4)
        try px.withUnsafeMutableBytes { raw in
            let c = try XCTUnwrap(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (0..<10).reduce(0) { $0 | (px[(18 * w + $1 * 32 + 16) * 4] > 128 ? 1 << $1 : 0) }
    }

    /// The number of the picture the layer shows, nil when it does not say.
    private func shown(_ e: HybridEngine) throws -> Int? {
        guard let buffer = e.displayLayer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        return try Self.images.createCGImage(image, from: image.extent).map(number)
    }

    private func paused(_ url: URL, inWindow: Bool) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.volume = 0
        if inWindow {   // the layer tells its picture only in a window
            let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView?.wantsLayer = true
            e.layer.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
            window.contentView?.layer?.addSublayer(e.layer)
            window.orderBack(nil)
            windows.append(window)
        }
        e.load()
        K6.spin(8) { e.diagnostics.videoFrames > 0 }
        K6.spin(0.5)
        return e
    }

    /// The window itself says which picture stands there: three steps from the start of the film, then Save Frame.
    func testTheFrameSavedAfterNextFrameIsTheOneInTheWindow() throws {
        for (name, rate) in [("a.mp4", "24000/1001"), ("a.ts", "24000/1001"), ("a.mkv", "24000/1001"), ("b.ts", "60000/1001"), ("c.mkv", "25")] {
            let url = try film(name, rate: rate)
            let e = try paused(url, inWindow: true)
            defer { e.shutdown() }
            for step in 1...3 {
                e.stepFrame(forward: true)
                K6.spin(0.4)
                let there = try XCTUnwrap(try shown(e), "\(name): the layer shows nothing")
                let made = try FFmpegFrameGenerator(url: url).frame(FrameRequest(seconds: e.currentTime, exact: true))
                XCTAssertEqual(try number(made.image), there, "\(name) at \(rate), step \(step), clock \(e.currentTime)")
            }
        }
    }

    /// The same by the clock (the layer shows the last picture that begins at or before it), for more steps, forward and back.
    func testTheFrameSavedAfterManyStepsIsTheOneOfTheClock() throws {
        for rate in ["24000/1001", "25", "30000/1001", "60000/1001"] {
            for ext in ["mkv", "mp4", "ts"] {
                let url = try film("p.\(ext)", rate: rate)
                let d = try Demuxer(url: url), v = try XCTUnwrap(d.info.primaryVideo?.index)
                let zero = CMTime(seconds: d.startOffsetSeconds, preferredTimescale: 90_000)
                var all: [CMTime] = []
                while case .packet(let p) = d.readPacket() { if p.streamIndex == v { all.append(FFmpeg.cmTime(p.pts, d.timeBase(v)) - zero) } }
                all.sort()
                let e = try paused(url, inWindow: true)   // (without a window the layer takes no more pictures and Next Frame ends early)
                defer { e.shutdown() }
                let generator = FFmpegFrameGenerator(url: url)
                for (start, forward) in [(0.0, true), (1.0, false)] {
                    if start > 0 { e.seek(to: start); K6.spin(4) { e.lastSeekFirstFrameMs != nil } }
                    var wrong = 0
                    for _ in 0..<20 {
                        e.stepFrame(forward: forward)
                        K6.spin(3) { !e.isSeekWaitingForItsPicture }
                        K6.spin(0.05)   // (until the step has landed the time told is an estimate, up to a millisecond beside the picture)
                        let place = e.currentTime
                        let wanted = all.lastIndex { $0.seconds <= place + 0.0000001 } ?? 0
                        if try number(generator.frame(FrameRequest(seconds: place, exact: true)).image) != wanted { wrong += 1 }
                    }
                    print("C205 \(rate) \(ext) \(forward ? "forward from the start" : "back from \(start)"): \(wrong) of 20 wrong")
                    XCTAssertEqual(wrong, 0, "\(rate) \(ext), \(forward ? "forward" : "back")")
                }
            }
        }
    }

    /// An HDR film plays in the system's player, and Save Frame decodes it with FFmpeg: the picture saved is the one the system has at its place.
    func testTheFrameSavedFromAnHDRFilmAfterNextFrame() throws {
        for rate in ["24000/1001", "25", "60000/1001"] {
            let plain = try film("plain.mp4", rate: rate), url = scratch.appendingPathComponent("hdr.mp4")
            try X5.ffmpeg(["-i", plain.path, "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
                           "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:bframes=3:keyint=48:log-level=error", "-y", url.path])
            let item = AVPlayerItem(url: url), player = AVPlayer(playerItem: item)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            item.add(output)   // (a player that shows its pictures nowhere steps by a quarter of a second)
            K6.spin(8) { item.status == .readyToPlay }
            let generator = FFmpegFrameGenerator(url: url), length = rate == "25" ? 0.04 : rate == "24000/1001" ? 1001.0 / 24_000 : 1001.0 / 60_000
            var moved = 0
            for from in [0.0, 1.0, 2.013] {
                var landed = false
                player.seek(to: CMTime(seconds: from, preferredTimescale: 90_000), toleranceBefore: .zero, toleranceAfter: .zero) { _ in landed = true }
                K6.spin(8) { landed }
                var last = -1
                for step in 1...12 {
                    item.step(byCount: 1)
                    var buffer: CVPixelBuffer?
                    // The player moves on its own time, and its output hands out the picture before while the next is on its way: the place is read first,
                    // and only the picture whose own time is that of the place counts.
                    var place = CMTime.zero
                    K6.spin(4) {
                        var its = CMTime.invalid
                        place = item.currentTime()
                        buffer = output.copyPixelBuffer(forItemTime: place, itemTimeForDisplay: &its)
                        if its.isNumeric, its.seconds > place.seconds - length + 0.001 { return buffer != nil }
                        buffer = nil
                        return false
                    }
                    let image = CIImage(cvPixelBuffer: try XCTUnwrap(buffer, "\(rate) from \(from), step \(step)"))
                    let there = try number(try XCTUnwrap(Self.images.createCGImage(image, from: image.extent)))
                    let made = try generator.frame(FrameRequest(seconds: place.seconds, exact: true))
                    if step < 3 { print("C205 HDR \(rate) from \(from), step \(step): player at \(place.value)/\(place.timescale), system's picture \(there), saved \(try number(made.image)) of \(made.time ?? -1)") }
                    XCTAssertEqual(try number(made.image), there, "\(rate) from \(from), step \(step), player at \(place.seconds)")
                    if there == last + 1 { moved += 1 }
                    last = there
                }
            }
            XCTAssertGreaterThan(moved, 30, "\(rate): the player does not step picture by picture")
        }
    }

    // MARK: films without a rate, or with one only their average tells

    /// 60 pictures a second as a browser writes them: uneven, in milliseconds, no rate and no picture length named.
    private func browser() throws -> URL {
        let made = scratch.appendingPathComponent("made.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=60:duration=6", "-vf", "settb=1/1000,setpts='floor(N*1000/60+random(1)*7)'", "-fps_mode", "passthrough", "-enc_time_base", "1/1000",
                       "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-y", made.path])
        let file = try AdvO1Case.MKV(made)
        var bytes = file.data
        for tracks in file.all(0x1654_AE6B) { for t in file.kids(tracks) { for n in file.kids(t) where n.id == 0x23E383 {
            bytes[n.at] = 0xEC; bytes[n.at + 1] = 0x80 | UInt8(n.end - n.at - 2); for i in n.at + 2..<n.end { bytes[i] = 0 }
        } } }
        let url = scratch.appendingPathComponent("browser.mkv")
        try Data(bytes).write(to: url)
        return url
    }

    func testAtMostThirtyASecondHoldsForARecordingWithoutARate() throws {
        let url = try browser()
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(try XCTUnwrap(info.primaryVideo).frameRate, 0, "the file names a rate after all")
        var request = ConvertRequest(source: url, destination: scratch.appendingPathComponent("out.mp4"), preset: .appleHEVC)
        request.maxFrameRate = 30
        var plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        for i in plan.tracks.indices { if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = "libx264"; v.tenBit = false; plan.tracks[i].action = .encodeVideo(v) } }
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        XCTAssertEqual(try K15.packets(result.url, "v:0").count, 180, accuracy: 4, "at most 30 a second for 6 s")
    }

    /// A screen of 120 a second recorded in milliseconds: FFmpeg guesses 1000, the file's average says 120.
    func testAnAverageThatIsKnownIsTheRate() throws {
        let url = scratch.appendingPathComponent("ms120.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=120:duration=3", "-vf", "settb=1/1000,setpts='floor(N*1000/120+random(1)*4)'", "-fps_mode", "passthrough", "-enc_time_base", "1/1000",
                       "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-video_track_timescale", "1000", "-y", url.path])
        let video = try XCTUnwrap(MediaProbe.probe(url).primaryVideo)
        XCTAssertEqual(video.frameRate, 120, accuracy: 1)
        XCTAssertFalse(try XCTUnwrap(CastReceiverProfile.profile(model: "Chromecast")).h264.takes(video), "120 a second goes to a Chromecast that takes 60")
    }
}
