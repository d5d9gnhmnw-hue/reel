import AVFoundation
import XCTest
@testable import Reel

/// Check of lane A205: what a clip of a recording that stands still must not lose beside its cure. No hardware encoder: the re-encoding tests put libx264 into
/// the finished plan (its pictures come from ffv1, which is decoded into memory).
final class HuntCheckA205Tests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("checka205") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// Packets in the order they lie in the file.
    private func order(_ url: URL) throws -> [(picture: Bool, time: Double)] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-show_entries", "packet=codec_type,pts_time,pos", "-of", "csv=p=0", url.path]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").compactMap { line -> (Bool, Double, Int)? in
            let f = line.split(separator: ",").map(String.init)
            guard f.count >= 3, let t = Double(f[1]), let pos = Int(f[2]) else { return nil }
            return (f[0] == "video", t, pos)
        }.sorted { $0.2 < $1.2 }.map { ($0.0, $0.1) }
    }

    private func convert(_ source: URL, _ from: Double?, _ to: Double?, copy: Bool, container: OutputContainer = .mp4, label: String) throws -> (url: URL, length: Double, failed: [String]) {
        let out = scratch.appendingPathComponent("\(label).\(container == .matroska ? "mkv" : "mp4")")
        var r = ConvertRequest(source: source, destination: out, preset: copy ? .keepQuality : .appleHEVC)
        r.container = container; r.from = from; r.to = to; r.isClip = true
        let info = try MediaProbe.probe(source)
        var plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        if !copy {
            for i in plan.tracks.indices {
                if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = "libx264"; v.tenBit = false; plan.tracks[i].action = .encodeVideo(v) }
            }
        }
        let converter = MediaConverter(request: r, info: info, plan: plan)
        converter.storesInShownOrderForTests = true
        let result = try converter.run()
        let failed = ConvertVerify.verify(plan: plan, source: info, request: r, output: result.url, measuredSeconds: result.mediaSeconds)
            .filter { !$0.passed && $0.name != "Picture codec" && $0.name != "HEVC tag" }.map { "\($0.name): \($0.detail)" }
        return (out, try MediaProbe.probe(out).duration, failed)
    }

    private func film(_ name: String, rate: String, seconds: Int, _ args: [String], sound: Bool = true) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x176:rate=\(rate):duration=\(seconds)"] + (sound ? ["-f", "lavfi", "-i", "sine=d=\(seconds)", "-c:a", "aac"] : []) + (args.contains("-pix_fmt") ? args : args + ["-pix_fmt", "yuv420p"]) + ["-y", url.path])
        return url
    }

    /// A Matroska file is read in the order it is written: a picture that lies behind 30 s of sound comes late, and a jump to it loses that sound.
    @MainActor
    func testACopiedMatroskaClipKeepsPictureAndSoundTogether() throws {
        let source = try film("slides.mp4", rate: "10", seconds: 62, ["-vf", "select='lt(t,2)+between(t,20,20.05)+gte(t,60)'", "-fps_mode", "vfr", "-c:v", "libx264", "-bf", "0", "-g", "10"])
        let clip = try convert(source, nil, 61, copy: true, container: .matroska, label: "slides").url
        var sound = 0.0, late = 0.0
        for p in try order(clip) { if p.picture { late = max(late, sound - p.time) } else { sound = max(sound, p.time) } }
        XCTAssertLessThan(late, 10, "a picture lies behind sound that is heard this many seconds later")
        let e = try HybridEngine(url: clip, options: EngineOptions())
        defer { e.shutdown() }
        e.volume = 0
        e.load()
        K6.spin(8) { e.diagnostics.videoFrames > 0 }
        e.seek(to: 30)
        K6.spin(8) { e.firstFrameSpan != nil && e.lastSeekFirstFrameMs != nil && e.firstAudioTimestamp != nil }
        XCTAssertEqual(e.firstAudioTimestamp ?? -1, 30, accuracy: 0.6, "the first sound after a jump to 30 s")
    }

    /// A download that was broken off states its whole length. A clip that reaches behind what is there ends with it, and one wholly behind it is refused.
    func testAClipDoesNotGoOnBehindTheEndOfAFileThatIsCutShort() throws {
        for sound in [true, false] {
            let whole = try film("whole\(sound).mkv", rate: "25", seconds: 60, ["-c:v", "ffv1"], sound: sound)
            let half = scratch.appendingPathComponent("half\(sound).mkv")
            let data = try Data(contentsOf: whole)
            try data.prefix(data.count / 2).write(to: half)
            let there = try order(half).map(\.time).max() ?? 0
            XCTAssertEqual(try convert(half, 20, 50, copy: false, label: "reaches\(sound)").length, there - 20, accuracy: 0.2)
            XCTAssertThrowsError(try convert(half, 40, 50, copy: false, label: "behind\(sound)"))
        }
    }

    /// Very few pictures: Reel's own recording of a still screen (one a second), a slide show (one every twenty seconds).
    func testAClipOfVeryFewPicturesEndsWhereItWasCut() throws {
        let own = try film("own.mov", rate: "1", seconds: 12, ["-c:v", "ffv1"]), show = try film("show.mov", rate: "1/20", seconds: 80, ["-c:v", "ffv1"])
        for (url, from, to) in [(own, 2.1, 6.1), (own, 2.1, 6.9), (own, 0, 5.05), (show, 5, 15), (show, 5, 25), (show, 0, 30)] {
            let made = try convert(url, from > 0 ? from : nil, to, copy: false, label: "few\(url.lastPathComponent)\(from)-\(to)")
            XCTAssertEqual(made.length, to - from, accuracy: 0.11, "\(url.lastPathComponent) \(from) to \(to)")
            XCTAssertEqual(made.failed, [])
        }
        XCTAssertEqual(try convert(show, nil, nil, copy: false, label: "all").length, 80, accuracy: 0.11)
        let five = try film("five.mov", rate: "5", seconds: 6, ["-c:v", "ffv1"])
        XCTAssertEqual(try convert(five, nil, nil, copy: false, label: "five").length, 6, accuracy: 0.11)
    }

    /// A broadcast recorded from the middle of a group of pictures: the original shows no picture before its first key picture either, so nothing is missing.
    func testTheCheckIsQuietForABroadcastThatBeginsInAGroup() throws {
        let whole = try film("whole.ts", rate: "25", seconds: 14, ["-c:v", "libx264", "-g", "100", "-keyint_min", "100", "-sc_threshold", "0", "-bf", "2", "-pix_fmt", "yuv420p10le", "-c:a", "mp2"])
        let data = try Data(contentsOf: whole)
        let url = scratch.appendingPathComponent("middle.ts")
        for share in [8, 10, 12, 14, 18] {   // whether the times before the first key picture count depends on where the cut falls
            try data.suffix(from: data.count / share / 188 * 188).write(to: url)
            let info = try MediaProbe.probe(url), made = try convert(url, 0.3, 6.3, copy: false, label: "group\(share)")
            let picture = try order(made.url).first { $0.picture }?.time ?? -1
            print(String(format: "CHECK group 1/%d: the original's picture is said to begin at %.2f s, its sound at %.2f s; the clip's picture at %.2f s; %@", share, info.primaryVideo?.startTime ?? -1,
                         info.audioStreams.first?.startTime ?? -1, picture, made.failed.description))
            XCTAssertEqual(made.failed, [], "1/\(share)")
        }
    }

    /// B pictures and a cut right behind a still: a picture past the cut is kept because others are built on it, but not its six seconds.
    func testACopiedClipWithBPicturesIsNotLongerInTheSystemPlayer() async throws {
        let source = try film("b.mp4", rate: "10", seconds: 10, ["-vf", "select='lt(t,2)+gte(t,8)'", "-fps_mode", "vfr", "-c:v", "libx264", "-bf", "3", "-b_strategy", "0", "-g", "20"], sound: false)
        for to in [8.15, 8.35, 8.55] {
            let made = try convert(source, nil, to, copy: true, label: "b\(to)")
            let seconds = try await AVURLAsset(url: made.url).load(.duration).seconds
            XCTAssertEqual(seconds, to, accuracy: 0.45, "0 to \(to)")
        }
    }
}
