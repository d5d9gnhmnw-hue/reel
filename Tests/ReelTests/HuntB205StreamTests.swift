import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// Lane B205: where a piece of sound belongs when some is missing, and what must not count as missing.
final class HuntB205HoleRuleTests: XCTestCase {
    /// The silence put in all told for pieces of 20 ms at these times.
    private func silence(_ times: [Double]) -> Double {
        var holes = SoundHoles(), total = 0.0, doubt = false
        for time in times {
            if doubt { total += holes.settle(next: time) }
            let place = holes.place(time: time, length: 0.02)
            total += place.silence
            doubt = place.hold
        }
        return total
    }
    private func even(_ count: Int) -> [Double] { (0..<count).map { Double($0) * 0.02 } }

    func testAHoleIsFilledAndTwoInARowAreBoth() {
        var times = even(100)
        for i in 50..<100 { times[i] += 2 }
        XCTAssertEqual(silence(times), 2, accuracy: 0.001)
        for i in 51..<100 { times[i] += 3 }
        XCTAssertEqual(silence(times), 5, accuracy: 0.001)
    }

    func testSmallHolesAddUp() {
        var times = even(1000)
        for i in 0..<1000 { times[i] += Double(i / 100) * 0.03 }
        XCTAssertEqual(silence(times), 0.27, accuracy: 0.1)
        XCTAssertGreaterThan(silence(times), 0.15)
    }

    func testWildRoundedUnevenAndDriftingTimesMakeNoSilence() {
        var wild = even(100)
        wild[50] = 3600
        XCTAssertEqual(silence(wild), 0)
        wild[50] = -3600
        XCTAssertEqual(silence(wild), 0)
        wild[50] = wild[49] - 2
        XCTAssertEqual(silence(wild), 0)
        // A clock that moved hours, forward or back, and stays there.
        XCTAssertEqual(silence(even(50) + even(50).map { $0 + 7200 } + even(50)), 0)
        // Early and late by turns.
        XCTAssertEqual(silence(even(1000).enumerated().map { $0.element + ($0.offset % 2 == 0 ? 0.03 : 0) }), 0)
        // Two hours of a clock 300 millionths slow or fast, in milliseconds.
        for rate in [1.0003, 0.9997] { XCTAssertEqual(silence(even(360_000).map { ($0 * rate * 1000).rounded() / 1000 }), 0, "\(rate)") }
    }
}

/// Lane B205: the stream itself.
final class HuntB205StreamTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("b205stream") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    // MARK: Sound that is uneven but all there

    /// The silence the converter put in, and the seconds of sound it sent.
    private func converted(_ url: URL) throws -> (filled: Double, seconds: Double) {
        let demuxer = try Demuxer(url: url)
        let index = try XCTUnwrap(demuxer.info.audioStreams.first).id
        demuxer.setActiveStreams([index])
        let pipe = try AudioTranscoder(stream: demuxer.stream(index))
        pipe.origin = -0.1
        var first: Int64?, end: Int64 = 0
        let sink: (UnsafeMutablePointer<AVPacket>) throws -> Void = { p in first = first ?? p.pointee.pts; end = p.pointee.pts + p.pointee.duration }
        while case .packet(let packet) = demuxer.readPacket() { if packet.streamIndex == index { try pipe.send(packet.pointer, sink: sink) } }
        try pipe.drain(sink)
        return (pipe.filled, Double(end - (first ?? 0)) / Double(pipe.encoder.pointee.sample_rate))
    }

    func testTenMinutesOfUnevenSoundGetNoSilence() throws {
        let plain = scratch.appendingPathComponent("plain.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:d=600", "-c:a", "libopus", "-b:a", "48k", "-y", plain.path])
        var all = [("rounded", plain)]
        for (name, filter) in [("slow", "setts=ts=TS*1.0003"), ("fast", "setts=ts=TS*0.9997")] {
            let url = scratch.appendingPathComponent(name + ".mkv")
            try X5.ffmpeg(["-i", plain.path, "-c", "copy", "-bsf:a", filter, "-y", url.path])
            all.append((name, url))
        }
        // One packet of 20 ms lost: too little to hear the gap of, and no click for it.
        let one = scratch.appendingPathComponent("one.mkv")
        try X5.ffmpeg(["-i", plain.path, "-c", "copy", "-bsf:a", "noise=drop='between(pts*tb,300,300.01)'", "-y", one.path])
        all.append(("one packet lost", one))
        for (name, url) in all {
            let made = try converted(url)
            print(String(format: "B205 ten minutes, %@: %.3f s of silence put in, %.3f s of sound", name, made.filled, made.seconds))
            XCTAssertEqual(made.filled, 0, name)
            XCTAssertEqual(made.seconds, 600, accuracy: 0.1, name)
        }
    }

    // MARK: Live

    private func tone(at seconds: Double, count: Int = 480) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
                                               mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count * 4, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                           dataLength: count * 4, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let values = [Float](repeating: 0.25, count: count)
        _ = values.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: count * 4) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block!, formatDescription: format!, sampleCount: count,
                                                             presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    func testOneWildLiveTimeMakesNoSilence() throws {
        let sample = try tone(at: 1)
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sample)!)?.pointee)
        let encoder = try LiveAudioEncoder(format: asbd, startSeconds: 1)
        encoder.begin(at: 1)
        for n in 0..<300 {
            let at = n == 150 ? 3600 : 1 + Double(n) / 100
            try encoder.feed(try tone(at: at), at: at) { _ in }
        }
        print(String(format: "B205 live, one time of an hour: the sound reaches %.2f s", encoder.seconds))
        XCTAssertEqual(encoder.seconds, 4, accuracy: 0.05)
    }

    // MARK: A start inside a still

    /// Pictures from 0 to 2 s and from 8 to 10 s; the one of 1.9 s stands in between, the one of 9.9 s to the end (15 s).
    private func still() throws -> URL {
        let url = scratch.appendingPathComponent("still.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=15", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:d=15",
                       "-vf", "select='lt(t,1.95)+between(t,7.95,9.95)'", "-fps_mode", "vfr", "-c:v", "libx264", "-bf", "0", "-g", "10", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    private func stream(_ url: URL, from: Double = 0, convertPicture: Bool = false, paced: Bool = false, label: String) throws -> (url: URL, store: StreamStore, ended: Bool, failure: String?) {
        var plan = StreamPlan.make(info: try Demuxer(url: url).info)
        if convertPicture { plan.video = .encode(codec: .h264, reason: "the test asks") }
        let store = StreamStore()
        let producer = FileStreamProducer(url: url, plan: plan, store: store, startAt: from, paced: paced)
        producer.videoEncoderName = "libx264"
        producer.start()
        let ended = producer.waitUntilFinished(timeout: 10)
        if !ended { producer.stop() }
        var data = store.initializationData ?? Data()
        for i in 0..<store.segmentCount { data.append(store.segment(i) ?? Data()) }
        let out = scratch.appendingPathComponent("tv-\(label).mp4")
        try data.write(to: out)
        return (out, store, ended, producer.stats.failure)
    }

    private func output(_ tool: String, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/" + tool)
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }

    private func times(_ url: URL, _ track: String = "v:0") throws -> [Double] {
        String(decoding: try output("ffprobe", ["-v", "error", "-select_streams", track, "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path]), as: UTF8.self)
            .split(separator: "\n").compactMap { Double($0.split(separator: ",").first ?? "") }.sorted()
    }

    private func gray(_ url: URL, at seconds: Double) throws -> [UInt8] {
        [UInt8](try output("ffmpeg", ["-v", "error", "-nostdin", "-ss", "\(seconds)", "-i", url.path, "-frames:v", "1", "-vf", "format=gray", "-f", "rawvideo", "-"]))
    }

    private func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
    }

    func testAConvertedStreamThatStartsInAStillHasThePictureAtOnce() throws {
        let film = try still()
        let made = try stream(film, from: 4, convertPicture: true, label: "from4")
        XCTAssertNil(made.failure)
        let shown = try times(made.url)
        print("B205 start at 4 s in a still: pictures at \(shown.prefix(4).map { String(format: "%.2f", $0) }.joined(separator: " ")) ..., \(shown.count) in all")
        XCTAssertEqual(shown.first ?? 99, 0.1, accuracy: 0.05)
        XCTAssertEqual(shown.dropFirst().first ?? 99, 4.1, accuracy: 0.05)
        XCTAssertEqual(shown.count, 21)
        // It is the picture that stands there (1.9 s), not the one before it.
        let first = try gray(made.url, at: 0), standing = try gray(film, at: 1.9), before = try gray(film, at: 1.8)
        print(String(format: "B205 first picture: %.2f from the one of 1.9 s, %.2f from the one of 1.8 s", difference(first, standing), difference(first, before)))
        XCTAssertLessThan(difference(first, standing), difference(first, before))
    }

    func testAConvertedStreamThatStartsInTheLastStillHasAPicture() throws {
        let made = try stream(try still(), from: 12, convertPicture: true, label: "from12")
        XCTAssertNil(made.failure)
        let shown = try times(made.url)
        print("B205 start at 12 s in the last still: \(shown.count) pictures at \(shown)")
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.first ?? 99, 0.1, accuracy: 0.05)
    }

    // MARK: A damaged film with one part far ahead

    func testAPartFarAheadDoesNotStopThePacedStreamWithoutAWord() throws {
        let whole = try P1.film(in: scratch)
        for (name, time) in [("ten days", Int64(864_000_000)), ("five hours", 18_000_000)] {
            let url = try P1.damaged(whole, cluster: 3, time: time), began = Date()
            let made = try stream(url, paced: true, label: "damaged-" + name)
            print(String(format: "B205 a part %@ ahead: %@ after %.2f s, %@, %d pieces", name, made.ended ? "ended" : "stands still", Date().timeIntervalSince(began), made.failure ?? "no failure", made.store.segmentCount))
            XCTAssertTrue(made.ended, name)
            XCTAssertNotNil(made.failure, name)
        }
    }

    /// One picture whose time says it is from a quarter of an hour ago (a broken number) is one picture, not a damaged film: the converted stream goes on.
    func testOnePictureWithATimeFromLongBeforeDoesNotEndAConvertedStream() throws {
        let whole = scratch.appendingPathComponent("late.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=20", "-c:v", "libx264", "-g", "25", "-bf", "0", "-pix_fmt", "yuv420p",
                       "-output_ts_offset", "1000", "-cluster_time_limit", "1", "-y", whole.path])
        let url = try P1.damaged(whole, cluster: 210, time: 1000)
        let back = try times(url).filter { $0 < 900 }
        XCTAssertEqual(back.count, 1, "one picture was to be moved")
        let made = try stream(url, convertPicture: true, label: "one-back")
        XCTAssertTrue(made.ended)
        XCTAssertNil(made.failure)
        XCTAssertEqual(try times(made.url).count, 500)
    }

    /// A film whose picture and sound both go on 100 s later from 4 s on: the stream still waits for the clock there.
    func testAFilmWithATrueLongGapIsStillKeptPaceWith() throws {
        let whole = scratch.appendingPathComponent("whole.mkv"), url = scratch.appendingPathComponent("gap.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:d=30",
                       "-c:v", "libx264", "-g", "25", "-bf", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", whole.path])
        let later = "setts=ts='TS+if(gte(TS*TB,4),100/TB,0)'"
        try X5.ffmpeg(["-i", whole.path, "-c", "copy", "-bsf:v", later, "-bsf:a", later, "-y", url.path])
        let paced = try stream(url, paced: true, label: "gap-paced")
        XCTAssertFalse(paced.ended, "ran past the gap without waiting for it")
        let all = try stream(url, label: "gap")
        XCTAssertTrue(all.ended)
        XCTAssertNil(all.failure)
        XCTAssertEqual(try times(all.url).count, 750)
    }
}
