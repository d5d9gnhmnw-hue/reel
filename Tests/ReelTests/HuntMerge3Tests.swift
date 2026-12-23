import CFFmpeg
import XCTest
@testable import Reel

/// From the check of the 1.0.3 merge: a jump in a recording without an index now lands between key pictures (lane J1), and these are the callers that
/// had only ever met the top of the file: the converter's copy, Save Frame, GIF export, a stream from the middle, and a recording still being written.
@available(macOS, deprecated: 27.0)
extension HuntO2StreamTests {
    /// Groups that are open at the front, as broadcasters make them: only the first key picture of the file is a complete restart.
    private static let openGroups = ["-c:v", "libx264", "-preset", "fast", "-pix_fmt", "yuv420p", "-x264-params", "open-gop=1:b-adapt=0:bframes=3:scenecut=0:keyint=50:min-keyint=1"]

    private func clip(_ url: URL, _ preset: ConvertPreset, from: Double, to: Double) throws -> URL {
        var r = ConvertRequest(source: url, destination: url.deletingLastPathComponent().appendingPathComponent("\(preset.rawValue).mp4"), preset: preset)
        r.container = .mp4
        r.from = from; r.to = to; r.isClip = true
        let info = try MediaProbe.probe(url)
        return try MediaConverter(request: r, info: info, plan: ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)).run().url
    }

    func testACopiedClipOfARecordingStartsWithAKeyPicture() async throws {
        for (name, video) in [("closed.ts", ["-c:v", "libx264", "-bf", "2", "-pix_fmt", "yuv420p"]), ("open.ts", Self.openGroups)] {
            let made = try clip(try beepClip(name, seconds: 40, gop: 50, video: video), .keepQuality, from: 20.5, to: 26.5)
            let d = try Demuxer(url: made)
            let v = try XCTUnwrap(d.info.primaryVideo?.index)
            var first: Bool?, lowest = Double.infinity
            while case .packet(let p) = d.readPacket() {
                guard p.streamIndex == v else { continue }
                if first == nil { first = p.isKeyframe }
                lowest = min(lowest, FFmpeg.seconds(p.pts, d.timeBase(v)) ?? lowest)
            }
            XCTAssertEqual(first, true, name)
            XCTAssertGreaterThanOrEqual(lowest, 0, name)
            let h = try await hear(made)
            XCTAssertGreaterThan(h.videoFrames, 175, "\(name): the picture of the clip cannot be shown")
            XCTAssertLessThan(h.worstSync, 0.05, name)
        }
    }

    func testAConvertedClipAndAStreamOfOpenGroupsHaveTheirPictures() async throws {
        let url = try beepClip("open2.ts", seconds: 40, gop: 50, video: Self.openGroups)
        let converted = try await hear(try clip(url, .appleH264, from: 23.2, to: 29.2))
        XCTAssertGreaterThanOrEqual(converted.videoFrames, 179)
        let streamed = try await hear(try await produce(url, forceEncode: true, startAt: 23.2).joined)
        XCTAssertGreaterThan(streamed.videoFrames, 480, "a converted stream from the middle has no picture")
        XCTAssertLessThan(streamed.worstSync, 0.06)
    }

    /// The window measures the wait between key pictures for the picture track it plays; the producer must look it up under the same one.
    func testAConvertedStreamWaitsForAKeyPictureInAFileThatMarksThem() async throws {
        let whole = try beepClip("whole.ts", seconds: 44, gop: 600, audio: ["-c:a", "ac3"], extra: ["-sc_threshold", "0"])
        let data = try Data(contentsOf: whole)
        let cut = whole.deletingLastPathComponent().appendingPathComponent("cut.ts")
        try (data.prefix(188 * 3) + data[(Int(Double(data.count) * 6 / 44) / 188 * 188)...]).write(to: cut)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: cut.path)
        XCTAssertNotNil(KeyPictureGap.measure(url: cut, info: try Demuxer(url: cut).info))
        let h = try await hear(try await produce(cut, forceEncode: true).joined)
        XCTAssertEqual(Double(h.videoFrames) / 30, h.audioEnd, accuracy: 0.2, "sound and picture are seconds apart")
    }

    func testAPictureSavedFromOpenGroupsIsTheOneAskedFor() throws {
        for (name, video) in [("save.ts", Self.openGroups), ("save.mkv", Self.openGroups),
                              ("refresh.ts", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-x264-params", "intra-refresh=1:keyint=50"])] {
            let url = try ffmpeg(name, ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-t", "40"] + video)
            let made = try FFmpegFrameGenerator(url: url).frame(FrameRequest(seconds: 20.7, exact: true))
            XCTAssertEqual(try XCTUnwrap(made.time), 20.7, accuracy: 0.05, name)
        }
        let url = try beepClip("gif.ts", seconds: 40, gop: 50, video: Self.openGroups)
        var options = GifExporter.Options()
        options.start = 23.2; options.end = 25.2; options.width = 160; options.frameRate = 10
        XCTAssertEqual(try GifExporter(source: url, destination: url.deletingLastPathComponent().appendingPathComponent("a.gif"), options: options).run().frames, 20)
    }

    /// The jump runs on the main thread: it must not wait there for the writer's next key picture.
    func testAJumpToTheEndOfARecordingInProgressDoesNotWaitForTheWriter() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-merge3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let whole = try ffmpeg("grow.ts", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", Self.beep, "-t", "30", "-c:v", "libx264", "-preset", "ultrafast",
                                           "-g", "240", "-keyint_min", "240", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let data = try Data(contentsOf: whole), url = dir.appendingPathComponent("grow.ts")
        // Written up to about 20 s; the next key picture is at 24 s.
        var written = 0
        let all = try Demuxer(url: whole)
        while case .packet(let p) = all.readPacket() {
            guard let t = FFmpeg.seconds(p.pts, all.timeBase(p.streamIndex)), p.pointer.pointee.pos >= 0 else { continue }
            if t - all.startOffsetSeconds > 20 { break }
            written = max(written, Int(p.pointer.pointee.pos) / 188 * 188)
        }
        try data[..<written].write(to: url)
        // The writer: a little five times a second (nowhere near the next key picture), and all the rest once the jump is done.
        let jumped = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            _ = try? handle.seekToEnd()
            var at = written
            while jumped.wait(timeout: .now() + 0.2) == .timedOut, at < data.count { try? handle.write(contentsOf: data[at..<min(data.count, at + 188 * 20)]); at = min(data.count, at + 188 * 20) }
            try? handle.write(contentsOf: data[at...])
            try? handle.close()
        }
        let demuxer = try Demuxer(url: url, follow: true)
        XCTAssertNotNil(demuxer.growth, "the file was not taken for one being written")
        let started = Date()
        try demuxer.seek(to: 18.5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        jumped.signal()
        done.wait()
        let v = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        var first: Double?, last = 0.0
        while last < 28, case .packet(let p) = demuxer.readPacket() {
            guard p.streamIndex == v, let t = FFmpeg.seconds(p.pts, demuxer.timeBase(v)) else { continue }
            if first == nil { first = t - demuxer.startOffsetSeconds; XCTAssertTrue(p.isKeyframe) }
            last = max(last, t - demuxer.startOffsetSeconds)
        }
        XCTAssertEqual(try XCTUnwrap(first), 16, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(last, 28, "what the writer adds later is still read")
    }
}
