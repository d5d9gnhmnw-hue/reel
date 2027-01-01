import Foundation
import XCTest
@testable import Reel

/// What the tests of lane K15 share: conversions run directly, and ffprobe's view of a file.
enum K15 {
    static func ffprobe(_ args: [String]) throws -> String {
        let tool = "/opt/homebrew/bin/ffprobe"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: tool), "ffprobe is not installed")
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-v", "error"] + args
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text
    }

    struct PacketLine { var pts = Double.nan, duration = 0.0, position = 0, size = 0, isKey = false }

    /// The packets of a track ("v:0") in the order they are stored.
    static func packets(_ url: URL, _ track: String) throws -> [PacketLine] {
        try ffprobe(["-select_streams", track, "-show_entries", "packet=pts_time,duration_time,pos,size,flags", "-of", "default=nk=0", url.path])
            .components(separatedBy: "[/PACKET]").compactMap { block in
                var line = PacketLine(), any = false
                for row in block.split(separator: "\n") {
                    let part = row.split(separator: "=", maxSplits: 1)
                    guard part.count == 2 else { continue }
                    any = true
                    switch part[0] {
                    case "pts_time": line.pts = Double(part[1]) ?? .nan
                    case "duration_time": line.duration = Double(part[1]) ?? 0
                    case "pos": line.position = Int(part[1]) ?? 0
                    case "size": line.size = Int(part[1]) ?? 0
                    case "flags": line.isKey = part[1].hasPrefix("K")
                    default: break
                    }
                }
                return any ? line : nil
            }
    }

    struct Made { var result: ConvertResult, plan: ConvertPlan, failed: [ConvertVerify.Check] }

    static func convert(_ source: URL, _ preset: ConvertPreset, _ container: OutputContainer = .mp4, to out: URL, from: Double? = nil) throws -> Made {
        var request = ConvertRequest(source: source, destination: out, preset: preset)
        request.container = container
        request.from = from
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        let checks = ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds)
        return Made(result: result, plan: plan, failed: checks.filter { !$0.passed })
    }
}

/// Lane K15, copies (Keep Quality): the times of the first pictures (X3) and a subtitle line stored out of order (X5).
final class HuntK15CopyTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("k15-copy") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func film(_ name: String, _ codec: [String], sound: Bool) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=6", "-f", "lavfi", "-i", "sine=d=6:r=48000"]
            + codec + ["-pix_fmt", "yuv420p", "-g", "25"] + (sound ? ["-c:a", "aac"] : ["-an"]) + ["-map", "0:v"] + (sound ? ["-map", "1:a"] : []) + ["-y", url.path])
        return url
    }
    private let h264 = ["-c:v", "libx264", "-preset", "veryfast", "-bf", "2"]
    private let hevc = ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "bframes=4:b-adapt=0:log-level=none"]

    private func assertTimes(_ copy: [K15.PacketLine], _ source: [K15.PacketLine], start: Double = 0, _ name: String) {
        XCTAssertEqual(copy.count, source.count, name)
        for (n, (a, b)) in zip(copy, source).enumerated() where abs(a.pts - (b.pts - start)) > 0.0011 {
            XCTFail("\(name): picture \(n) is shown at \(a.pts), not at \(b.pts - start)")
            return
        }
    }

    /// Matroska stores no decode times. Filled in with the shown ones, they moved the first pictures of every copy.
    func testEveryPictureOfAMatroskaFileKeepsItsTimeInACopy() throws {
        for (codec, options) in [("h264", h264), ("hevc", hevc)] {
            for sound in [false, true] {
                let source = try film("\(codec)-\(sound).mkv", options, sound: sound)
                let pictures = try K15.packets(source, "v:0")
                XCTAssertEqual(pictures.count, 150)
                XCTAssertNotEqual(pictures.map(\.pts), pictures.map(\.pts).sorted(), "the fixture stores its pictures in another order than they are shown")
                for container in [OutputContainer.mp4, .mov, .matroska] {
                    let name = "\(codec) \(sound ? "with sound" : "silent") to \(container)"
                    let out = scratch.appendingPathComponent("\(codec)-\(sound)-copy.\(container.fileExtension)")
                    let made = try K15.convert(source, .keepQuality, container, to: out)
                    assertTimes(try K15.packets(out, "v:0"), pictures, name)
                    XCTAssertEqual(try MediaProbe.probe(out).duration, 6, accuracy: 0.03, name)
                    if !sound { XCTAssertEqual(made.result.mediaSeconds, 6, accuracy: 0.03, "\(name): the length it was measured to have") }
                    XCTAssertEqual(made.failed.map { "\($0.name): \($0.detail)" }, [], name)
                    if sound { assertTimes(try K15.packets(out, "a:0"), try K15.packets(source, "a:0"), "\(name), the sound") }
                }
            }
        }
    }

    /// The same for a part of the file: it starts with the key picture before the chosen time.
    func testEveryPictureOfAPartKeepsItsTime() throws {
        for sound in [false, true] {
            let source = try film("part-\(sound).mkv", h264, sound: sound)
            let pictures = try K15.packets(source, "v:0")
            let first = try XCTUnwrap(pictures.firstIndex { $0.isKey && $0.pts > 1.9 })
            XCTAssertEqual(pictures[first].pts, 2, accuracy: 0.001)
            for container in [OutputContainer.mp4, .mov, .matroska] {
                let out = scratch.appendingPathComponent("part-\(sound)-copy.\(container.fileExtension)")
                _ = try K15.convert(source, .keepQuality, container, to: out, from: 2.5)
                assertTimes(try K15.packets(out, "v:0"), Array(pictures[first...]), start: 2, "part, \(sound ? "with sound" : "silent"), to \(container)")
                if sound { XCTAssertEqual(try XCTUnwrap(try K15.packets(out, "a:0").first).pts, 0, accuracy: 0.03, "the sound starts with the picture") }
            }
        }
    }

    /// Three lines, the last of them stored 0.62 s before the second: the copy ended "Invalid argument" and nothing was left.
    func testASubtitleLineStoredOutOfOrderDoesNotEndTheCopy() throws {
        let text = scratch.appendingPathComponent("lines.srt"), source = scratch.appendingPathComponent("lines.mkv")
        try "1\n00:00:01,000 --> 00:00:02,000\nLine one\n\n2\n00:00:03,000 --> 00:00:04,000\nLine two\n\n3\n00:00:04,500 --> 00:00:05,500\nLine three\n".write(to: text, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=6", "-i", text.path, "-c:v", "libx264", "-g", "250", "-c:s", "srt", "-f", "matroska", "-write_crc32", "0", "-y", source.path])
        // The time of a line is the two bytes in front of its flags and its words, counted from the start of the cluster.
        var bytes = try Data(contentsOf: source)
        let words = try XCTUnwrap(bytes.range(of: Data("Line three".utf8))).lowerBound
        let stored = Int(bytes[words - 3]) << 8 | Int(bytes[words - 2]), moved = stored - 4500 + 2380
        XCTAssertGreaterThan(moved, 0, "the line lies in the first cluster")
        bytes[words - 3] = UInt8(moved >> 8)
        bytes[words - 2] = UInt8(moved & 0xFF)
        try bytes.write(to: source)
        XCTAssertEqual(try K15.packets(source, "s:0").map(\.pts), [1, 3, 2.38], "the fixture")

        for container in [OutputContainer.matroska, .mp4] {
            let out = scratch.appendingPathComponent("lines-copy.\(container.fileExtension)")
            let made = try K15.convert(source, .keepQuality, container, to: out)
            XCTAssertEqual(made.failed.map(\.name), [])
            // (In an MP4 the time between two lines is a line without words.)
            let lines = try K15.packets(out, "s:0").filter { $0.size > 2 }
            // Matroska: the late line follows the one before it (3.0 s) and ends at 3.38 s. An MP4 holds lines that show together as one piece:
            // line one at 1.0 s, line three alone from its true 2.38 s, both lines from 3.0 to 3.38 s, then line two alone until 4.0 s.
            let mp4 = container == .mp4
            XCTAssertEqual(lines.map(\.pts), mp4 ? [1, 2.38, 3, 3.38] : [1, 3, 3], "\(container)")
            let last = try XCTUnwrap(lines.last)
            XCTAssertEqual(last.pts + last.duration, mp4 ? 4 : 3.38, accuracy: 0.002, "the last piece ends when it should: \(container)")
            for line in ["Line one", "Line two", "Line three"] { XCTAssertNotNil(try Data(contentsOf: out).range(of: Data(line.utf8)), "\(line) in \(container)") }
        }
    }
}
