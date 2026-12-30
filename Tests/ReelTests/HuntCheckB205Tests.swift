import CFFmpeg
import XCTest
@testable import Reel

/// From the check of lane B205: films whose sound is all there, with times that are wrong or uneven, keep it in step with the picture on a TV; and a
/// damaged film whose picture is converted ends with a message. Pictures are copied or made with libx264, never with the chip.
final class HuntCheckB205Tests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("cb205") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func output(_ tool: String, _ args: [String]) throws -> Data {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/" + tool)
        p.arguments = args
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }

    private func stream(_ url: URL, convertPicture: Bool = false) throws -> (url: URL, store: StreamStore, ended: Bool, failure: String?) {
        var plan = StreamPlan.make(info: try Demuxer(url: url).info)
        if convertPicture { plan.video = .encode(codec: .h264, reason: "the test asks") }
        let store = StreamStore(listed: 10, retained: 2000)
        let producer = FileStreamProducer(url: url, plan: plan, store: store, paced: false)
        producer.videoEncoderName = "libx264"
        producer.start()
        let ended = producer.waitUntilFinished(timeout: 40)
        if !ended { producer.stop() }
        var data = store.initializationData ?? Data()
        for i in 0..<store.segmentCount { data.append(store.segment(i) ?? Data()) }
        let out = scratch.appendingPathComponent("tv-\(UUID().uuidString.prefix(6)).mp4")
        try data.write(to: out)
        return (out, store, ended, producer.stats.failure)
    }

    /// When the beeps start, counted from the first picture.
    private func beeps(_ url: URL) throws -> [Double] {
        let zero = String(decoding: try output("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-read_intervals", "%+#1", "-of", "csv=p=0", url.path]), as: UTF8.self)
            .split(whereSeparator: { ",\n".contains($0) }).first.flatMap { Double($0) } ?? 0
        let raw = try output("ffmpeg", ["-v", "error", "-nostdin", "-copyts", "-i", url.path, "-map", "0:a:0", "-af", "aresample=async=1:first_pts=0", "-ac", "1", "-ar", "8000", "-f", "s16le", "-"])
        let samples = raw.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        var out: [Double] = [], quiet = 800
        for (i, s) in samples.enumerated() {
            if abs(Int(s)) > 3000 { if quiet >= 800 { out.append(Double(i) / 8000 - zero) }; quiet = 0 } else { quiet += 1 }
        }
        return out
    }

    /// `film` with the time of one sound packet at `at` seconds moved by `by` seconds. One such time stands for several pieces of sound.
    private func moved(_ film: URL, at: Double, by: Double) throws -> URL {
        var d = [UInt8](try Data(contentsOf: film)), first: Int64?, done = false
        for p in stride(from: 0, to: d.count - 187, by: 188) where !done && Int(d[p + 1] & 0x1F) << 8 | Int(d[p + 2]) == 0x101 && d[p + 1] & 0x40 != 0 {
            let q = p + 4 + (d[p + 3] & 0x20 != 0 ? 1 + Int(d[p + 4]) : 0), t = q + 9
            guard d[q] == 0, d[q + 1] == 0, d[q + 2] == 1, d[q + 7] & 0x80 != 0 else { continue }
            let pts = Int64(d[t] >> 1 & 7) << 30 | Int64(d[t + 1]) << 22 | Int64(d[t + 2] >> 1) << 15 | Int64(d[t + 3]) << 7 | Int64(d[t + 4] >> 1)
            first = first ?? pts
            guard Double(pts - first!) / 90_000 >= at else { continue }
            let n = pts + Int64(by * 90_000)
            d[t] = d[t] & 0xF1 | UInt8(n >> 30 & 7) << 1
            d[t + 1] = UInt8(n >> 22 & 0xFF); d[t + 2] = UInt8(n >> 15 & 0x7F) << 1 | 1; d[t + 3] = UInt8(n >> 7 & 0xFF); d[t + 4] = UInt8(n & 0x7F) << 1 | 1
            done = true
        }
        XCTAssertTrue(done)
        let url = scratch.appendingPathComponent("moved\(by).ts")
        try Data(d).write(to: url)
        return url
    }

    func testOneWrongTimeInABroadcastDoesNotMoveTheSound() throws {
        let film = scratch.appendingPathComponent("air.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=20", "-f", "lavfi", "-i", "aevalsrc='0.5*sin(2*PI*1000*t)*lt(mod(t,1),0.1)':s=48000:d=20",
                       "-c:v", "libx264", "-g", "25", "-bf", "0", "-pix_fmt", "yuv420p", "-c:a", "mp2", "-b:a", "192k", "-y", film.path])
        for by in [3.0, 30, -3, -1] {
            let made = try stream(try moved(film, at: 8, by: by))
            XCTAssertNil(made.failure)
            XCTAssertEqual(try beeps(made.url).last ?? .nan, 19, accuracy: 0.06, "one time moved by \(by) s")
        }
    }

    /// VirtualDub described variable MP3 sound as even: FFmpeg then counts its times by bytes, up to a second beside the samples. All the sound is there.
    func testAnOldAVIWithVariableSoundGetsNoSilence() throws {
        let vbr = scratch.appendingPathComponent("vbr.avi"), url = scratch.appendingPathComponent("old.avi")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=120", "-f", "lavfi", "-i",
                       "aevalsrc='0.5*sin(2*PI*1000*t)*lt(mod(t,1),0.1)+gte(mod(t,1),0.3)*lt(mod(t,1),0.9)*0.05*(random(0)*2-1)*(lt(mod(t,17),6)+0.02)':s=48000:d=120",
                       "-c:v", "mpeg4", "-q:v", "5", "-c:a", "libmp3lame", "-q:a", "4", "-y", vbr.path])
        var d = [UInt8](try Data(contentsOf: vbr))
        func u32(_ p: Int) -> Int { Int(d[p]) | Int(d[p + 1]) << 8 | Int(d[p + 2]) << 16 | Int(d[p + 3]) << 24 }
        func put(_ v: Int, _ p: Int) { for i in 0..<4 { d[p + i] = UInt8(v >> (8 * i) & 0xFF) } }
        func tag(_ p: Int) -> String { String(decoding: d[p..<p + 4], as: UTF8.self) }
        let header = try XCTUnwrap((0..<8000).first { tag($0) == "strh" && tag($0 + 8) == "auds" }) + 8
        let format = try XCTUnwrap((header..<header + 200).first { tag($0) == "strf" }) + 8
        var p = try XCTUnwrap((0..<20_000).first { tag($0) == "movi" }) + 4, total = 0, count = 0
        while p + 8 <= d.count, tag(p) != "idx1" {
            if tag(p).hasSuffix("wb") { total += u32(p + 4); count += 1 }
            p += 8 + u32(p + 4) + (u32(p + 4) & 1)
        }
        let average = Int(Double(total) / (Double(count) * 1152 / 48_000))
        put(1, header + 20); put(average, header + 24); put(total, header + 32); put(1, header + 44)
        put(average, format + 8); d[format + 12] = 1; d[format + 13] = 0
        try Data(d).write(to: url)
        let made = try stream(url, convertPicture: true)
        XCTAssertNil(made.failure)
        let all = try beeps(made.url)
        XCTAssertEqual(all.count, 120)
        XCTAssertEqual(all.last ?? .nan, 119, accuracy: 0.1)
    }

    /// Late by a little, then caught up in smaller steps, for a minute.
    func testUnevenStepsCancel() {
        for (late, step, cycle) in [(0.008, 0.002, 5), (0.020, 0.004, 6), (0.030, 0.001, 31)] {
            var holes = SoundHoles(), total = 0.0
            for n in 0..<3000 { total += holes.place(time: Double(n) * 0.02 + late - step * Double(n % cycle), length: 0.02).silence }
            XCTAssertEqual(total, 0, "late by \(late), caught up by \(step)")
        }
    }

    func testADamagedFilmThatIsConvertedEndsWithAMessage() throws {
        let whole = scratch.appendingPathComponent("whole.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:d=30",
                       "-c:v", "libx264", "-g", "25", "-bf", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-cluster_time_limit", "500", "-y", whole.path])
        let made = try stream(try P1.damaged(whole, cluster: 10, time: 18_000_000), convertPicture: true)
        XCTAssertTrue(made.ended)
        XCTAssertNotNil(made.failure, "the rest of the film piled up in one piece of \(made.store.segment(made.store.segmentCount - 1)?.count ?? 0) bytes")
    }
}
