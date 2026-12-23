import AVFoundation
import Foundation
import XCTest
@testable import Reel

/// Round 44: bugs found in Stream to Network by reading and by running it on awkward files. Each test failed before its fix.
final class StreamHunt44Tests: XCTestCase {
    private let ffmpeg = "/opt/homebrew/bin/ffmpeg"
    private let ffprobe = "/opt/homebrew/bin/ffprobe"

    private func run(_ tool: String, _ args: [String]) throws -> String {
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: tool), "\(tool) is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func temp(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-hunt44-\(UUID().uuidString)-\(name)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// 3 s at 30 fps, then 3 s at 10 fps (a phone or screen recording), with sound.
    private func variableFrameRateClip() throws -> URL {
        let out = temp("vfr.mp4")
        _ = try run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=3", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=10:duration=3",
                             "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6", "-filter_complex", "[0:v][1:v]concat=n=2:v=1[v]", "-map", "[v]", "-map", "2:a",
                             "-fps_mode", "vfr", "-c:v", "libx264", "-g", "15", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", out.path])
        return out
    }

    private func rotatedClip() throws -> URL {
        let base = temp("base.mp4"), out = temp("rot.mp4")
        _ = try run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=4", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=4",
                             "-c:v", "libx264", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", base.path])
        _ = try run(ffmpeg, ["-v", "error", "-display_rotation", "90", "-i", base.path, "-c", "copy", "-y", out.path])
        return out
    }

    private func streamed(_ url: URL, encode: Bool) async throws -> URL {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: encode)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNil(session.productionStats.failure)
        let base = try XCTUnwrap(session.pageURL)
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        let list = String(decoding: try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8")).0, as: UTF8.self)
        for line in list.split(separator: "\n") where line.hasPrefix("seg") { data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0) }
        let out = temp("joined.mp4")
        try data.write(to: out)
        return out
    }

    /// A variable-rate source keeps its timing: the picture at 3 s is still at 3 s (it was placed at frame number / average rate).
    func testReEncodeKeepsTheTimingOfAVariableFrameRateSource() async throws {
        let source = try variableFrameRateClip()
        let joined = try await streamed(source, encode: true)
        let times = try run(ffprobe, ["-v", "error", "-select_streams", "v", "-show_entries", "packet=pts_time", "-of", "csv=p=0", joined.path])
            .split(separator: "\n").compactMap { Double($0) }
        let before3 = times.filter { $0 < 3.05 }.count
        XCTAssertEqual(before3, 91, accuracy: 3, "90 frames were shown in the first 3 s of the source; got \(before3)")
        XCTAssertEqual(times.max() ?? 0, 5.8, accuracy: 0.4)
    }

    /// A phone video turned upright by a rotation flag is still upright after re-encoding.
    func testReEncodeKeepsTheRotationFlag() async throws {
        let source = try rotatedClip()
        let copy = try await streamed(source, encode: false)
        let encoded = try await streamed(source, encode: true)
        for (name, url) in [("copy", copy), ("re-encode", encoded)] {
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let size = try await track.load(.naturalSize).applying(try await track.load(.preferredTransform))
            XCTAssertEqual(abs(size.width), 360, accuracy: 1, "\(name): the picture must still be turned upright (portrait)")
            XCTAssertEqual(abs(size.height), 640, accuracy: 1, name)
        }
    }

    func testDolbyVisionProfile5HasNoPictureToStream() {
        var video = StreamInfo(index: 0, kind: .video, codecName: "hevc")
        video.bitDepth = 10
        video.pixelFormat = "yuv420p10le"
        video.hdr.dolbyVisionProfile = 5
        video.hdr.dolbyVisionCompatibility = 0
        let audio = StreamInfo(index: 1, kind: .audio, codecName: "aac", isDefault: true)
        let info = MediaInfo(url: URL(fileURLWithPath: "/x.mkv"), container: "mkv", containerLongName: "", duration: 10, bitRate: 0, title: nil, streams: [video, audio], chapters: [])
        XCTAssertNotNil(StreamPlan.refusal(for: info), "profile 5 looks purple and green anywhere but a Dolby Vision decoder")
        video.hdr.dolbyVisionProfile = 8
        video.hdr.dolbyVisionCompatibility = 1
        let ok = MediaInfo(url: info.url, container: "mkv", containerLongName: "", duration: 10, bitRate: 0, title: nil, streams: [video, audio], chapters: [])
        XCTAssertNil(StreamPlan.refusal(for: ok), "profile 8.1 has an HDR10 base layer and streams fine")
    }

    func testOnlySoundFormatsEveryHLSPlayerReadsAreCopied() {
        for codec in ["flac", "alac", "opus", "vorbis", "mp3", "dts", "truehd"] {
            var video = StreamInfo(index: 0, kind: .video, codecName: "h264"); video.pixelFormat = "yuv420p"
            let audio = StreamInfo(index: 1, kind: .audio, codecName: codec, isDefault: true)
            let info = MediaInfo(url: URL(fileURLWithPath: "/x.mkv"), container: "mkv", containerLongName: "", duration: 10, bitRate: 0, title: nil, streams: [video, audio], chapters: [])
            if case .encode = StreamPlan.make(info: info).audio {} else { XCTFail("\(codec) must be converted to AAC") }
        }
        for codec in ["aac", "ac3", "eac3"] {
            var video = StreamInfo(index: 0, kind: .video, codecName: "h264"); video.pixelFormat = "yuv420p"
            let audio = StreamInfo(index: 1, kind: .audio, codecName: codec, isDefault: true)
            let info = MediaInfo(url: URL(fileURLWithPath: "/x.mkv"), container: "mkv", containerLongName: "", duration: 10, bitRate: 0, title: nil, streams: [video, audio], chapters: [])
            XCTAssertEqual(StreamPlan.make(info: info).audio, .copy, codec)
        }
    }
}
