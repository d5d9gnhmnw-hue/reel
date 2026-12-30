import AVFoundation
import XCTest
@testable import Reel

/// Lane B205 (from the hunt H205): a hole in the sound (packets of a broadcast that never came, a damaged spot). What follows it belongs where its own time says.
/// The film: a beep of a tenth of a second at every whole second for 12 s; the sound from 3.2 to 5.2 s is missing. No video encoder is used: the picture is copied.
final class HuntB205SoundTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("b205sound") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func film(_ name: String, codec: [String], hole: Bool = true) throws -> URL {
        let whole = scratch.appendingPathComponent("whole-" + name), url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-f", "lavfi", "-i", "aevalsrc='0.5*sin(2*PI*1000*t)*lt(mod(t,1),0.1)':s=48000:d=12",
                       "-c:v", "libx264", "-g", "25", "-bf", "0", "-pix_fmt", "yuv420p"] + codec + ["-y", whole.path])
        guard hole else { return whole }
        try X5.ffmpeg(["-i", whole.path, "-c", "copy", "-bsf:a", "noise=drop='between(pts*tb,3.2,5.2)'", "-y", url.path])
        return url
    }

    private func run(_ tool: String, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/" + tool)
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }

    /// When the beeps start, counted from the file's first picture (0 without one).
    private func beeps(_ url: URL) throws -> [Double] {
        let first = String(decoding: try run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-read_intervals", "%+#1", "-of", "csv=p=0", url.path]), as: UTF8.self)
        let zero = Double(first.split(whereSeparator: { ",\n".contains($0) }).first ?? "") ?? 0
        // Holes become silence, by the packets' own times; the first sample is the time 0 of the file.
        let raw = try run("ffmpeg", ["-v", "error", "-nostdin", "-copyts", "-i", url.path, "-map", "0:a:0", "-af", "aresample=async=1:first_pts=0", "-ac", "1", "-ar", "8000", "-f", "s16le", "-"])
        let samples = raw.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        var out: [Double] = [], quiet = 800
        for (i, s) in samples.enumerated() {
            if abs(Int(s)) > 3000 { if quiet >= 800 { out.append(Double(i) / 8000 - zero) }; quiet = 0 } else { quiet += 1 }
        }
        return out
    }

    /// How far the beeps behind the hole are from their whole seconds (negative: early).
    private func offset(_ url: URL, label: String) throws -> Double {
        let all = try beeps(url)
        let text = all.map { String(format: "%.2f", $0) }.joined(separator: " ")
        // The last beep of the film is the one of 11.0 s.
        let off = (all.last ?? .nan) - 11
        print(String(format: "B205 sound %@: beeps at %@; the last one is %.2f s from its place", label, text, off))
        return off
    }

    private func streamed(_ url: URL, label: String) throws -> URL {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info), store = StreamStore()
        XCTAssertFalse(plan.needsVideoEncoder, plan.summary)
        let producer = FileStreamProducer(url: url, plan: plan, store: store, paced: false)
        producer.start()
        XCTAssertTrue(producer.waitUntilFinished(timeout: 30))
        XCTAssertNil(producer.stats.failure)
        var data = try XCTUnwrap(store.initializationData)
        for i in 0..<store.segmentCount { data.append(try XCTUnwrap(store.segment(i))) }
        let out = scratch.appendingPathComponent("tv-\(label).mp4")
        try data.write(to: out)
        print("B205 plan \(label): \(plan.summary)")
        return out
    }

    func testTheSoundBehindAHoleStaysWithThePictureOnATV() throws {
        for (name, codec) in [("dts.mkv", ["-c:a", "dca", "-strict", "-2", "-b:a", "768k"]), ("opus.mkv", ["-c:a", "libopus"]), ("dts.ts", ["-c:a", "dca", "-strict", "-2", "-b:a", "768k"]), ("aac.mkv", ["-c:a", "aac"])] {
            let whole = try film(name, codec: codec, hole: false), holed = try film(name, codec: codec)
            XCTAssertEqual(try offset(whole, label: "source \(name), whole"), 0, accuracy: 0.05)
            XCTAssertEqual(try offset(holed, label: "source \(name), with the hole"), 0, accuracy: 0.05)
            XCTAssertEqual(try offset(try streamed(whole, label: "whole-" + name), label: "on the TV \(name), whole"), 0, accuracy: 0.06)
            XCTAssertEqual(try offset(try streamed(holed, label: name), label: "on the TV \(name), with the hole"), 0, accuracy: 0.06, name)
        }
    }

    func testTheSoundBehindAHoleStaysWithThePictureInAConvertedFile() throws {
        for (name, codec) in [("dts.mkv", ["-c:a", "dca", "-strict", "-2", "-b:a", "768k"]), ("aac.mkv", ["-c:a", "aac"])] {
            let holed = try film(name, codec: codec)
            let info = try MediaProbe.probe(holed)
            var r = ConvertRequest(source: holed, destination: scratch.appendingPathComponent("made-\(name).mp4"), preset: .keepQuality)
            r.container = .mp4
            let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
            XCTAssertFalse(plan.reencodesVideo)
            _ = try MediaConverter(request: r, info: info, plan: plan).run()
            print("B205 convert \(name): \(plan.keptTracks.map(\.actionDescription))")
            XCTAssertEqual(try offset(r.destination, label: "converted \(name)"), 0, accuracy: 0.06, name)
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
        let values = (0..<count).map { Float(0.3 * sin(Double($0) * 0.13)) }
        _ = values.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: count * 4) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block!, formatDescription: format!, sampleCount: count,
                                                             presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    /// The live stream's sound: ten seconds in buffers of 10 ms, two of them missing.
    func testLiveSoundBehindAHoleKeepsItsTime() throws {
        let first = try tone(at: 1)
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(first)!)?.pointee)
        let encoder = try LiveAudioEncoder(format: asbd, startSeconds: 1)
        encoder.begin(at: 1)
        var last = 0.0
        for n in 0..<1000 where !(300..<500).contains(n) {
            let at = 1 + Double(n) / 100
            try encoder.feed(try tone(at: at), at: at) { packet in last = FFmpeg.seconds(packet.pointee.pts + packet.pointee.duration, encoder.encoder.pointee.time_base) ?? 0 }
        }
        print(String(format: "B205 live sound: buffers up to 11.00 s with 2.00 s missing; the last packet ends at %.2f s", last))
        XCTAssertEqual(last, 11, accuracy: 0.1)
    }
}
