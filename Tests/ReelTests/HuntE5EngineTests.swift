import CFFmpeg
import XCTest
@testable import Reel

/// The rest of the check of the extended engine: sound that lies far behind its picture, ambisonic sound, the last pictures of a damaged file,
/// and values no file should have.
@MainActor
final class HuntE5EngineTests: XCTestCase {
    private var made: [URL] = []

    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures") }
    override func tearDown() { made.forEach { try? FileManager.default.removeItem(at: $0) } }
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
    private func written(_ name: String, _ data: Data) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        made.append(url)
        return url
    }

    // MARK: Sound far behind its picture

    /// A broadcast stores the picture seconds before it is due and the sound only shortly before: here each sound packet stands `late` seconds behind its picture.
    private func broadcast(late: Double) throws -> URL {
        let source = try Fixtures.make("e5-sixty.ts", ["-r", "60"] + E1Joined.h264, seconds: 12)
        let bytes = [UInt8](try Data(contentsOf: source))
        var out = Data(capacity: bytes.count), waiting: [(time: Double, packet: ArraySlice<UInt8>)] = []
        var shown = 0.0, heard = 0.0, sent = 0
        func pts(_ i: Int) -> Double? {
            guard bytes[i + 1] & 0x40 != 0, bytes[i + 3] & 0x10 != 0 else { return nil }
            let p = i + 4 + (bytes[i + 3] & 0x20 != 0 ? 1 + Int(bytes[i + 4]) : 0)
            guard p + 14 < i + 188, bytes[p] == 0, bytes[p + 1] == 0, bytes[p + 2] == 1, bytes[p + 7] & 0x80 != 0 else { return nil }
            let t = UInt64(bytes[p + 9] >> 1 & 7) << 30 | UInt64(bytes[p + 10]) << 22 | UInt64(bytes[p + 11] >> 1) << 15 | UInt64(bytes[p + 12]) << 7 | UInt64(bytes[p + 13] >> 1)
            return Double(t) / 90_000
        }
        for i in stride(from: 0, to: bytes.count - 187, by: 188) {
            let pid = Int(bytes[i + 1] & 0x1F) << 8 | Int(bytes[i + 2]), packet = bytes[i..<i + 188]
            if pid == 257 { if let t = pts(i) { heard = t }; waiting.append((heard, packet)); continue }
            if pid == 256, let t = pts(i) { shown = t }
            out.append(contentsOf: packet)
            while sent < waiting.count, waiting[sent].time + late <= shown { out.append(contentsOf: waiting[sent].packet); sent += 1 }
        }
        while sent < waiting.count { out.append(contentsOf: waiting[sent].packet); sent += 1 }
        return try written("e5-broadcast-\(late).ts", out)
    }

    func testSoundStoredTwoSecondsBehindItsPictureIsHeard() throws {
        let engine = try HybridEngine(url: try broadcast(late: 2), options: EngineOptions())
        defer { engine.shutdown() }
        engine.load()
        let began = Date()
        engine.play()
        spin(5) { engine.isPlaying }
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.2, "it waited for the sound in vain")
        XCTAssertEqual(engine.firstAudioTimestamp ?? -1, 0, accuracy: 0.1)
        spin(4)
        XCTAssertEqual(engine.audioUnderruns.readout.underruns, 0)
        XCTAssertTrue(engine.audioUnderruns.readout.watched)
        engine.seek(to: 7)
        spin(2)
        XCTAssertEqual(engine.audioUnderruns.readout.underruns, 0, "after a jump")
    }

    /// The room for it is not used without need: with sound beside its picture the queue stays as short as it was, and sound that never comes does not fill the memory.
    func testTheQueueGrowsOnlyWhileItIsTold() throws {
        let queue = BoundedQueue<Int>(capacity: 8, usual: 3)
        for i in 0..<3 { XCTAssertTrue(queue.push(i)) }
        final class Needs: @unchecked Sendable { let lock = NSLock(); private var v = false; var value: Bool { get { lock.withLock { v } } set { lock.withLock { v = newValue } } } }
        let needs = Needs()
        let pushed = expectation(description: "pushed"), full = expectation(description: "full")
        Thread.detachNewThread {
            queue.push(3) { needs.value }; pushed.fulfill()
            for i in 4..<9 { queue.push(i) { needs.value } }
            full.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(queue.count, 3, "full as usual")
        needs.value = true
        queue.wake()
        wait(for: [pushed], timeout: 2)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(queue.count, 8, "never past its capacity")
        XCTAssertEqual(queue.pop(), 0)
        wait(for: [full], timeout: 2)
        for i in 1..<9 { XCTAssertEqual(queue.pop(), i) }
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 0.1); queue.close() }
        for i in 0..<3 { queue.push(i) }
        XCTAssertFalse(queue.push(3), "closing lets a waiting reader go")
    }

    // MARK: Ambisonic sound

    /// The four channels YouTube gives a 360° film: the whole field and three directions. The tone comes from the left.
    private func field() throws -> URL {
        try Fixtures.make("e5-field.mkv", ["-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-af", "pan=quad|c0=c0|c1=c0|c2=0*c0|c3=0*c0", "-c:a", "libopus", "-mapping_family", "2"], seconds: 3)
    }

    func testAmbisonicSoundIsHeardFromWhereItComes() throws {
        let demuxer = try Demuxer(url: try field())
        let stream = try XCTUnwrap(demuxer.info.audioStreams.first)
        XCTAssertEqual(stream.channels, 4)
        let decoder = try AudioDecoder(parameters: demuxer.codecParameters(stream.index), timeBase: demuxer.timeBase(stream.index), startOffsetSeconds: demuxer.startOffsetSeconds, preferStereo: false)
        var left = 0.0, right = 0.0, frames = 0
        while case .packet(let packet) = demuxer.readPacket() {
            guard packet.streamIndex == stream.index else { continue }
            _ = decoder.send(packet)
            while case .sample(let output) = decoder.receive() {
                let data = try XCTUnwrap(output.sampleBuffer.dataBuffer).dataBytes()
                data.withUnsafeBytes { raw in
                    let floats = raw.bindMemory(to: Float.self)
                    for i in stride(from: 0, to: floats.count - 1, by: 2) { left += Double(floats[i] * floats[i]); right += Double(floats[i + 1] * floats[i + 1]); frames += 1 }
                }
            }
        }
        XCTAssertEqual(decoder.channels, 2)
        XCTAssertGreaterThan(frames, 48_000 * 2)
        XCTAssertGreaterThan((left / Double(max(1, frames))).squareRoot(), 0.05, "the tone is there")
        XCTAssertGreaterThan(left, right * 20, "and comes from the left")
        XCTAssertEqual(AmbisonicSound.matrix(channels: 4), [0.5, 0.5, 0, 0, 0.5, -0.5, 0, 0])
        XCTAssertEqual(AmbisonicSound.matrix(channels: 6), [0.5, 0.5, 0, 0, 1, 0, 0.5, -0.5, 0, 0, 0, 1], "with a stereo pair behind it")
        XCTAssertEqual(AmbisonicSound.matrix(channels: 1), [0.5, 0.5])
        // Normalization measures it too.
        XCTAssertFalse(try LoudnessScanner(url: try field(), streamIndex: nil).run().blocks.isEmpty)
    }

    // MARK: The end of a damaged file

    /// Several pictures are still in the decoder when the file ends. One of them is damaged: the good ones after it are shown all the same.
    func testPicturesAfterADamagedOneAtTheEndAreShown() throws {
        let source = try Fixtures.make("e5-vp8.mkv", ["-c:v", "libvpx", "-deadline", "realtime", "-g", "1", "-b:v", "1M", "-an"], seconds: 2)
        let reader = try Demuxer(url: source)
        var packets: [Data] = []
        while case .packet(let p) = reader.readPacket() { packets.append(Data(bytes: p.pointer.pointee.data, count: Int(p.pointer.pointee.size))) }
        var bytes = try Data(contentsOf: source)
        let place = try XCTUnwrap(bytes.range(of: packets[packets.count - 4]))
        bytes.replaceSubrange(place.lowerBound + 3..<place.lowerBound + 200, with: Data(repeating: 0xFF, count: 197))
        let engine = try HybridEngine(url: try written("e5-vp8-damaged.mkv", bytes), options: EngineOptions())
        defer { engine.shutdown() }
        engine.load()
        engine.play()
        spin(3)
        XCTAssertEqual(packets.count, 60)
        XCTAssertEqual(engine.diagnostics.videoFrames, 59)
    }

    // MARK: Values no file should have

    /// Two Ogg pages in a row that give times near the two ends of what a number can hold: sums with them must not stop the app.
    func testOggPagesWithImpossibleTimes() throws {
        let source = try Fixtures.make("e5-times.oga", ["-map", "1:a", "-c:a", "flac", "-page_duration", "200000", "-f", "ogg"], seconds: 12)
        let original = [UInt8](try Data(contentsOf: source))
        var pages: [Int] = []
        var at = 0
        while at + 27 < original.count, original[at] == 0x4F {
            pages.append(at)
            let segments = Int(original[at + 26])
            at += 27 + segments + original[at + 27..<at + 27 + segments].reduce(0) { $0 + Int($1) }
        }
        XCTAssertGreaterThan(pages.count, 20)
        let k = pages.count / 2
        for (first, second) in [(3 << 61, -1 << 62), (1 << 62, -3 << 61), (Int64.max - 100, 1 << 61), (Int64.max - 100, Int64.min + 100)] as [(Int64, Int64)] {
            var bytes = original
            for (page, value) in [(k, first), (k + 1, second)] {
                let start = pages[page], end = pages[page + 1]
                for i in 0..<8 { bytes[start + 6 + i] = UInt8(truncatingIfNeeded: value >> Int64(8 * i)) }
                for i in 22..<26 { bytes[start + i] = 0 }
                var crc: UInt32 = 0
                for b in bytes[start..<end] { crc ^= UInt32(b) << 24; for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 } }
                for i in 0..<4 { bytes[start + 22 + i] = UInt8(truncatingIfNeeded: crc >> UInt32(8 * i)) }
            }
            for twice in [false, true] {
                let demuxer = try Demuxer(url: try written("e5-times-\(first)-\(second)-\(twice).oga", Data(twice ? bytes + bytes : bytes)))
                XCTAssertEqual(demuxer.isChainedAudioOgg, twice)
                for target in [0.0, 3, 5.6, 5.9, 6.1, 8, 11, 11.7, 14] {
                    try? demuxer.seek(to: target)
                    var packets = 0
                    while packets < 300, case .packet = demuxer.readPacket() { packets += 1 }
                    if target == 3 { XCTAssertGreaterThan(packets, 100, "what is whole is still read") }
                }
            }
        }
    }

    /// The look through all pages of a long Ogg file ends when the opening is called off, and is made again the next time.
    func testTheLookThroughAnOggFileCanBeStopped() throws {
        let part = try Data(contentsOf: try Fixtures.make("e5-part.ogg", ["-map", "1:a", "-c:a", "libopus"], seconds: 3))
        let interrupt = IOInterruptToken()
        let demuxer = try Demuxer(url: try written("e5-chain.ogg", part + part), interrupt: interrupt)
        interrupt.cancel()
        XCTAssertFalse(demuxer.isChainedAudioOgg, "stopped")
        interrupt.reset()
        XCTAssertTrue(demuxer.isChainedAudioOgg)
    }

    // MARK: A live stream that changes its settings

    /// An FLV stream says that its picture has other settings from here on only beside the packet; the rewind buffer keeps that.
    func testNewSettingsPassThroughTheRewindBuffer() throws {
        let codecs = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-an", "-flvflags", "no_duration_filesize"]
        let first = try Data(contentsOf: try Fixtures.make("e5-flv-a.flv", codecs, seconds: 4))
        let second = try Data(contentsOf: try Fixtures.make("e5-flv-b.flv", codecs + ["-s", "640x360", "-output_ts_offset", "4"], seconds: 4))
        let server = try StubServer()
        defer { server.stop() }
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/x-flv")
        behavior.unknownLength = true
        server.serve("/live.flv", data: first + second.dropFirst(13), behavior)
        let demuxer = try Demuxer(url: server.base("/live.flv"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 1, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift)
        defer { shift.stop() }
        func settings(_ p: Packet) -> Int {
            var size = 0
            return av_packet_get_side_data(p.pointer, AV_PKT_DATA_NEW_EXTRADATA, &size) == nil ? 0 : size
        }
        var changed: [Double] = []
        func read(until end: Date) {
            while Date() < end {
                switch demuxer.readPacket() {
                case .packet(let p): if settings(p) > 0, let t = FFmpeg.seconds(p.dts, demuxer.timeBase(p.streamIndex)) { changed.append(t - demuxer.startOffsetSeconds) }
                case .endOfStream: return
                case .failure(let code): if code != REEL_AVERROR_EAGAIN { return }
                }
            }
        }
        read(until: Date().addingTimeInterval(15))
        XCTAssertEqual(changed.first ?? 0, 4, accuracy: 0.2)
        // Whoever jumps over that packet still gets them, with the first picture there.
        try demuxer.seek(to: 7)
        var first7: Int?
        while first7 == nil, case .packet(let p) = demuxer.readPacket() { first7 = settings(p) }
        XCTAssertGreaterThan(first7 ?? 0, 0)
    }

    /// The app's own decoder takes them from there: every picture before and after the change is shown, also after going back over it. Without them it is lost.
    func testTheDecoderFollowsNewSettingsFromTheRewindBuffer() throws {
        let codecs = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-an", "-flvflags", "no_duration_filesize"]
        let first = try Data(contentsOf: try Fixtures.make("e5-flv-a.flv", codecs, seconds: 4))
        let second = try Data(contentsOf: try Fixtures.make("e5-flv-b.flv", codecs + ["-s", "640x360", "-output_ts_offset", "4"], seconds: 4))
        let server = try StubServer()
        defer { server.stop() }
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/x-flv")
        behavior.unknownLength = true
        server.serve("/live.flv", data: first + second.dropFirst(13), behavior)
        let demuxer = try Demuxer(url: server.base("/live.flv"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 1, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift)
        defer { shift.stop() }
        let end = Date().addingTimeInterval(15)
        while !shift.store.ended, Date() < end { usleep(20_000) }
        let video = try XCTUnwrap(demuxer.info.videoStreams.first)
        /// How many pictures of each width come out from `seconds` on.
        func widths(from seconds: Double, hardware: Bool, stripped: Bool = false, with old: VideoDecoder? = nil) throws -> (found: [Int: Int], decoder: VideoDecoder) {
            let decoder = try old ?? VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index), frameRate: 30,
                                                  startOffsetSeconds: demuxer.startOffsetSeconds, hardware: hardware)
            old?.flush()
            try demuxer.seek(to: seconds)
            var found: [Int: Int] = [:]
            func take() {
                while true {
                    switch decoder.receive() {
                    case .frame(let output): if let image = output.sampleBuffer.imageBuffer { found[CVPixelBufferGetWidth(image), default: 0] += 1 }
                    case .needsInput, .endOfStream, .failure: return
                    }
                }
            }
            while case .packet(let packet) = demuxer.readPacket() {
                if stripped { av_packet_free_side_data(packet.pointer) }
                _ = decoder.send(packet)
                take()
            }
            if !stripped, old == nil { return (found, decoder) }
            _ = decoder.send(nil)
            take()
            return (found, decoder)
        }
        for hardware in [false, true] {
            let whole = try widths(from: 0, hardware: hardware)
            let small = try XCTUnwrap(whole.found.keys.min())
            XCTAssertNotEqual(small, 640)
            XCTAssertGreaterThan(whole.found[small] ?? 0, 100, "before the change, hardware \(hardware)")
            XCTAssertGreaterThan(whole.found[640] ?? 0, 100, "after the change, hardware \(hardware)")
            // Back over the change with the decoder that is running.
            let again = try widths(from: 2, hardware: hardware, with: whole.decoder)
            XCTAssertGreaterThan(again.found[small] ?? 0, 40, "went back, hardware \(hardware)")
            XCTAssertGreaterThan(again.found[640] ?? 0, 100, "went back, hardware \(hardware)")
            let without = try widths(from: 0, hardware: hardware, stripped: true)
            print("E5 settings, hardware \(hardware): with \(whole.found), again \(again.found), without \(without.found)")
            XCTAssertLessThan(min(without.found[small] ?? 0, without.found[640] ?? 0), 100, "the same without them must fail, or this test shows nothing")
        }
    }

    /// The sound of a live stream may join in after it was opened, and change its settings later on.
    func testAStreamThatJoinsInLaterMayChangeItsSettings() throws {
        let picture = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-flvflags", "no_duration_filesize"]
        let first = try Data(contentsOf: try Fixtures.make("e5-flv-a.flv", picture + ["-an"], seconds: 4))
        let second = try Data(contentsOf: try Fixtures.make("e5-flv-c.flv", picture + ["-c:a", "aac", "-ar", "44100", "-output_ts_offset", "4"], seconds: 4))
        let third = try Data(contentsOf: try Fixtures.make("e5-flv-d.flv", picture + ["-c:a", "aac", "-ar", "22050", "-output_ts_offset", "8"], seconds: 4))
        let server = try StubServer()
        defer { server.stop() }
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/x-flv")
        behavior.unknownLength = true
        // Longer at the start than what is looked at to open it.
        var film = first
        for i in 1..<5 { film += try Data(contentsOf: try Fixtures.make("e5-flv-a\(i).flv", picture + ["-an", "-output_ts_offset", "\(i * 4)"], seconds: 4)).dropFirst(13) }
        server.serve("/live.flv", data: film + second.dropFirst(13) + third.dropFirst(13), behavior)
        let demuxer = try Demuxer(url: server.base("/live.flv"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 1, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift)
        defer { shift.stop() }
        XCTAssertEqual(demuxer.info.audioStreams.count, 0, "not there yet")
        let end = Date().addingTimeInterval(15)
        while !shift.store.ended, Date() < end { usleep(20_000) }
        XCTAssertTrue(shift.store.ended)
        XCTAssertNotNil(shift.store.settings(at: .max, of: 1), "the sound changed its settings")
    }
}
