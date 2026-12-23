import XCTest
@testable import Reel

/// Lane Z, item 3: converting an MPEG-TS keeps sound and picture lined up to a fraction of a frame. A flash in the picture and a beep in the sound
/// happen at the same moment in the source; the same two things are measured in the new file (the time of the first bright picture, and of the
/// first loud sound sample on the file's own timeline) and the distance between them must not change.
final class ConvertSyncTests: XCTestCase {
    private func tool(_ path: String, _ args: [String]) throws -> Data {
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: path), "\(path) is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }

    private func temp(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-sync-\(UUID().uuidString.prefix(8))-\(name)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// 3 s: white picture and 1 kHz beep from 1.0 s to 1.5 s, black and silent otherwise. `videoCodec` / `audioCodec` choose how the TS is made.
    private func syncTransportStream(video: String = "mpeg2video", audio: String = "mp2", extra: [String] = []) throws -> URL {
        let url = temp("sync.ts")
        _ = try tool(Fixtures.ffmpeg, ["-v", "error", "-y", "-f", "lavfi", "-i", "color=black:s=320x180:r=25:d=3,drawbox=x=0:y=0:w=320:h=180:color=white:t=fill:enable='between(t,1,1.5)',format=yuv420p",
                                       "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000:duration=3,volume='if(between(t,1,1.5),1,0)':eval=frame",
                                       "-c:v", video, "-b:v", "800k", "-c:a", audio, "-b:a", "128k"] + extra + ["-f", "mpegts", url.path])
        return url
    }

    /// Time (on the file's timeline) of the first picture that is mostly white, and of the first sound sample that is loud, in seconds.
    private func flashAndBeep(_ url: URL) throws -> (flash: Double, beep: Double) {
        // ffprobe's lavfi "movie" source reads the file's own timeline (the ffmpeg command line moves it to zero).
        let stats = String(decoding: try tool("/opt/homebrew/bin/ffprobe", ["-v", "error", "-f", "lavfi", "-i", "movie=\(url.path),signalstats", "-select_streams", "v", "-show_entries", "frame=pts_time:frame_tags=lavfi.signalstats.YAVG", "-of", "csv=p=0"]), as: UTF8.self)
        var flash: Double?
        for line in stats.split(separator: "\n") {
            let parts = line.split(separator: ",")
            if parts.count >= 2, let t = Double(parts[0]), let v = Double(parts[1]), v > 128 { flash = t; break }
        }
        let startText = String(decoding: try tool("/opt/homebrew/bin/ffprobe", ["-v", "error", "-select_streams", "a:0", "-show_entries", "stream=start_time", "-of", "csv=p=0", url.path]), as: UTF8.self)
        let start = Double(startText.split(whereSeparator: { $0 == "\n" || $0 == "," }).first.map(String.init) ?? "") ?? 0
        let pcm = try tool(Fixtures.ffmpeg, ["-v", "error", "-i", url.path, "-map", "0:a:0", "-ac", "1", "-ar", "48000", "-f", "f32le", "-"])
        var beep: Double?
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Float.self)
            for i in 0..<samples.count where abs(samples[i]) > 0.03 { beep = start + Double(i) / 48000; break }
        }
        return (try XCTUnwrap(flash, "no bright picture found"), try XCTUnwrap(beep, "no loud sound found"))
    }

    private func convert(_ source: URL, preset: ConvertPreset) throws -> URL {
        let out = temp("out.mp4")
        var request = ConvertRequest(source: source, destination: out, preset: preset)
        request.container = .mp4
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        return try MediaConverter(request: request, info: info, plan: plan).run().url
    }

    private func offset(_ t: (flash: Double, beep: Double)) -> Double { (t.beep - t.flash) * 1000 }

    func testAnMPEG2TransportStreamKeepsSoundAndPictureAligned() throws {
        let source = try syncTransportStream()
        let before = offset(try flashAndBeep(source))
        for preset in [ConvertPreset.appleH264, .appleHEVC] {
            let after = offset(try flashAndBeep(try convert(source, preset: preset)))
            print(String(format: "SYNC %@: source sound minus picture %+.1f ms, converted %+.1f ms, change %+.1f ms", preset.cliName, before, after, after - before))
            XCTAssertEqual(after - before, 0, accuracy: 3.0, "\(preset): the sound moved against the picture by \(after - before) ms")
        }
    }

    /// Sound that starts after the picture (an H.264 + AAC stream whose audio begins 50 ms later) stays 50 ms behind it.
    func testSoundThatStartsLaterStaysLater() throws {
        let source = try syncTransportStream(video: "libx264", audio: "aac", extra: ["-bf", "0", "-g", "25", "-pix_fmt", "yuv420p"])
        let before = offset(try flashAndBeep(source))
        let after = offset(try flashAndBeep(try convert(source, preset: .appleH264)))
        XCTAssertEqual(after - before, 0, accuracy: 3.0, "moved by \(after - before) ms")
    }
}
