import AppKit
import AVFoundation
import CFFmpeg
import CryptoKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane J206: less to decode before the picture of a jump, no wait behind the end of the sound, no flashing spinner. Every film is made here.
@MainActor
final class HuntJ206Tests: XCTestCase {
    private var scratch: URL!
    private var stages: [W205.Stage] = []
    override func setUpWithError() throws { scratch = try X5.scratch("j206") }
    override func tearDownWithError() throws {
        stages.forEach { $0.close() }; stages = []
        try? FileManager.default.removeItem(at: scratch)
    }
    private func stage(_ prepare: (PlayerModel, Preferences) -> Void = { _, _ in }) -> W205.Stage { let s = W205.Stage(prepare); stages.append(s); return s }

    /// Every picture carries its number.
    private static let numbered = "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'"

    /// 25 pictures a second, 10 s between key pictures, B-pictures that nothing is made from.
    private static let h264 = ["-c:v", "libx264", "-preset", "veryfast", "-bf", "3", "-g", "250", "-keyint_min", "250", "-sc_threshold", "0"]
    private static func hevc(_ more: String = "") -> [String] {
        ["-c:v", "libx265", "-preset", "veryfast", "-tag:v", "hvc1", "-x265-params", "log-level=error:keyint=250:min-keyint=250:scenecut=0:bframes=4" + more]
    }

    private func film(_ name: String, seconds: Int = 30, soundFor: Int? = nil, soundFrom: Double = 0, size: String = "320x180", video: [String] = h264,
                      filter: String = numbered, pixels: String = "yuv420p", audio: [String] = ["-c:a", "aac"]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        var inputs = ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=25:duration=\(seconds)"]
        inputs += (soundFrom > 0 ? ["-itsoffset", "\(soundFrom)"] : []) + ["-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(soundFor ?? seconds)"]
        try X5.ffmpeg(inputs + ["-map", "0:v", "-map", "1:a", "-vf", filter] + video + ["-pix_fmt", pixels] + audio + ["-y", url.path])
        return url
    }

    // MARK: the pictures a jump leaves out

    private struct Decoded { var pictures: [Double: Data] = [:]; var count = 0; var leftOut = 0; var refused = 0; var hardware = 0; var software = 0 }

    /// The whole file through one decoder, as a run beginning at `place` decodes it; every picture from the place on by its time.
    private func decode(_ url: URL, place: Double, leaveOut: Bool, hardware: Bool = true) throws -> Decoded {
        let demuxer = try Demuxer(url: url), v = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        demuxer.setActiveStreams([v])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v), timeBase: demuxer.timeBase(v), frameRate: demuxer.averageFrameRate(v),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, hardware: hardware)
        var unseen = UnseenPictures(place: place), all = Decoded()
        func drain() {
            while case .frame(let output) = decoder.receive() {
                all.count += 1
                let at = output.presentationTime.seconds
                if at >= place - 0.001, let buffer = CMSampleBufferGetImageBuffer(output.sampleBuffer) { all.pictures[(at * 1000).rounded()] = Self.digest(buffer) }
            }
        }
        func send(_ packet: Packet?) {
            var sent = decoder.send(packet), attempts = 0
            while sent == REEL_AVERROR_EAGAIN, attempts < 64 { drain(); sent = decoder.send(packet); attempts += 1 }
            if sent < 0 { all.refused += 1 }
            drain()
        }
        while case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == v else { continue }   // (one packet of sound comes through from the probing)
            if leaveOut, decoder.leaveOutNextIfUnused(decoder.presentationTime(of: packet).map { unseen.holds($0.seconds) } ?? false) { all.leftOut += 1 }
            send(packet)
        }
        send(nil)
        all.hardware = decoder.hardwareFrames; all.software = decoder.softwareFrames
        return all
    }

    private static func digest(_ buffer: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var hash = SHA256()
        for plane in 0..<max(1, CVPixelBufferGetPlaneCount(buffer)) {
            let planar = CVPixelBufferIsPlanar(buffer)
            let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane)! : CVPixelBufferGetBaseAddress(buffer)!
            let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer)
            let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
            let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
            let bytes = min(stride, width * (planar && plane > 0 ? 2 : 1) * (CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? 2 : 1))
            for row in 0..<height { hash.update(bufferPointer: UnsafeRawBufferPointer(start: base + row * stride, count: bytes)) }
        }
        return Data(hash.finalize())
    }

    /// Both ways, and every picture from the place on the same. Returns how many packets were left out.
    @discardableResult private func same(_ url: URL, place: Double, hardware: Bool = true, expectsChip: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let whole = try decode(url, place: place, leaveOut: false, hardware: hardware), short = try decode(url, place: place, leaveOut: true, hardware: hardware)
        let different = whole.pictures.keys.filter { whole.pictures[$0] != short.pictures[$0] }.count
        print("J206 \(url.lastPathComponent) from \(place): decoded \(whole.count), with pictures left out \(short.count) (told so for \(short.leftOut)); "
              + "from the place on \(whole.pictures.count) and \(short.pictures.count) pictures, different \(different); refused \(whole.refused)/\(short.refused); "
              + "hardware \(short.hardware), software \(short.software)")
        XCTAssertGreaterThan(whole.pictures.count, 100, "no pictures to compare", file: file, line: line)
        XCTAssertEqual(short.pictures.count, whole.pictures.count, file: file, line: line)
        XCTAssertEqual(different, 0, "pictures after the place differ", file: file, line: line)
        XCTAssertEqual(short.refused, whole.refused, file: file, line: line)
        XCTAssertEqual(short.software > 0, whole.software > 0, "another decoder", file: file, line: line)
        if hardware, expectsChip { XCTAssertEqual(whole.software + short.software, 0, "the chip was to decode this", file: file, line: line) }
        return whole.count - short.count
    }

    func testPicturesAfterAJumpAreTheSameH264() throws {
        let url = try film("h264.mkv", size: "640x360")
        for place in [9.0, 19, 25.5] { XCTAssertGreaterThan(try same(url, place: place), 50) }
        XCTAssertGreaterThan(try same(url, place: 19, hardware: false), 50)
    }

    func testPicturesAfterAJumpAreTheSameHEVC() throws {
        let url = try film("hevc.mkv", size: "640x360", video: Self.hevc())
        for place in [9.0, 19, 25.5] { XCTAssertGreaterThan(try same(url, place: place), 50) }
        XCTAssertGreaterThan(try same(url, place: 19, hardware: false), 50)
        let open = try film("open.ts", size: "640x360", video: Self.hevc(":open-gop=1"))
        try same(open, place: 19)
        let ten = try film("ten.mp4", size: "640x360", video: Self.hevc(), pixels: "yuv420p10le")
        XCTAssertGreaterThan(try same(ten, place: 19), 50)
    }

    /// In temporal layers the "nothing is made from it" mark only speaks for a picture's own layer: nothing is left out.
    func testHEVCInTemporalLayersKeepsEveryPicture() throws {
        for (name, layers) in [("layers2.mkv", ":temporal-layers=2"), ("layers3.mkv", ":temporal-layers=3:b-pyramid=1"), ("layers.ts", ":temporal-layers=3")] {
            let url = try film(name, video: Self.hevc(layers))
            XCTAssertEqual(try same(url, place: 19), 0, name)
        }
    }

    /// What field pictures, two-layer films and codecs without a mark are left with: every picture.
    func testOtherFilmsKeepEveryPicture() throws {
        let interlaced = try film("fields.ts", video: ["-c:v", "libx264", "-preset", "veryfast", "-bf", "3", "-g", "250", "-flags", "+ilme+ildct", "-x264-params", "tff=1"])
        XCTAssertEqual(try same(interlaced, place: 19, expectsChip: false), 0)
        let mpeg2 = try film("old.ts", video: ["-c:v", "mpeg2video", "-bf", "2", "-g", "50", "-q:v", "3"], audio: ["-c:a", "mp2"])
        XCTAssertEqual(try same(mpeg2, place: 19, expectsChip: false), 0)
        let vp9 = try film("vp9.webm", video: ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-g", "250", "-b:v", "500k"], audio: ["-c:a", "libopus"])
        XCTAssertEqual(try same(vp9, place: 19), 0)
    }

    func testTemporalLayersAreReadFromTheParameterSets() {
        func box(_ second: UInt8) -> [UInt8] { [1] + [UInt8](repeating: 0, count: 21) + [1, 0x21, 0, 1, 0, 4, 0x42, 0x01, second, 0x60] }
        XCTAssertTrue(VideoDecoder.hevcHasOneLayer(box(0x01)))
        XCTAssertFalse(VideoDecoder.hevcHasOneLayer(box(0x05)))
        XCTAssertTrue(VideoDecoder.hevcHasOneLayer([0, 0, 0, 1, 0x42, 0x01, 0x01, 0x60, 0, 0, 1, 0x44, 0x01, 0xC0]))
        XCTAssertFalse(VideoDecoder.hevcHasOneLayer([0, 0, 0, 1, 0x42, 0x01, 0x03, 0x60]))
        XCTAssertFalse(VideoDecoder.hevcHasOneLayer([]))
        XCTAssertFalse(VideoDecoder.hevcHasOneLayer(Array(box(0x01).dropLast(3))), "a box cut short")
    }

    func testAPictureIsUnseenOnlyWellBeforeThePlace() {
        var unseen = UnseenPictures(place: 10)
        XCTAssertFalse(unseen.holds(0))
        XCTAssertFalse(unseen.holds(0.12))
        XCTAssertTrue(unseen.holds(0.04))
        XCTAssertFalse(unseen.holds(8.0))
        XCTAssertTrue(unseen.holds(7.9))
        XCTAssertFalse(unseen.holds(9.2))
        XCTAssertFalse(unseen.holds(9.1), "within a second of the place")
        XCTAssertFalse(unseen.holds(30))
        XCTAssertFalse(unseen.holds(9.0), "later than the place is not read before it")
    }

    private func decodedSoFar(_ s: W205.Stage) -> Int {
        (Mirror(reflecting: s.engine!).children.first { $0.label == "videoDecoder" }!.value as! VideoDecoder?)!.decodedFrames
    }

    /// W206 finding 3: a jump decoded every picture from the key picture on, also those nobody will see and nothing is made from.
    func testAJumpDoesNotDecodePicturesNobodySees() throws {
        for video in [Self.h264, Self.hevc()] {
            let url = try film(video == Self.h264 ? "a.mkv" : "b.mkv", video: video)
            let s = stage()
            s.open(url, autoplay: false)
            s.model.seek(to: 11); s.watch(1)
            let before = decodedSoFar(s)
            s.model.seek(to: 19); s.watch(1.5)
            let decoded = decodedSoFar(s) - before
            print("J206 a jump to 9 s after a key picture (225 pictures) decoded \(decoded), \(url.lastPathComponent)")
            XCTAssertLessThan(decoded, 200)
            XCTAssertEqual(s.shown, 475)
            XCTAssertNil(s.engine!.statistics().damageSkipped)
        }
    }

    /// The window after many jumps, and then Previous Frame pressed faster than it is served, past the second that is decoded in full.
    func testStepsBackAfterAJumpGoPictureByPicture() throws {
        for (name, video) in [("h.mkv", Self.h264), ("x.mkv", Self.hevc())] {
            let url = try film(name, video: video)
            let s = stage()
            s.open(url, autoplay: false)
            for place in [19.0, 4.2, 27.0, 9.96, 19.0] {
                s.model.seek(to: place); s.watch(3) { s.shown == Int((place * 25).rounded(.down)) }
                XCTAssertEqual(s.shown, Int((place * 25).rounded(.down)), "\(name), jump to \(place)")
            }
            for _ in 0..<40 { s.model.stepFrame(forward: false) }
            s.watch(6) { s.shown == 435 }
            s.watch(0.5)
            XCTAssertEqual(s.shown, 435, "\(name): 40 presses of Previous Frame")
            for _ in 0..<10 { s.model.stepFrame(forward: false); s.watch(0.4) }
            XCTAssertEqual(s.shown, 425, "\(name): then 10 single ones")
        }
    }

    // MARK: the end of the sound

    private func jumps(_ url: URL, _ places: [Double], autoplay: Bool = true) -> [Double] {
        let s = stage()
        s.open(url, autoplay: autoplay)
        return places.map { t in
            let began = Date()
            s.model.seek(to: t); s.watch(5) { s.engine!.clockRate > 0 && s.engine!.currentTime > t + 0.01 && s.engine!.currentTime < t + 2 }
            let took = Date().timeIntervalSince(began)
            s.watch(0.4)
            return took
        }
    }

    /// W206 finding 6: where the sound track has ended (or has not begun) every jump waited for sound that never comes.
    func testAJumpWhereTheFileHasNoSoundGoesOnAtOnce() throws {
        let short = try film("shortsound.mkv", seconds: 60, soundFor: 6)
        let late = try film("latesound.mkv", seconds: 60, soundFor: 20, soundFrom: 40)
        let a = jumps(short, [3, 12, 30, 45]), b = jumps(late, [3, 12, 30, 45])
        print("J206 from the jump until it plays: sound ends at 6 s \(a.map { String(format: "%.2f", $0) }), sound begins at 40 s \(b.map { String(format: "%.2f", $0) })")
        XCTAssertEqual((a + b).filter { $0 > 1.2 }.count, 0)
    }

    /// A hole in the sound at the very place, and one that ends just after it: the sound behind the hole is all handed over, in its place.
    func testSoundAfterAHoleAtThePlaceArrives() throws {
        for (name, audio) in [("aac.mkv", ["-c:a", "aac"]), ("ac3.mkv", ["-c:a", "ac3"])] {
            let whole = try film("whole-" + name, audio: audio), url = scratch.appendingPathComponent(name)
            try X5.ffmpeg(["-i", whole.path, "-c", "copy", "-bsf:a", "noise=amount=0:drop='between(pts*tb,9.9,10.9)+between(pts*tb,19.9,20.35)'", "-y", url.path])
            for delay in [0.0, 0.3, -0.3] {
                let s = stage()
                s.open(url, autoplay: true)
                s.model.setAudioDelay(delay); s.watch(0.5)
                for t in [10.0, 20.0, 5.0] {
                    s.model.seek(to: t + delay); s.watch(5) { s.engine!.clockRate > 0 && s.engine!.currentTime > t + delay + 0.01 && s.engine!.currentTime < t + delay + 1 }
                    s.watch(2.5)
                    XCTAssertEqual(s.engine!.statistics().audioUnderruns ?? 0, 0, "\(name), delay \(delay), at \(t)")
                    XCTAssertGreaterThan(s.engine!.diagnostics.audioBuffers, 30, "\(name), delay \(delay), at \(t): no sound handed over")
                }
                s.close()
            }
        }
    }

    // MARK: the spinner

    private func spinner(_ v: NSView) -> Bool { (v is NSProgressIndicator && !v.isHiddenOrHasHiddenAncestor && v.alphaValue > 0) || v.subviews.contains(where: spinner) }

    private func shownWindow(_ model: PlayerModel) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 640, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlayerRootView(model: model))
        window.orderBack(nil)
        return window
    }

    /// W206 finding 4 of the brief: from one film to the next a large spinner flashed.
    func testNoSpinnerFlashesBetweenTwoFilms() throws {
        let one = try film("one.mkv", seconds: 4), two = try film("two.mkv", seconds: 4)
        let s = stage()
        let window = shownWindow(s.model)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        var list = Playlist(items: [one, two]); list.isExplicit = true
        s.model.open(one, playlist: list)
        var seen = 0.0, loading = 0.0, last = Date(), began: Date?
        let end = Date().addingTimeInterval(9)
        while Date() < end, began.map({ Date().timeIntervalSince($0) < 1 }) ?? true {
            RunLoop.current.run(until: Date().addingTimeInterval(0.003))
            let now = Date(), step = now.timeIntervalSince(last); last = now
            guard s.model.url?.lastPathComponent == "two.mkv" else { continue }
            if began == nil { began = now }
            if s.model.status == .loading { loading += step }
            if spinner(window.contentView!) { seen += step }
        }
        XCTAssertNotNil(began, "the second film never came")
        print("J206 the next film was opened in \(W206.ms(loading)); a spinner was in the window for \(W206.ms(seen))")
        XCTAssertEqual(seen, 0)
    }

    /// A film that opens slowly still shows the spinner, after 0.4 s and until it is open.
    func testASlowOpeningStillShowsTheSpinner() throws {
        let s = stage()
        let window = shownWindow(s.model)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        // An address on this Mac that takes the call and never answers.
        let server = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(server) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, length) == 0 && listen(server, 4) == 0 && getsockname(server, $0, &length) == 0 } }
        XCTAssertTrue(bound)
        s.model.open(try XCTUnwrap(URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/film.mkv")), autoplay: true)
        let began = Date()
        var first: Double?
        while Date().timeIntervalSince(began) < 3, first == nil {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            if spinner(window.contentView!) { first = Date().timeIntervalSince(began) }
        }
        XCTAssertEqual(s.model.status, .loading)
        let after = try XCTUnwrap(first, "no spinner within 3 s")
        print("J206 a slow opening: the spinner came after \(W206.ms(after))")
        XCTAssertGreaterThan(after, 0.35)
        XCTAssertLessThan(after, 1.5)
        // It stays.
        for _ in 0..<30 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); XCTAssertTrue(spinner(window.contentView!)) }
    }
}

/// Point 2: fewer pictures kept back for HEVC and VP9 while the chip decodes.
final class HuntJ206ThreadTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("j206t") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func clip(_ name: String, _ codec: [String], pixels: String, size: String = "640x360", frames: Int = 90) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30", "-frames:v", "\(frames)", "-pix_fmt", pixels] + codec + ["-y", url.path])
        return url
    }
    private static let x265 = ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error:keyint=30:min-keyint=30:scenecut=0"]
    private static let vp9 = ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-g", "30", "-b:v", "1M"]

    private struct Run { var first = 0; var times: [Double] = []; var hardware = 0; var software = 0; var threads = 0; var startThreads = 0; var rebuilds = 0; var refused = 0 }

    private func run(_ url: URL, hardware: Bool = true) throws -> Run {
        let demuxer = try Demuxer(url: url), v = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        demuxer.setActiveStreams([v])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v), timeBase: demuxer.timeBase(v), frameRate: demuxer.averageFrameRate(v),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, hardware: hardware)
        var r = Run(), sentPackets = 0
        r.startThreads = decoder.threadCount
        func drain() {
            while case .frame(let output) = decoder.receive() {
                if r.times.isEmpty { r.first = sentPackets }
                r.times.append((output.presentationTime.seconds * 1000).rounded())
            }
        }
        func send(_ packet: Packet?) {
            var sent = decoder.send(packet), attempts = 0
            while sent == REEL_AVERROR_EAGAIN, attempts < 64 { drain(); sent = decoder.send(packet); attempts += 1 }
            if sent < 0 { r.refused += 1 }
            drain()
        }
        while case .packet(let packet) = demuxer.readPacket() { sentPackets += 1; send(packet) }
        send(nil)
        r.hardware = decoder.hardwareFrames; r.software = decoder.softwareFrames; r.threads = decoder.threadCount; r.rebuilds = decoder.sessionRebuilds
        return r
    }

    /// Fails with a thread per core: the first picture came out after 18 packets (16 with VP9).
    func testTheFirstPictureNeedsFewPacketsForHEVCAndVP9() throws {
        try reelSkipUnless(ProcessInfo.processInfo.environment["REEL_SW_THREADS"] == nil, "REEL_SW_THREADS decides")
        for (name, codec, pixels) in [("a.mp4", Self.x265, "yuv420p"), ("b.mkv", Self.x265, "yuv420p10le"), ("c.webm", Self.vp9, "yuv420p")] {
            let url = try clip(name, codec, pixels: pixels), hard = try run(url), soft = try run(url, hardware: false)
            print("J206 \(name): first picture after \(hard.first) packets on \(hard.threads) threads; in software after \(soft.first) on \(soft.threads)")
            XCTAssertLessThan(hard.first, 8, name)
            XCTAssertEqual(hard.threads, 1, name)
            XCTAssertEqual(hard.times, soft.times, name)
            XCTAssertEqual(hard.software, 0, name)
            XCTAssertNotEqual(soft.startThreads, 1, "a film the chip is not asked for keeps its threads")
        }
        let h264 = try clip("d.mp4", ["-c:v", "libx264", "-preset", "veryfast"], pixels: "yuv420p")
        XCTAssertNotEqual(try run(h264).threads, 1, "H.264 keeps its threads")
    }

    /// A first packet that is not one (a damaged file, a recording begun in the middle) is no refusal by the chip.
    func testADamagedFirstPacketLeavesAnHEVCFilmWithTheChip() throws {
        for (name, codec, pixels) in [("a.mkv", Self.x265, "yuv420p"), ("b.webm", Self.vp9, "yuv420p")] {
            let url = try clip(name, codec, pixels: pixels), demuxer = try Demuxer(url: url), v = try XCTUnwrap(demuxer.info.primaryVideo?.index)
            let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v), timeBase: demuxer.timeBase(v), frameRate: 30, startOffsetSeconds: 0, hardware: true)
            let bad = try XCTUnwrap(Packet())
            XCTAssertEqual(av_new_packet(bad.pointer, 200), 0)
            memset(bad.pointer.pointee.data, 0xdc, 200)
            var pictures = 0
            func drain() { while true { switch decoder.receive() { case .frame: pictures += 1; default: return } } }
            _ = decoder.send(bad); drain()
            while case .packet(let packet) = demuxer.readPacket() { _ = decoder.send(packet); drain() }
            _ = decoder.send(nil); drain()
            print("J206 \(name) behind a bad packet: \(pictures) pictures, hardware \(decoder.hardwareFrames), software \(decoder.softwareFrames)")
            XCTAssertEqual(decoder.softwareFrames, 0, name)
            XCTAssertGreaterThanOrEqual(decoder.hardwareFrames, 89, name)
        }
    }

    /// Films the chip does not take: all threads from the first picture on, none lost or twice.
    func testAFilmTheChipRefusesGetsItsThreadsBack() throws {
        var refused = 0
        for (name, codec, pixels, size) in [("444.mp4", Self.x265, "yuv444p", "640x360"), ("12.mp4", Self.x265, "yuv420p12le", "640x360"), ("444-12.mkv", Self.x265, "yuv444p12le", "640x360"),
                                            ("tiny.mp4", Self.x265, "yuv420p", "64x64"), ("422.mp4", Self.x265, "yuv422p", "640x360"),
                                            ("vp9-444.webm", Self.vp9, "yuv444p", "640x360"), ("vp9-tiny.webm", Self.vp9, "yuv420p", "64x64")] {
            let url = try clip(name, codec, pixels: pixels, size: size), hard = try run(url), soft = try run(url, hardware: false)
            print("J206 \(name): hardware \(hard.hardware), software \(hard.software), threads \(hard.threads), first after \(hard.first) (software alone \(soft.first)), pictures \(hard.times.count) of \(soft.times.count)")
            XCTAssertEqual(hard.times, soft.times, name)
            if hard.software > 0 {
                refused += 1
                XCTAssertEqual(hard.hardware, 0, name)
                XCTAssertEqual(hard.threads, soft.threads, name)
            }
        }
        XCTAssertGreaterThan(refused, 0, "the chip took every film: nothing was tried")
    }

    /// A joined film: the chip takes the start and refuses what follows. Software goes on with all threads, no picture lost or twice.
    func testAFilmTheChipRefusesInTheMiddleGetsItsThreadsBack() throws {
        var tried = 0
        for (name, pixels, size) in [("mid-444-12.ts", "yuv444p12le", "640x360"), ("mid-422.ts", "yuv422p12le", "640x360"), ("mid-444.ts", "yuv444p", "640x360"), ("mid-tiny.ts", "yuv420p", "64x64")] {
            let a = try clip("a-\(name)", Self.x265, pixels: "yuv420p"), b = try clip("b-\(name)", Self.x265 + ["-output_ts_offset", "3"], pixels: pixels, size: size)
            let joined = scratch.appendingPathComponent(name)
            try (Data(contentsOf: a) + Data(contentsOf: b)).write(to: joined)
            let hard = try run(joined), soft = try run(joined, hardware: false)
            print("J206 \(name): hardware \(hard.hardware), software \(hard.software), threads \(hard.startThreads) then \(hard.threads), pictures \(hard.times.count) of \(soft.times.count), rebuilds \(hard.rebuilds), refused \(hard.refused)")
            XCTAssertEqual(hard.times, soft.times, name)
            if hard.software > 0 {
                tried += 1
                XCTAssertGreaterThan(hard.hardware, 60, name)
                XCTAssertNotEqual(hard.threads, 1, name)
            }
        }
        XCTAssertGreaterThan(tried, 0, "the chip took every film: nothing was tried")
    }
}
