import CFFmpeg
import XCTest
@testable import Reel

/// The checker of lane CV209: what its cures do to films they were not written for. Copies and libx264 only.
final class HuntCV209CheckTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        folder = Fixtures.dir.appendingPathComponent("cv209c-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    // MARK: Films and results

    /// Mono sound at 48 kHz with a beep at each whole second whose pitch is its number.
    private static func beeps(_ seconds: Int) -> Data {
        var sound = [Int16](repeating: 0, count: seconds * 48000)
        for s in 0..<seconds { for i in 0..<2400 { sound[s * 48000 + i] = Int16(20000 * sin(2 * .pi * Double(600 + 100 * s) * Double(i) / 48000)) } }
        for i in sound.indices where sound[i] == 0 { sound[i] = Int16(600 * sin(2 * .pi * 220 * Double(i) / 48000)) }
        return sound.withUnsafeBytes { Data($0) }
    }

    /// 0: the picture, 1: the sound, 2 and on: `inputs`.
    private func film(_ name: String, seconds: Int = 12, picture: String = "testsrc2=s=160x90:r=25", _ args: [String], more inputs: [String] = []) throws -> URL {
        let a = folder.appendingPathComponent("a\(seconds).raw"), out = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: a.path) { try Self.beeps(seconds).write(to: a) }
        try X5.ffmpeg(["-f", "lavfi", "-t", "\(seconds)", "-i", picture, "-f", "s16le", "-ar", "48000", "-ac", "1", "-i", a.path] + inputs + args + ["-y", out.path])
        return out
    }

    private let h264 = ["-c:v", "libx264", "-preset", "veryfast", "-g", "50", "-bf", "3", "-pix_fmt", "yuv420p10le"]

    /// The same film without the sound's packets between two places.
    private func hole(_ whole: URL, _ from: Double, _ to: Double, as name: String) throws -> URL {
        let out = folder.appendingPathComponent(name)
        try X5.ffmpeg(["-copyts", "-i", whole.path, "-map", "0", "-c", "copy", "-bsf:a", "noise=drop='between(pts*tb,\(from),\(to))'", "-y", out.path])
        return out
    }

    private struct Run { var before: ConvertPlan, after: ConvertPlan, result: ConvertResult, failed: [String] }

    private func run(_ source: URL, _ preset: ConvertPreset, _ container: OutputContainer = .mp4, as name: String, from: Double? = nil, until: Double? = nil, hook: @escaping (MediaConverter) -> Void = { _ in }) throws -> Run {
        var used: MediaConverter?
        let made = try CV209.convert(source, to: folder.appendingPathComponent(name), preset: preset, container: container, from: from, until: until, hook: { used = $0; hook($0) })
        return Run(before: made.plan, after: try XCTUnwrap(used).plan, result: made.result, failed: made.failed)
    }

    /// The beeps of one sound track as a player hears it that goes by samples alone, and how long the sound is.
    private func heard(_ url: URL, track: Int = 0) throws -> (seconds: Double, beeps: [(Double, Int)]) {
        let out = folder.appendingPathComponent("heard.raw")
        try X5.ffmpeg(["-i", url.path, "-map", "0:a:\(track)", "-ac", "1", "-ar", "48000", "-f", "s16le", "-y", out.path])
        let data = try Data(contentsOf: out)
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        return (Double(samples.count) / 48000, CV209.beeps(samples))
    }

    private func packets(_ url: URL, _ kind: StreamInfo.Kind, track: Int = 0) throws -> [(time: Double, length: Double, data: Data)] {
        let demuxer = try Demuxer(url: url)
        let found = demuxer.info.streams.filter { $0.kind == kind && !$0.isAttachedPicture }
        guard found.count > track else { return [] }
        let index = found[track].index
        demuxer.setActiveStreams([index])
        var all: [(Double, Double, Data)] = []
        while case .packet(let p) = demuxer.readPacket() {
            guard p.streamIndex == index else { continue }
            let q = p.pointer.pointee, tb = demuxer.timeBase(index)
            all.append((FFmpeg.seconds(q.pts, tb) ?? -1, FFmpeg.seconds(q.duration, tb) ?? 0, q.data.map { Data(bytes: $0, count: Int(q.size)) } ?? Data()))
        }
        return all
    }

    // MARK: Silence in holes

    /// A fault in the reception takes the packets of every sound track.
    func testTwoSoundTracksWithTheSameHole() throws {
        let whole = try film("two.mkv", ["-map", "0", "-map", "1", "-map", "1"] + h264 + ["-c:a:0", "ac3", "-c:a:1", "aac"])
        let source = try hole(whole, 4.2, 6.2, as: "twohole.mkv")
        let made = try run(source, .keepQuality, as: "two.mp4")
        for track in 0...1 {
            let sound = try heard(made.result.url, track: track).beeps
            XCTAssertEqual(sound.map(\.1), [0, 1, 2, 3, 4, 7, 8, 9, 10, 11], "track \(track)")
            for (place, number) in sound where number > 6 { XCTAssertEqual(place, Double(number), accuracy: 0.06, "track \(track), beep \(number)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("partial") }, [])
    }

    /// Sound with more than two channels taken out as it is: an M4A holds no E-AC-3.
    func testSoundWithSixChannelsAndAHoleIsStillTakenOut() throws {
        let whole = try film("six.mkv", h264 + ["-c:a", "aac", "-ac", "6"])
        let source = try hole(whole, 4.2, 6.2, as: "sixhole.mkv")
        let made = try run(source, .audioCopy, as: "six.m4a")
        XCTAssertEqual(try MediaProbe.probe(made.result.url).audioStreams.map(\.codecName), ["aac"])
        XCTAssertEqual(made.after, made.before, "\"exactly as it is in the video\"")
    }

    /// A stored time of a broadcast that is wrong stands for several pieces of sound; the picture tells it from a hole, but only when it is read.
    func testOneWrongTimeDoesNotFillSoundTakenOutWithSilence() throws {
        let air = try film("air.ts", h264 + ["-c:a", "mp2", "-b:a", "192k", "-streamid", "0:256", "-streamid", "1:257"])
        for by in [3.0, 30] {
            let source = folder.appendingPathComponent("moved.ts")
            try Self.moved(air, by: by, after: 5).write(to: source)
            for (preset, name) in [(ConvertPreset.audioAAC, "moved.m4a"), (.audioFLAC, "moved.flac")] {
                let made = try run(source, preset, as: name)
                XCTAssertEqual(try heard(made.result.url).seconds, 12, accuracy: 0.2, "\(preset), moved by \(by) s")
            }
        }
    }

    /// The first stored sound time more than `after` seconds into a film, moved.
    private static func moved(_ film: URL, by: Double, after: Double) throws -> Data {
        var d = try [UInt8](Data(contentsOf: film)), first: Int64?
        for p in stride(from: 0, to: d.count - 187, by: 188) where Int(d[p + 1] & 0x1F) << 8 | Int(d[p + 2]) == 257 && d[p + 1] & 0x40 != 0 {
            let t = p + 13 + (d[p + 3] & 0x20 != 0 ? 1 + Int(d[p + 4]) : 0)
            let high = Int64(d[t] >> 1 & 7) << 30 | Int64(d[t + 1]) << 22, low = Int64(d[t + 2] >> 1) << 15 | Int64(d[t + 3]) << 7 | Int64(d[t + 4] >> 1), pts = high | low
            first = first ?? pts
            guard pts - first! >= Int64(after * 90_000) else { continue }
            let n = pts + Int64(by * 90_000)
            d[t] = d[t] & 0xF1 | UInt8(n >> 30 & 7) << 1
            d[t + 1] = UInt8(n >> 22 & 0xFF); d[t + 2] = UInt8(n >> 15 & 0x7F) << 1 | 1; d[t + 3] = UInt8(n >> 7 & 0xFF); d[t + 4] = UInt8(n & 0x7F) << 1 | 1
            return Data(d)
        }
        return Data()
    }

    /// Monkey's Audio (as WMA Pro and Musepack) comes in packets of many pieces of which only the first has a time.
    func testSoundWhosePiecesHaveNoTimeKeepsItsLength() throws {
        let source = folder.appendingPathComponent("song.ape")
        try Self.ape(packets: 5).write(to: source)
        let length = 5.0 * 294_912 / 44_100
        for (preset, name) in [(ConvertPreset.audioAAC, "song.m4a"), (.audioALAC, "lossless.m4a"), (.audioOpus, "song.opus")] {
            guard let made = try? run(source, preset, preset == .audioOpus ? .opus : .ipod, as: name) else { XCTFail("\(name) was not made"); continue }
            let all = try packets(made.result.url, .audio)
            let last = try XCTUnwrap(all.last)
            XCTAssertEqual(last.time + last.length, length, accuracy: 0.06, "\(name): where the sound ends")
            let steps = zip(all, all.dropFirst()).map { $1.time - $0.time }
            XCTAssertGreaterThan(try XCTUnwrap(steps.dropLast().min()), (steps.max() ?? 0) / 2, "\(name): a piece that lasts no time")
            XCTAssertEqual(made.failed, [], name)
        }
    }

    /// Silence in Monkey's Audio 3.99 (its frames say "silence" and hold no sound), 6.7 s a packet.
    private static func ape(packets: Int) -> Data {
        var d = Data()
        func u16(_ v: Int) { d.append(contentsOf: [UInt8(v & 255), UInt8(v >> 8 & 255)]) }
        func u32(_ v: Int) { u16(v & 0xFFFF); u16(v >> 16 & 0xFFFF) }
        let frame = 32, start = 52 + 24 + 4 * packets
        d.append(contentsOf: Array("MAC ".utf8)); u16(3990); u16(0); u32(52); u32(24); u32(4 * packets); u32(0); u32(frame * packets); u32(0); u32(0)
        d.append(Data(count: 16))
        u16(2000); u16(0); u32(294_912); u32(294_912); u32(packets); u16(16); u16(2); u32(44_100)
        for n in 0..<packets { u32(start + n * frame) }
        for _ in 0..<packets { u32(0x8000_0000); u32(3); for _ in 0..<6 { u32(0) } }
        return d
    }

    /// The first try counts neither for the time left nor for the speed.
    func testTheTimeLeftOfASecondTryStartsAnew() throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "aac"])
        let source = try hole(whole, 9.2, 10.2, as: "late.mkv")
        final class Box: @unchecked Sendable { var opened = 0, last: ConvertProgress? }
        let box = Box()
        let made = try run(source, .keepQuality, as: "late.mp4", hook: { c in
            c.stageHook = { stage in
                if stage == .opened { box.opened += 1 }
                if stage == .midway, box.opened == 1 { Thread.sleep(forTimeInterval: 4) }
            }
            c.onProgress = { box.last = $0 }
        })
        XCTAssertEqual(box.opened, 2, "the film: it is made twice")
        XCTAssertNotEqual(made.after, made.before)
        XCTAssertLessThan(try XCTUnwrap(box.last).wall, 3, "the 4 s of the first try are in the second one's speed")
    }

    /// A clip whose start or end lies in the hole, copied and converted.
    func testAClipThatBeginsOrEndsInAHole() throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "aac"])
        let source = try hole(whole, 4.2, 6.2, as: "hole.mkv")
        // (A copy begins at the key picture before the place, each 2 s. A beep cut in two at the start is not counted: its pitch cannot be told.)
        for preset in [ConvertPreset.keepQuality, .appleHEVC] {
            for (from, until, numbers) in [(5.0, 9.5, [7, 8, 9]), (2.5, 5.0, [3, 4]), (3.5, 5.9, preset == .keepQuality ? [3, 4] : [4])] {
                let made = try run(source, preset, as: "c.mp4", from: from, until: until)
                let what = "\(preset) \(from) to \(until)", start = preset == .appleHEVC ? from : Double(Int(from / 2) * 2)
                XCTAssertEqual(made.failed, [], what)
                let beeps = try heard(made.result.url).beeps.filter { $0.0 > 0.1 }
                XCTAssertEqual(beeps.map(\.1), numbers, what)
                let sound = try packets(made.result.url, .audio).first?.time ?? 0
                for (place, number) in beeps { XCTAssertEqual(place + max(0, sound) + start, Double(number), accuracy: 0.06, "\(what): beep \(number)") }
            }
        }
    }

    /// Lossless sound stays lossless. (Holes in Apple Lossless and FLAC are not found: how long their packets are is not known.)
    func testLosslessSoundWithAHoleStaysLossless() throws {
        for (codec, container) in [("pcm_s16le", OutputContainer.mov), ("pcm_s24le", .mov)] {
            let whole = try film("\(codec).mkv", h264 + ["-c:a", codec])
            let source = try hole(whole, 4.2, 6.2, as: "\(codec)hole.mkv")
            let made = try run(source, .keepQuality, container, as: "\(codec).\(container.fileExtension)")
            let found = try MediaProbe.probe(made.result.url).audioStreams.map(\.codecName)
            XCTAssertTrue(["alac", "flac", "pcm_s16le", "pcm_s24le"].contains(found.first ?? ""), "\(codec) became \(found)")
            let sound = try heard(made.result.url).beeps
            for (place, number) in sound where number > 6 { XCTAssertEqual(place, Double(number), accuracy: 0.06, "\(codec), beep \(number)") }
        }
    }

    /// A picture that is written anew is not begun again for a hole near the end of a recording.
    func testARecordingIsNotEncodedTwice() throws {
        let whole = try film("whole.ts", ["-map", "0", "-map", "1", "-map", "1"] + h264 + ["-c:a:0", "ac3", "-c:a:1", "aac"])
        let source = try hole(whole, 10.6, 12.1, as: "hole.ts")
        for (from, until) in [(Double?.none, Double?.none), (4, 11.8), (1, 8)] {
            final class Box: @unchecked Sendable { var opened = 0 }
            let box = Box()
            let made = try run(source, .appleHEVC, as: "r.mp4", from: from, until: until, hook: { $0.stageHook = { if $0 == .opened { box.opened += 1 } } })
            XCTAssertEqual(box.opened, 1, "\(String(describing: from))")
            XCTAssertEqual(made.after == made.before, until == 8, "\(String(describing: from))")
            for track in 0...1 { for (place, number) in try heard(made.result.url, track: track).beeps.dropFirst() { XCTAssertEqual(place, Double(number) - (from ?? 0), accuracy: 0.06, "track \(track), beep \(number)") } }
        }
    }

    /// Six channels stay six where a copied track is written anew.
    func testSixChannelsStaySixBehindAHole() throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "ac3", "-ac", "6"])
        let made = try run(try hole(whole, 4.2, 6.2, as: "hole.mkv"), .keepQuality, as: "six.mp4")
        XCTAssertEqual(try MediaProbe.probe(made.result.url).audioStreams.map { "\($0.codecName) \($0.channels)" }, ["eac3 6"])
        for (place, number) in try heard(made.result.url).beeps { XCTAssertEqual(place, Double(number), accuracy: 0.06, "beep \(number)") }
    }

    /// The very last piece of sound, behind a hole: nothing after it says whether its time is right. It is heard all the same.
    func testTheLastPieceBehindAHoleIsHeard() throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "aac"])
        let last = try XCTUnwrap(packets(whole, .audio).last).time
        let source = try hole(whole, 8, last - 0.01, as: "end.mkv")
        XCTAssertEqual(try heard(try run(source, .audioFLAC, as: "end.flac").result.url).seconds, try heard(source).seconds, accuracy: 0.001)
    }

    /// Many small losses add up. None is a hole by itself.
    func testManySmallLossesDoNotAddUp() throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "aac"]), source = folder.appendingPathComponent("lossy.mkv")
        try X5.ffmpeg(["-i", whole.path, "-map", "0", "-c", "copy", "-bsf:a", "noise=drop='eq(mod(n,12),7)'", "-y", source.path])
        for (preset, name) in [(ConvertPreset.keepQuality, "lossy.mp4"), (.appleHEVC, "lossy2.mp4"), (.audioAAC, "lossy.m4a")] {
            let last = try XCTUnwrap(heard(try run(source, preset, as: name).result.url).beeps.last)
            XCTAssertEqual(last.1, 11, name)
            XCTAssertEqual(last.0, 11, accuracy: 0.12, name)
        }
    }

    /// One wrong time of copied sound is no reason to write it anew.
    func testOneWrongTimeDoesNotRewriteCopiedSound() throws {
        let air = try film("air.ts", h264 + ["-c:a", "aac", "-b:a", "128k", "-streamid", "0:256", "-streamid", "1:257"])
        for by in [3.0, 30, -3] {
            let source = folder.appendingPathComponent("moved.ts")
            try Self.moved(air, by: by, after: 5).write(to: source)
            let made = try run(source, .keepQuality, as: "moved.mp4")
            XCTAssertEqual(made.after, made.before, "moved by \(by) s")
            XCTAssertEqual(try heard(made.result.url).seconds, 12, accuracy: 0.2, "moved by \(by) s")
        }
    }

    /// HE-AAC says half as many samples as are heard: that is no hole after every piece.
    func testHEAACIsStillCopied() throws {
        let sound = folder.appendingPathComponent("he.m4a")
        try X5.ffmpeg(["-f", "lavfi", "-t", "12", "-i", "sine=r=48000", "-ac", "2", "-c:a", "aac_at", "-profile:a", "4", "-b:a", "48k", "-y", sound.path])
        for name in ["he.mkv", "he.ts", "he.mp4"] {
            let source = folder.appendingPathComponent(name)
            try X5.ffmpeg(["-f", "lavfi", "-t", "12", "-i", "testsrc2=s=160x90:r=25", "-i", sound.path, "-map", "0", "-map", "1"] + h264 + ["-c:a", "copy", "-y", source.path])
            let made = try run(source, .keepQuality, .mov, as: name + ".mov")
            XCTAssertEqual(made.after, made.before, name)
        }
    }

    /// What the sheet and the command line say of MP3 in an MP4.
    func testTheRewrittenMP3IsSaidBefore() throws {
        let source = try film("mp3.mkv", h264 + ["-c:a", "libmp3lame"])
        let plan = ConvertPlanner.plan(info: try MediaProbe.probe(source), request: ConvertRequest(source: source, destination: folder.appendingPathComponent("x.mp4"), preset: .keepQuality), sourceBytes: nil)
        print("CV209C said: \(plan.notes) \(plan.tracks.map(\.actionDescription))")
        XCTAssertTrue(plan.notes.contains { $0.contains("MP3") && $0.contains("AAC") }, "\(plan.notes)")
    }

    /// In the queue: one that is made twice is said to be, one canceled in its second round leaves nothing, and the next one goes on.
    @MainActor func testTheQueueMakesOneTwiceAndGoesOn() async throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "ac3"])
        let source = try hole(whole, 4.2, 6.2, as: "hole.mkv")
        let there = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        let queue = ConversionQueue()
        final class Box: @unchecked Sendable { var opened = 0 }
        queue.runner = { _, converter in
            let box = Box(), stops = converter.request.destination.lastPathComponent == "b.mp4"
            converter.stageHook = { [weak converter] stage in
                if stage == .opened { box.opened += 1 }
                if stops, stage == .midway, box.opened == 2 { converter?.cancel() }
            }
            return try converter.run()
        }
        for (film, name) in [(source, "a.mp4"), (source, "b.mp4"), (whole, "c.mp4")] { queue.enqueue(ConvertRequest(source: film, destination: folder.appendingPathComponent(name), preset: .keepQuality)) }
        let deadline = Date().addingTimeInterval(60)
        while queue.hasActive, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(queue.jobs.map(\.state), [.finished, .cancelled, .finished])
        XCTAssertEqual(queue.jobs.map { $0.failedChecks.map(\.name) }, [[], [], []])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)).subtracting(there), ["a.mp4", "c.mp4"])
        XCTAssertEqual(queue.jobs.first { $0.request.destination.lastPathComponent == "a.mp4" }?.result?.rewroteSound, true, "the finished job says that silence was put in")
        XCTAssertEqual(queue.jobs.first { $0.request.destination.lastPathComponent == "c.mp4" }?.result?.rewroteSound, false)
        let said = queue.jobs.first { $0.request.destination.lastPathComponent == "a.mp4" }?.plan?.tracks.map(\.actionDescription) ?? []
        XCTAssertTrue(said.contains { $0.contains("aac") }, "the job says what was done to the sound: \(said)")
    }

    /// A cancel in the second try, at each stage, leaves nothing.
    func testACancelInTheSecondTryLeavesNothing() throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "aac"])
        let source = try hole(whole, 4.2, 6.2, as: "hole.mkv")
        let there = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        for stage in MediaConverter.Stage.allCases {
            final class Box: @unchecked Sendable { var opened = 0 }
            let box = Box()
            XCTAssertThrowsError(try run(source, .keepQuality, as: "c.mp4", hook: { c in
                c.stageHook = { [weak c] s in if s == .opened { box.opened += 1 }; if s == stage, box.opened == 2 { c?.cancel() } }
            }), "\(stage)") { XCTAssertEqual($0 as? ConvertError, .cancelled, "\(stage)") }
            XCTAssertEqual(box.opened, 2)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), there, "\(stage)")
        }
    }

    /// An hour at 44.1 kHz in a file whose times are whole milliseconds: nothing adds up to a hole. (Three hours were tried once and passed too.)
    func testAnHourOfRoundedTimesHasNoHole() throws {
        let short = folder.appendingPathComponent("m.m4a"), source = folder.appendingPathComponent("long.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-t", "60", "-i", "sine=r=44100", "-c:a", "aac", "-b:a", "32k", "-y", short.path])
        try X5.ffmpeg(["-stream_loop", "59", "-i", short.path, "-f", "lavfi", "-t", "3600", "-i", "color=s=32x32:r=1", "-map", "1", "-map", "0", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "copy", "-y", source.path])
        let before = try packets(source, .audio)
        let copy = try run(source, .keepQuality, as: "long.mp4")
        XCTAssertEqual(copy.after, copy.before)
        let made = try run(source, .audioAAC, as: "long.m4a")
        let after = try packets(made.result.url, .audio)
        XCTAssertEqual(Double(after.count), Double(before.count), accuracy: 4)
    }

    /// libavcodec does not say how long an E-AC-3 piece is: a hole was never seen.
    func testAHoleInEAC3IsFound() throws {
        let whole = try film("whole.mkv", h264 + ["-c:a", "eac3"])
        let source = try hole(whole, 4.2, 6.2, as: "hole.mkv")
        let made = try run(source, .keepQuality, as: "e.mp4")
        XCTAssertTrue(made.result.rewroteSound)
        let sound = try heard(made.result.url).beeps
        XCTAssertEqual(sound.map(\.1), [0, 1, 2, 3, 4, 7, 8, 9, 10, 11])
        for (place, number) in sound where number > 6 { XCTAssertEqual(place, Double(number), accuracy: 0.06, "beep \(number)") }
    }

    // MARK: Text

    private static let assHead = """
        [Script Info]
        ScriptType: v4.00+

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,16,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1
        Style: Sign,Arial,40,&H000000FF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,8,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """

    private static func clock(_ t: Double) -> String { let c = Int((t * 100).rounded()); return String(format: "%d:%02d:%02d.%02d", c / 360_000, c / 6000 % 60, c / 100 % 60, c % 100) }

    private func subtitled(_ name: String, seconds: Int = 12, _ lines: [(Double, Double, String, String)]) throws -> URL {
        let text = folder.appendingPathComponent(name + ".ass")
        try (Self.assHead + lines.map { "Dialogue: 0,\(Self.clock($0.0)),\(Self.clock($0.1)),\($0.2),,0,0,0,,\($0.3)\n" }.joined()).write(to: text, atomically: true, encoding: .utf8)
        return try film(name + ".mkv", seconds: seconds, ["-map", "0", "-map", "1", "-map", "2"] + h264 + ["-c:a", "aac", "-c:s", "copy"], more: ["-i", text.path])
    }

    private func words(_ url: URL) throws -> [(time: Double, length: Double, text: String)] {
        try packets(url, .subtitle).compactMap { p in
            guard p.data.count > 2 else { return nil }
            let n = Int(p.data[0]) << 8 | Int(p.data[1])
            return (p.time, p.length, String(decoding: p.data.dropFirst(2).prefix(n), as: UTF8.self))
        }
    }

    /// Animated films draw one sign with several lines of the same words over each other (an outline, a glow, the face).
    func testLayersOfOneSignAreOneLine() throws {
        let source = try subtitled("layers", (0..<4).map { (2, 5, "Sign", "{\\pos(80,20)\\blur\($0)}CLOSED") } + [(3, 4, "Default", "Is it open?")])
        let shown = try words(try run(source, .keepQuality, as: "layers.mp4").result.url)
        XCTAssertEqual(shown.map { $0.text.components(separatedBy: "\n").filter { $0 == "CLOSED" }.count }, [1, 1, 1], "\(shown)")
    }

    /// Each line keeps its own look: a sign's size, color and slant do not run on into the speech below it.
    func testALineBesideASignKeepsItsOwnLook() throws {
        let source = try subtitled("look", [(2, 5, "Default", "{\\i1\\fs60\\c&H0000FF&}SIGN"), (3, 4, "Default", "speech")])
        let made = try run(source, .keepQuality, as: "look.mp4").result.url
        let ass = folder.appendingPathComponent("look.ass")
        try X5.ffmpeg(["-i", made.path, "-map", "0:s", "-y", ass.path])
        let both = try XCTUnwrap(String(contentsOf: ass, encoding: .utf8).components(separatedBy: "\n").first { $0.contains("SIGN") && $0.contains("speech") })
        let after = try XCTUnwrap(both.components(separatedBy: "SIGN").last)
        XCTAssertTrue(after.contains("{\\r}speech") || after.contains("\\i0"), both)
    }

    /// Two hundred lines at once, each beginning a little after the other, for the whole of a song: nothing is lost, and the file stays in bounds.
    func testTwoHundredLinesAtOnce() throws {
        let source = try subtitled("many", (0..<200).map { (2 + Double($0) * 0.02, 10, "Default", "{\\k5}Line number \($0) of a sign with many words in it, so that it is as long as a line may well be") })
        let made = try run(source, .keepQuality, as: "many.mp4")
        let shown = try words(made.result.url)
        let all = try XCTUnwrap(shown.first { $0.time <= 9 && 9 < $0.time + $0.length }, "nothing shows at 9 s: \(shown.suffix(3).map { ($0.time, $0.length) })").text
        XCTAssertTrue(all.contains("number 0 ") && all.contains("number 199 "))
        print("CV209C 200 lines: \(try packets(made.result.url, .subtitle).reduce(0) { $0 + $1.data.count }) bytes of text in \(shown.count) pieces")
    }

    /// The end of one line is the start of the next, a line without words, one that ends with the cut, one from before it.
    func testLinesAtTheEdges() throws {
        let source = try subtitled("edges", [(1, 3, "Default", "one"), (3, 4, "Default", "two"), (4, 4.5, "Default", ""), (5, 5.02, "Default", "blink"), (6, 11, "Default", "long, with, commas"), (7, 8, "Default", "short")])
        let whole = try words(try run(source, .keepQuality, as: "edges.mp4").result.url).filter { !$0.text.isEmpty }
        XCTAssertEqual(whole.map(\.text), ["one", "two", "blink", "long, with, commas", "long, with, commas\nshort", "long, with, commas"])
        for (line, start) in zip(whole, [1, 3, 5, 6, 7, 8]) { XCTAssertEqual(line.time, Double(start), accuracy: 0.002) }
        let cut = try words(try run(source, .appleHEVC, as: "cut.mp4", from: 2, until: 7.5).result.url).filter { !$0.text.isEmpty }
        // (The line that began before the cut is not read: so it was before.)
        XCTAssertEqual(cut.map(\.text), ["two", "blink", "long, with, commas", "long, with, commas\nshort"])
        for (line, start) in zip(cut, [1, 3, 4, 5]) { XCTAssertEqual(line.time, Double(start), accuracy: 0.002) }
        XCTAssertEqual(try XCTUnwrap(cut.last).time + XCTUnwrap(cut.last).length, 5.5, accuracy: 0.05)
    }

    // MARK: Covers

    /// Two covers, one of them a PNG, from an MP4 and on from the Matroska file made of it: each is there, byte for byte, and Reel shows the first.
    func testTwoCoversStayWhole() throws {
        let red = folder.appendingPathComponent("red.jpg"), blue = folder.appendingPathComponent("blue.png")
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=red:s=60x90", "-frames:v", "1", "-y", red.path])
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=blue:s=90x60", "-frames:v", "1", "-y", blue.path])
        let source = try film("bought.mp4", ["-map", "0", "-map", "1", "-map", "2", "-map", "3", "-disposition:v:1", "attached_pic", "-disposition:v:2", "attached_pic", "-c:v:0", "libx264", "-pix_fmt:v:0", "yuv420p", "-c:v:1", "copy", "-c:v:2", "copy", "-c:a", "aac"], more: ["-i", red.path, "-i", blue.path])
        let first = try run(source, .keepQuality, .matroska, as: "one.mkv"), second = try run(first.result.url, .keepQuality, .matroska, as: "two.mkv"), back = try run(second.result.url, .keepQuality, .mp4, as: "back.mp4")
        for made in [first, second, back] {
            let name = made.result.url.lastPathComponent
            XCTAssertEqual(made.failed, [], name)
            XCTAssertEqual(try MediaProbe.probe(made.result.url).streams.filter(\.isAttachedPicture).map(\.codecName), ["mjpeg", "png"], name)
            for (n, file) in [red, blue].enumerated() {
                let out = folder.appendingPathComponent("out.bin")
                try X5.ffmpeg(["-i", made.result.url.path, "-map", "0:v:\(n + 1)", "-c", "copy", "-f", "image2pipe", "-y", out.path])
                XCTAssertEqual(try Data(contentsOf: out), try Data(contentsOf: file), "\(name) cover \(n)")
            }
        }
        // Players look for "small_cover" and "cover_land" by name.
        let named = folder.appendingPathComponent("named.mkv")
        try X5.ffmpeg(["-i", first.result.url.path, "-map", "0:v:0", "-map", "0:a", "-c", "copy", "-attach", red.path, "-metadata:s:t:0", "mimetype=image/jpeg", "-metadata:s:t:0", "filename=cover.jpg",
                       "-attach", blue.path, "-metadata:s:t:1", "mimetype=image/png", "-metadata:s:t:1", "filename=cover_land.png", "-y", named.path])
        let copy = try run(named, .keepQuality, .matroska, as: "named2.mkv").result.url
        XCTAssertEqual(try K15.ffprobe(["-show_entries", "stream_tags=filename", "-of", "csv=p=0", copy.path]).split(separator: "\n").map(String.init), ["cover.jpg", "cover_land.png"])
    }

    // MARK: Pictures

    /// A clip that begins at an open group (a key picture with pictures shown before it), in each file type.
    func testAClipOfAnOpenGroupBeginsWithItsPicture() throws {
        for (name, args) in [("open.mkv", ["-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-g", "50", "-bf", "3", "-x264-params", "open-gop=1:scenecut=0", "-c:a", "aac"]),
                             ("open.ts", ["-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-g", "50", "-bf", "3", "-x264-params", "open-gop=1:scenecut=0", "-c:a", "mp2"]),
                             ("hevc.mp4", ["-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-x265-params", "log-level=error:keyint=50:bframes=3:open-gop=1", "-c:a", "aac"]),
                             ("mpeg2.ts", ["-c:v", "mpeg2video", "-g", "12", "-bf", "2", "-c:a", "mp2"])] {
            let source = try film(name, args)
            for container in [OutputContainer.mp4, .mov, .matroska] {
                let made = try run(source, .keepQuality, container, as: "clip.\(container.fileExtension)", from: 5.3, until: 9.7)
                let what = "\(name) to \(container)"
                XCTAssertEqual(made.failed, [], what)
                let pictures = try packets(made.result.url, .video).map(\.time).sorted()
                let sound = try packets(made.result.url, .audio).map(\.time)
                XCTAssertEqual(try XCTUnwrap(pictures.first), 0, accuracy: 0.0015, what)
                XCTAssertLessThan(try XCTUnwrap(sound.first), 0.05, what)
                XCTAssertGreaterThan(try XCTUnwrap(sound.first), -0.05, what)
                // (The last picture before the end can lack the one shown before it.)
                for (a, b) in zip(pictures, pictures.dropFirst().dropLast()) { XCTAssertEqual(b - a, 0.04, accuracy: 0.003, "\(what) at \(a)") }
                // Where the sound lies against the picture: the first beep, against the source by the same reading.
                let first = try XCTUnwrap(heard(made.result.url).beeps.first { $0.0 > 0.2 })
                let begins = Double(first.1) - first.0
                XCTAssertTrue((3.9...5.31).contains(begins), "\(what): begins at \(begins)")
                XCTAssertEqual((begins * 25).rounded() / 25, begins, accuracy: 0.03, what)
            }
        }
    }

    /// Pictures and sound with equal or rounded times go into a Matroska file as they were.
    func testShortPicturesKeepTheirTimesInAMatroskaFile() throws {
        let source = folder.appendingPathComponent("fast.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-t", "2", "-i", "testsrc2=s=160x90:r=1200", "-c:v", "libx264", "-preset", "ultrafast", "-bf", "2", "-video_track_timescale", "120000", "-y", source.path])
        let made = try run(source, .keepQuality, .matroska, as: "fast.mkv")
        let before = try packets(source, .video), after = try packets(made.result.url, .video)
        XCTAssertEqual(before.count, after.count)
        for (a, b) in zip(before, after) { XCTAssertEqual(a.time, b.time, accuracy: 0.002) }
    }

    // MARK: Tracks without sound

    /// A second sound track that begins a while after the first (a second language that comes with the film, not before it).
    func testASecondTrackThatBeginsLateIsNotCalledSilent() throws {
        let both = try film("both.ts", seconds: 60, ["-map", "0", "-map", "1", "-map", "1"] + h264 + ["-c:a:0", "mp2", "-c:a:1", "mp2", "-streamid", "0:256", "-streamid", "1:257", "-streamid", "2:258"])
        let bytes = try [UInt8](Data(contentsOf: both)), source = folder.appendingPathComponent("late.ts")
        var kept = Data()
        for at in stride(from: 0, to: bytes.count - 187, by: 188) where Int(bytes[at + 1] & 31) << 8 | Int(bytes[at + 2]) != 258 || at > bytes.count * 2 / 3 { kept.append(contentsOf: bytes[at..<at + 188]) }
        try kept.write(to: source)
        let made = try run(source, .appleHEVC, as: "late.mp4")
        let said = made.before.tracks.map { "\($0.sourceIndex) \($0.actionDescription)" }
        XCTAssertEqual(try MediaProbe.probe(made.result.url).audioStreams.count, 2, "\(said)")
    }
}
