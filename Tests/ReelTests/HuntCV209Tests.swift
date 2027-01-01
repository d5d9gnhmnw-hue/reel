import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// Lane CV209: what a conversion writes, read back and laid beside its source: every picture's number, every beep's place, every line of text.
/// No video encoder of the chip is used: copies, and libx264 in its place.
final class HuntCV209Tests: XCTestCase {
    private static let seconds = 12
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        folder = Fixtures.dir.appendingPathComponent("cv209-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    // MARK: The films

    /// Pictures 160x90, 25 a second, that carry their number; mono sound with a beep at each whole second whose pitch is its number.
    private static let raw: (pictures: Data, sound: Data) = {
        let w = 160, h = 90
        var pictures = Data(capacity: seconds * 25 * w * h * 3 / 2)
        for n in 0..<seconds * 25 {
            var row = [UInt8](repeating: 16, count: w)
            for k in 0..<16 where n >> (15 - k) & 1 == 1 { for x in k * 10..<k * 10 + 10 { row[x] = 235 } }
            pictures.append(Data(repeating: UInt8(40 + n * 5 % 120), count: w * 60))
            for _ in 60..<h { pictures.append(contentsOf: row) }
            pictures.append(Data(repeating: 128, count: w * h / 2))
        }
        var sound = [Int16](repeating: 0, count: seconds * 48000)
        for i in sound.indices {
            let t = Double(i) / 48000, x = t.truncatingRemainder(dividingBy: 1)
            sound[i] = Int16(x < 0.05 ? 20000 * sin(2 * .pi * Double(600 + 100 * Int(t)) * x) : 600 * sin(2 * .pi * 220 * t))
        }
        return (pictures, sound.withUnsafeBytes { Data($0) })
    }()

    private func film(_ name: String, _ args: [String], more inputs: [String] = []) throws -> URL {
        let v = folder.appendingPathComponent("v.raw"), a = folder.appendingPathComponent("a.raw"), out = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: v.path) { try Self.raw.pictures.write(to: v); try Self.raw.sound.write(to: a) }
        try X5.ffmpeg(["-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", "160x90", "-r", "25", "-i", v.path, "-f", "s16le", "-ar", "48000", "-ac", "1", "-i", a.path] + inputs + args + ["-y", out.path])
        return out
    }

    /// 10 bit: decoded in software, so that libx264 can take the pictures.
    private let h264 = ["-c:v", "libx264", "-preset", "veryfast", "-g", "50", "-bf", "3", "-pix_fmt", "yuv420p10le"]

    /// The packets of one kind in a file, by Reel's own reader: (time, length, data).
    private func packets(_ url: URL, _ kind: StreamInfo.Kind) throws -> [(time: Double, length: Double, data: Data)] {
        let demuxer = try Demuxer(url: url)
        let index = try XCTUnwrap(demuxer.info.streams.first { $0.kind == kind && !$0.isAttachedPicture }?.index, "no \(kind) in \(url.lastPathComponent)")
        demuxer.setActiveStreams([index])
        var all: [(Double, Double, Data)] = []
        while case .packet(let p) = demuxer.readPacket() {
            guard p.streamIndex == index else { continue }
            let q = p.pointer.pointee, tb = demuxer.timeBase(index)
            all.append((FFmpeg.seconds(q.pts, tb) ?? -1, FFmpeg.seconds(q.duration, tb) ?? 0, q.data.map { Data(bytes: $0, count: Int(q.size)) } ?? Data()))
        }
        return all
    }

    /// Where the system hears beeps, as (place, number), and the numbers and times of the pictures it shows.
    private func system(_ url: URL) async throws -> (pictures: [(Double, Int)], beeps: [(Double, Int)]) {
        let all = await CV209.system(url)
        XCTAssertNil(all["error"])
        let v = all.first { $0.key.hasPrefix("vide") }?.value as? [String: Any], a = all.first { $0.key.hasPrefix("soun") }?.value as? [String: Any]
        let numbers = v?["numbers"] as? [Int] ?? [], times = v?["times"] as? [Double] ?? []
        return (Array(zip(times, numbers)), (a?["beeps"] as? [[Double]] ?? []).map { ($0[0], Int($0[1])) })
    }

    // MARK: Sound

    /// TrueHD comes in pieces shorter than a millisecond, the finest time Matroska writes: pieces with equal times must stay so.
    func testTrueHDKeepsItsTimesInAMatroskaFile() throws {
        let source = try film("true.mkv", h264 + ["-c:a", "truehd", "-strict", "-2"])
        let made = try CV209.convert(source, to: folder.appendingPathComponent("out.mkv"), preset: .keepQuality, container: .matroska)
        let before = try packets(source, .audio), after = try packets(made.result.url, .audio)
        XCTAssertEqual(before.count, after.count)
        XCTAssertEqual(try XCTUnwrap(after.last).time, try XCTUnwrap(before.last).time, accuracy: 0.002, "the last piece of sound")
        XCTAssertEqual(made.failed, [])
    }

    /// Apple's players leave MP3 and MP2 out of an MP4: the film would be silent there.
    func testOldSoundIsHeardFromAnMP4() async throws {
        for (name, args) in [("old.avi", ["-c:v", "mpeg4", "-q:v", "4", "-c:a", "libmp3lame"]), ("tv.ts", h264 + ["-c:a", "mp2"])] {
            let source = try film(name, args)
            let made = try CV209.convert(source, to: folder.appendingPathComponent(name + ".mp4"), preset: .keepQuality)
            let heard = try await system(made.result.url).beeps
            XCTAssertEqual(heard.map(\.1), Array(0..<Self.seconds), name)
            XCTAssertEqual(made.failed, [], name)
            XCTAssertTrue(made.plan.notes.contains { $0.contains("converted to AAC") }, "\(made.plan.notes)")
        }
    }

    /// A broadcast that lost two seconds of sound: what comes after them stays with its picture, for copied and for converted sound.
    func testSoundAfterAHoleStaysWithItsPicture() async throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "aac"]), source = folder.appendingPathComponent("hole.mkv")
        try X5.ffmpeg(["-i", whole.path, "-map", "0", "-c", "copy", "-bsf:a", "noise=drop='between(pts*tb,4.2,6.2)'", "-y", source.path])
        for preset in [ConvertPreset.keepQuality, .appleHEVC] {
            let made = try CV209.convert(source, to: folder.appendingPathComponent("\(preset.rawValue).mp4"), preset: preset)
            let result = try await system(made.result.url)
            XCTAssertEqual(result.pictures.map(\.1), Array(0..<Self.seconds * 25), "\(preset)")
            XCTAssertEqual(result.beeps.map(\.1), [0, 1, 2, 3, 4, 7, 8, 9, 10, 11], "\(preset)")
            for (place, number) in result.beeps { XCTAssertEqual(place, Double(number), accuracy: 0.03, "\(preset): beep \(number)") }
        }
    }

    /// One wrong time in a broadcast (it stands for several pieces of sound): converted sound goes on in its place, also for players that go by the times.
    func testOneWrongTimeDoesNotMoveConvertedSound() throws {
        let air = try film("air.ts", h264 + ["-c:a", "mp2", "-b:a", "192k", "-streamid", "0:256", "-streamid", "1:257"])
        for by in [3.0, 30, -3] {
            var d = try [UInt8](Data(contentsOf: air)), first: Int64?, done = false
            for p in stride(from: 0, to: d.count - 187, by: 188) where !done && Int(d[p + 1] & 0x1F) << 8 | Int(d[p + 2]) == 257 && d[p + 1] & 0x40 != 0 {
                let t = p + 13 + (d[p + 3] & 0x20 != 0 ? 1 + Int(d[p + 4]) : 0)
                let high = Int64(d[t] >> 1 & 7) << 30 | Int64(d[t + 1]) << 22, low = Int64(d[t + 2] >> 1) << 15 | Int64(d[t + 3]) << 7 | Int64(d[t + 4] >> 1), pts = high | low
                first = first ?? pts
                guard pts - first! >= 5 * 90_000 else { continue }
                let n = pts + Int64(by * 90_000)
                d[t] = d[t] & 0xF1 | UInt8(n >> 30 & 7) << 1
                d[t + 1] = UInt8(n >> 22 & 0xFF); d[t + 2] = UInt8(n >> 15 & 0x7F) << 1 | 1; d[t + 3] = UInt8(n >> 7 & 0xFF); d[t + 4] = UInt8(n & 0x7F) << 1 | 1
                done = true
            }
            XCTAssertTrue(done)
            let source = folder.appendingPathComponent("moved.ts")
            try Data(d).write(to: source)
            let made = try CV209.convert(source, to: folder.appendingPathComponent("moved.mp4"), preset: .appleHEVC, hook: { $0.storesInShownOrderForTests = true })
            let sound = try packets(made.result.url, .audio)
            XCTAssertEqual(try XCTUnwrap(sound.last).time, Double(Self.seconds), accuracy: 0.1, "moved by \(by) s")
            XCTAssertEqual(made.failed, [], "moved by \(by) s")
        }
    }

    /// VirtualDub described variable MP3 as even: its times are counted by bytes and wander beside the samples. All the sound is there, and none is added.
    func testAnOldAVIWithVariableSoundGetsNoSilence() async throws {
        let old = try film("vbr.avi", ["-af", "volume='if(lt(mod(t,6),3),1,0.02)':eval=frame,aeval='val(0)+0.4*(random(0)-0.5)*lt(mod(t,6),3)*gt(mod(t,1),0.2)'", "-c:v", "mpeg4", "-q:v", "5", "-c:a", "libmp3lame", "-q:a", "4"])
        var d = try [UInt8](Data(contentsOf: old))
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
        let average = total * 48_000 / (count * 1152)
        put(1, header + 20); put(average, header + 24); put(total, header + 32); put(1, header + 44)
        put(average, format + 8); d[format + 12] = 1; d[format + 13] = 0
        let source = folder.appendingPathComponent("old.avi")
        try Data(d).write(to: source)
        let times = try packets(source, .audio)
        XCTAssertTrue(times.enumerated().contains { abs($1.time - times[0].time - Double($0) * 0.024) > 0.15 }, "the film: its times wander")
        let made = try CV209.convert(source, to: folder.appendingPathComponent("old.mp4"), preset: .keepQuality)
        // (MP3 holds 1152 samples a piece, AAC 1024: the sound may be kept or written anew.)
        let isMP3 = try MediaProbe.probe(made.result.url).audioStreams.first?.codecName == "mp3"
        let samples = try packets(made.result.url, .audio).count * (isMP3 ? 1152 : 1024)
        XCTAssertEqual(Double(samples) / 48_000, Double(Self.seconds), accuracy: 0.15, "no sound more than there was")
    }

    /// A broadcast that names a second sound track on which nothing ever comes.
    func testATrackWithoutAnySoundDoesNotEndTheConversion() throws {
        let both = try film("both.ts", ["-map", "0", "-map", "1", "-map", "1"] + h264 + ["-c:a:0", "mp2", "-c:a:1", "ac3", "-streamid", "0:256", "-streamid", "1:257", "-streamid", "2:258"])
        let bytes = try [UInt8](Data(contentsOf: both)), source = folder.appendingPathComponent("tv.ts")
        var kept = Data()
        for at in stride(from: 0, to: bytes.count - 187, by: 188) where Int(bytes[at + 1] & 31) << 8 | Int(bytes[at + 2]) != 258 { kept.append(contentsOf: bytes[at..<at + 188]) }
        try kept.write(to: source)
        for (preset, container) in [(ConvertPreset.keepQuality, OutputContainer.mp4), (.keepQuality, .matroska), (.appleHEVC, .mp4)] {
            let made = try CV209.convert(source, to: folder.appendingPathComponent("\(preset.rawValue).\(container.fileExtension)"), preset: preset, container: container)
            XCTAssertEqual(try MediaProbe.probe(made.result.url).audioStreams.count, 1)
            XCTAssertEqual(made.failed, [], "\(preset) \(container)")
        }
    }

    func testOpusPassesItsOwnCheck() throws {
        let source = try film("song.m4a", ["-map", "1:a", "-c:a", "aac"])
        XCTAssertEqual(try CV209.convert(source, to: folder.appendingPathComponent("o.opus"), preset: .audioOpus, container: .opus).failed, [])
    }

    // MARK: Picture

    /// A copied clip begins with its first picture, not with the time that picture spent waiting for others.
    func testACopiedClipBeginsWithItsPicture() async throws {
        let source = try film("film.mp4", h264 + ["-c:a", "aac"])
        for container in [OutputContainer.mp4, .mov] {
            let made = try CV209.convert(source, to: folder.appendingPathComponent("clip.\(container.fileExtension)"), preset: .keepQuality, container: container, from: 5.3, until: 9.7)
            let shown = try await system(made.result.url)
            let first = try XCTUnwrap(shown.pictures.first)
            XCTAssertEqual(first.0, 0, accuracy: 0.001)
            XCTAssertGreaterThan(first.1, 0, "the clip begins without a picture: \(shown.pictures.prefix(4))")
            // (Up to a few more than the last one asked for, which is built on them.)
            XCTAssertTrue((242...245).contains(try XCTUnwrap(shown.pictures.last).1), "\(shown.pictures.suffix(3))")
            // Picture and sound as they were in the film.
            let start = Double(first.1) / 25
            for (place, number) in shown.beeps where place > 0.1 { XCTAssertEqual(place + start, Double(number), accuracy: 0.03, "beep \(number)") }
        }
    }

    /// The sheet says before the start what Apple's players will not show.
    func testAPictureAppleCannotShowIsSaidBefore() throws {
        let films: [(String, String)] = [("web.webm", "-c:v libvpx-vp9 -deadline realtime -cpu-used 8 -t 1 -c:a libopus"), ("divx.avi", "-c:v mpeg4 -bf 2 -t 1 -c:a ac3")]
        for (name, words) in films {
            let args = words.split(separator: " ").map(String.init)
            let source = try film(name, args), info = try MediaProbe.forConverting(source)
            var r = ConvertRequest(source: source, destination: folder.appendingPathComponent("x.mp4"), preset: .keepQuality)
            for (container, says) in [(OutputContainer.mp4, true), (.matroska, false)] {
                r.container = container
                XCTAssertEqual(ConvertPlanner.plan(info: info, request: r, sourceBytes: nil).notes.contains { $0.contains("cannot show this picture") && $0.hasSuffix("For a file that plays there, choose Apple Devices (HEVC).") }, says, "\(name) in \(container)")
            }
        }
    }

    // MARK: Text and cover

    /// Lines that show at the same time (signs over speech, captions that roll) keep their times in an MP4, which holds one after the other.
    func testLinesThatOverlapKeepTheirTimes() throws {
        let lines: [(start: Double, end: Double)] = [(0.5, 4.1), (2.5, 6.1), (4.5, 8.1), (6.5, 10.1), (8.5, 12.1)]
        func clock(_ t: Double) -> String { String(format: "00:00:%02d,%03d", Int(t), Int((t * 1000).rounded()) % 1000) }
        let text = folder.appendingPathComponent("roll.srt")
        var srt = ""
        for (n, line) in lines.enumerated() { srt += "\(n + 1)\n\(clock(line.start)) --> \(clock(line.end))\nLine \(n)\n\n" }
        try srt.write(to: text, atomically: true, encoding: .utf8)
        let source = try film("roll.mkv", ["-map", "0", "-map", "1", "-map", "2"] + h264 + ["-c:a", "aac", "-c:s", "srt"], more: ["-i", text.path])
        for container in [OutputContainer.mp4, .mov] {
            let made = try CV209.convert(source, to: folder.appendingPathComponent("roll.\(container.fileExtension)"), preset: .keepQuality, container: container)
            let written = try packets(made.result.url, .subtitle)
            func shown(_ t: Double) -> Set<Int> {
                let texts = written.filter { $0.time <= t && t < $0.time + $0.length }.map { String(decoding: $0.data.dropFirst(2), as: UTF8.self) }
                return Set(lines.indices.filter { n in texts.contains { $0.contains("Line \(n)") } })
            }
            for t in stride(from: 0.25, to: 11.9, by: 0.5) {
                XCTAssertEqual(shown(t), Set(lines.indices.filter { lines[$0].start <= t && t < lines[$0].end }), "\(container) at \(t) s")
            }
        }
    }

    /// Drawn signs of an animated film's subtitles are no words.
    func testADrawingIsNotWrittenAsText() throws {
        let text = folder.appendingPathComponent("signs.ass")
        try """
        [Script Info]
        ScriptType: v4.00+

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,16,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Spoken
        Dialogue: 0,0:00:05.00,0:00:07.00,Default,,0,0,0,,{\\p1\\pos(10,10)}m 0 0 l 100 0 100 50 0 50{\\p0}

        """.write(to: text, atomically: true, encoding: .utf8)
        let source = try film("signs.mkv", ["-map", "0", "-map", "2"] + h264 + ["-c:s", "copy"], more: ["-i", text.path])
        let made = try CV209.convert(source, to: folder.appendingPathComponent("signs.mp4"), preset: .keepQuality)
        XCTAssertEqual(try packets(made.result.url, .subtitle).map { String(decoding: $0.data.dropFirst(2), as: UTF8.self) }.filter { !$0.isEmpty }, ["Spoken"])
    }

    /// A film's cover stays its cover in a Matroska file; as a track it would be a second film.
    func testACoverStaysACoverInAMatroskaFile() throws {
        let cover = folder.appendingPathComponent("cover.jpg")
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=red:s=60x90", "-frames:v", "1", "-y", cover.path])
        let source = try film("bought.mp4", ["-map", "0", "-map", "1", "-map", "2", "-disposition:v:1", "attached_pic"] + ["-c:v:0", "libx264", "-pix_fmt:v:0", "yuv420p", "-bf", "3", "-c:v:1", "copy", "-c:a", "aac"], more: ["-i", cover.path])
        for (from, until) in [(nil, nil), (5.0, 9.0)] as [(Double?, Double?)] {
            let made = try CV209.convert(source, to: folder.appendingPathComponent("bought.mkv"), preset: .keepQuality, container: .matroska, from: from, until: until)
            let info = try MediaProbe.probe(made.result.url)
            XCTAssertEqual(info.videoStreams.count, 1)
            XCTAssertEqual(info.streams.filter(\.isAttachedPicture).count, 1)
            XCTAssertEqual(made.failed, [])
        }
    }
}
