import AVFoundation
import CFFmpeg
import CoreMedia
import CoreVideo
import XCTest
@testable import Reel

/// Sample files are generated once per test run with the Homebrew ffmpeg CLI.
enum Fixtures {
    static let ffmpeg = "/opt/homebrew/bin/ffmpeg"
    /// One folder per test process (so parallel test processes never write the same file) that is removed when it exits.
    static let dir: URL = {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-fixtures-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        ScratchFiles.removeAtExit(url)
        return url
    }()
    private static var made = Set<String>()
    private static let lock = NSLock()

    static var available: Bool { FileManager.default.isExecutableFile(atPath: ffmpeg) }

    /// Builds `name` with the given encoder arguments (2 s test pattern + tone) and returns its URL.
    static func make(_ name: String, _ args: [String], seconds: Double = 2) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        if made.contains(name), FileManager.default.fileExists(atPath: url.path) { return url }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        // -t must follow every input: as an input option it would cap only that input.
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y",
                             "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30",
                             "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"] + args + ["-t", "\(seconds)", url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw reelSkip("ffmpeg could not build \(name)") }
        // A finished fixture is an old file: one with a date from a moment ago looks like a recording in progress to the growing-file follower.
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        made.insert(name)
        return url
    }

    /// Re-encodes or remuxes an existing fixture (for container-tag variants).
    static func transcode(_ source: URL, to name: String, _ args: [String]) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let url = dir.appendingPathComponent(name)
        if made.contains(name), FileManager.default.fileExists(atPath: url.path) { return url }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-i", source.path] + args + [url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw reelSkip("ffmpeg could not build \(name)") }
        made.insert(name)
        return url
    }

    static func srt() throws -> URL {
        let url = dir.appendingPathComponent("test.srt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        1
        00:00:00,500 --> 00:00:01,200
        <i>Hello</i> there

        2
        00:00:01,500 --> 00:00:02,000
        Second
        line
        """.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

final class ProbeTests: XCTestCase {
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
    }

    func testProbeMatroskaWithSubtitlesAndChapters() throws {
        let srt = try Fixtures.srt()
        let url = try Fixtures.make("probe.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s",
                                                   "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "srt",
                                                   "-metadata:s:a:0", "language=eng", "-metadata:s:s:0", "language=deu", "-metadata:s:s:0", "title=German"])
        let info = try MediaProbe.probe(url)
        XCTAssertTrue(info.container.contains("matroska"))
        XCTAssertEqual(info.videoStreams.count, 1)
        XCTAssertEqual(info.audioStreams.count, 1)
        XCTAssertEqual(info.subtitleStreams.count, 1)
        XCTAssertEqual(info.videoStreams[0].codecName, "h264")
        XCTAssertEqual(info.videoStreams[0].width, 320)
        XCTAssertEqual(info.videoStreams[0].height, 180)
        XCTAssertEqual(info.videoStreams[0].frameRate, 30, accuracy: 0.01)
        XCTAssertEqual(info.audioStreams[0].codecName, "aac")
        XCTAssertEqual(info.audioStreams[0].language, "eng")
        XCTAssertEqual(info.subtitleStreams[0].language, "deu")
        XCTAssertEqual(info.subtitleStreams[0].title, "German")
        XCTAssertEqual(info.duration, 2, accuracy: 0.2)
        XCTAssertEqual(EngineSelector.choose(for: info), .extended)
        XCTAssertTrue(info.subtitleStreams[0].displayName.contains("German"))
    }

    func testProbeMP4IsNative() throws {
        let url = try Fixtures.make("probe.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let info = try MediaProbe.probe(url)
        XCTAssertTrue(info.container.contains("mp4"))
        XCTAssertEqual(EngineSelector.choose(for: info), .native)
        XCTAssertEqual(EngineSelector.choose(for: info, mode: .extended), .extended)
        XCTAssertEqual(info.naturalSize, CGSize(width: 320, height: 180))
    }

    func testAVIAndWebMGoExtended() throws {
        let avi = try Fixtures.make("probe.avi", ["-c:v", "mpeg4", "-vtag", "xvid", "-c:a", "libmp3lame"])
        let webm = try Fixtures.make("probe.webm", ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-c:a", "libopus"])
        XCTAssertEqual(EngineSelector.choose(for: try MediaProbe.probe(avi)), .extended)
        let webmInfo = try MediaProbe.probe(webm)
        XCTAssertEqual(webmInfo.videoStreams[0].codecName, "vp9")
        XCTAssertEqual(webmInfo.audioStreams[0].codecName, "opus")
        XCTAssertEqual(EngineSelector.choose(for: webmInfo), .extended)
    }

    func testMP4WithVorbisGoesExtended() throws {
        let url = try Fixtures.make("vorbis.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "vorbis", "-strict", "-2", "-ac", "2"])
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.audioStreams.first?.codecName, "vorbis")
        XCTAssertEqual(EngineSelector.choose(for: info), .extended)
    }

    func testProbeMissingFileThrows() {
        XCTAssertThrowsError(try MediaProbe.probe(URL(fileURLWithPath: "/nonexistent/file.mkv")))
    }
}

final class DecoderTests: XCTestCase {
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
    }

    private func decodeVideo(_ url: URL, hardware: Bool) throws -> (frames: Int, decoder: VideoDecoder, firstPTS: Double, lastPTS: Double) {
        let demuxer = try Demuxer(url: url)
        let v = try XCTUnwrap(demuxer.info.primaryVideo)
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                       frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: demuxer.startOffsetSeconds, hardware: hardware)
        demuxer.setActiveStreams([v.index])
        var frames = 0
        var first = Double.infinity, last = -Double.infinity
        func drain() {
            while case .frame(let out) = decoder.receive() {
                frames += 1
                let t = out.presentationTime.seconds
                first = min(first, t); last = max(last, t)
                XCTAssertNotNil(CMSampleBufferGetImageBuffer(out.sampleBuffer))
            }
        }
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == v.index else { continue }
                XCTAssertEqual(decoder.send(p), 0)
                drain()
            case .endOfStream:
                _ = decoder.send(nil); drain(); break loop
            case .failure(let code):
                XCTFail("read failed: \(code)"); break loop
            }
        }
        return (frames, decoder, first, last)
    }

    func testHardwareH264DecodesEveryFrame() throws {
        let url = try Fixtures.make("decode-h264.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let result = try decodeVideo(url, hardware: true)
        XCTAssertEqual(result.frames, 60)
        XCTAssertEqual(result.decoder.usesHardware, true, "VideoToolbox should decode H.264 on Apple silicon")
        XCTAssertEqual(result.firstPTS, 0, accuracy: 0.05)
        XCTAssertEqual(result.lastPTS, 59.0 / 30, accuracy: 0.05)
    }

    func testSoftwareMPEG4DecodesToNV12() throws {
        let url = try Fixtures.make("decode-xvid.avi", ["-c:v", "mpeg4", "-vtag", "xvid", "-c:a", "libmp3lame"])
        let result = try decodeVideo(url, hardware: true)
        XCTAssertEqual(result.frames, 60)
        XCTAssertEqual(result.decoder.outputPixelFormat, "420v")
    }

    func testTenBitHEVCSoftwareGivesP010() throws {
        let url = try Fixtures.make("decode-hevc10.mkv", ["-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le", "-x265-params", "log-level=none", "-c:a", "aac"])
        let result = try decodeVideo(url, hardware: false)
        XCTAssertEqual(result.frames, 60)
        XCTAssertEqual(result.decoder.usesHardware, false)
        XCTAssertEqual(result.decoder.outputPixelFormat, "x420")
    }

    func testAudioDecodesToContinuousPCM() throws {
        let url = try Fixtures.make("decode-ac3.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "ac3", "-ac", "6"])
        let demuxer = try Demuxer(url: url)
        let a = try XCTUnwrap(demuxer.info.audioStreams.first)
        XCTAssertEqual(a.channels, 6)
        let decoder = try AudioDecoder(parameters: demuxer.codecParameters(a.index), timeBase: demuxer.timeBase(a.index),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, preferStereo: false)
        demuxer.setActiveStreams([a.index])
        var samples = 0
        var buffers = 0
        var expectedNext: CMTime?
        func drain() {
            while case .sample(let out) = decoder.receive() {
                buffers += 1
                samples += CMSampleBufferGetNumSamples(out.sampleBuffer)
                if let expectedNext { XCTAssertEqual(out.start.seconds, expectedNext.seconds, accuracy: 0.0001, "audio must be gapless") }
                expectedNext = out.end
            }
        }
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == a.index else { continue }
                _ = decoder.send(p); drain()
            case .endOfStream:
                _ = decoder.send(nil); drain(); break loop
            case .failure: break loop
            }
        }
        XCTAssertGreaterThan(buffers, 10)
        XCTAssertEqual(decoder.channels, 6, "5.1 stays 5.1 unless downmix is requested")
        XCTAssertEqual(decoder.sampleRate, 48000)
        XCTAssertEqual(Double(samples) / 48000, 2, accuracy: 0.1)
    }

    func testStereoDownmixOption() throws {
        let url = try Fixtures.make("decode-ac3.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "ac3", "-ac", "6"])
        let demuxer = try Demuxer(url: url)
        let a = try XCTUnwrap(demuxer.info.audioStreams.first)
        let decoder = try AudioDecoder(parameters: demuxer.codecParameters(a.index), timeBase: demuxer.timeBase(a.index),
                                       startOffsetSeconds: 0, preferStereo: true)
        demuxer.setActiveStreams([a.index])
        var got = false
        loop: while !got {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == a.index else { continue }
                _ = decoder.send(p)
                if case .sample = decoder.receive() { got = true }
            default: break loop
            }
        }
        XCTAssertTrue(got)
        XCTAssertEqual(decoder.channels, 2)
    }

    func testEmbeddedSubtitlesDecodeToCues() throws {
        let srt = try Fixtures.srt()
        let url = try Fixtures.make("subs.mkv", ["-i", srt.path, "-map", "0:v", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:s", "srt"])
        let demuxer = try Demuxer(url: url)
        let s = try XCTUnwrap(demuxer.info.subtitleStreams.first)
        let decoder = try SubtitleDecoder(parameters: demuxer.codecParameters(s.index), timeBase: demuxer.timeBase(s.index), startOffsetSeconds: demuxer.startOffsetSeconds)
        demuxer.setActiveStreams([s.index])
        let track = SubtitleTrack()
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p): if p.streamIndex == s.index { track.add(decoder.decode(p)) }
            default: break loop
            }
        }
        XCTAssertEqual(track.count, 2)
        let first = try XCTUnwrap(track.cues(at: 0.8).first)
        XCTAssertEqual(first.text, "Hello there")
        XCTAssertEqual(first.start, 0.5, accuracy: 0.01)
        XCTAssertEqual(first.end, 1.2, accuracy: 0.01)
        XCTAssertEqual(track.cues(at: 1.3).count, 0)
        XCTAssertEqual(track.cues(at: 1.7).first?.text, "Second\nline")
    }

    func testExternalSubtitleFile() throws {
        let cues = try SubtitleFile.load(try Fixtures.srt())
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].text, "Hello there")
        XCTAssertEqual(cues[1].start, 1.5, accuracy: 0.01)
    }
}

final class LogicTests: XCTestCase {
    func testASSLineToPlainText() {
        XCTAssertEqual(SubtitleText.plainText(fromASSLine: "0,0,Default,,0,0,0,,{\\an8\\i1}Hello,{\\i0} world\\NBye"), "Hello, world\nBye")
        XCTAssertEqual(SubtitleText.plainText(fromASSLine: "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,<b>Bold</b> text"), "Bold text")
        XCTAssertEqual(SubtitleText.stripMarkup("a &amp; b"), "a & b")
    }

    func testSubtitleTrackOpenEndedCuesCloseOnClear() {
        let track = SubtitleTrack()
        track.add([SubtitleCue(start: 1, end: .infinity, text: "open")])
        XCTAssertEqual(track.cues(at: 50).count, 1)
        track.add([.clear(at: 3)])
        XCTAssertEqual(track.cues(at: 2).count, 1)
        XCTAssertEqual(track.cues(at: 3.5).count, 0)
    }

    func testSubtitleTrackIgnoresDuplicatesAndOverlaps() {
        let track = SubtitleTrack()
        track.add([SubtitleCue(start: 1, end: 3, text: "a"), SubtitleCue(start: 2, end: 4, text: "b"), SubtitleCue(start: 1, end: 3, text: "a")])
        XCTAssertEqual(track.count, 2)
        XCTAssertEqual(track.cues(at: 2.5).map(\.text), ["a", "b"])
    }

    func testEngineSelectionRules() {
        func info(_ container: String, video: [String], audio: [String]) -> MediaInfo {
            var streams: [StreamInfo] = []
            for (i, v) in video.enumerated() { streams.append(StreamInfo(index: i, kind: .video, codecName: v, width: 1920, height: 1080)) }
            for (i, a) in audio.enumerated() { streams.append(StreamInfo(index: video.count + i, kind: .audio, codecName: a)) }
            return MediaInfo(url: URL(fileURLWithPath: "/x"), container: container, containerLongName: "", duration: 1, bitRate: 0, title: nil, streams: streams, chapters: [])
        }
        XCTAssertEqual(EngineSelector.choose(for: info("mov,mp4,m4a,3gp,3g2,mj2", video: ["h264"], audio: ["aac"])), .native)
        XCTAssertEqual(EngineSelector.choose(for: info("mov,mp4,m4a,3gp,3g2,mj2", video: ["hevc"], audio: ["eac3"])), .native)
        XCTAssertEqual(EngineSelector.choose(for: info("mov,mp4,m4a,3gp,3g2,mj2", video: ["prores"], audio: ["pcm_s24le"])), .native)
        XCTAssertEqual(EngineSelector.choose(for: info("mov,mp4,m4a,3gp,3g2,mj2", video: ["h264"], audio: ["dts"])), .extended)
        XCTAssertEqual(EngineSelector.choose(for: info("mov,mp4,m4a,3gp,3g2,mj2", video: ["vp9"], audio: ["aac"])), .extended)
        XCTAssertEqual(EngineSelector.choose(for: info("matroska,webm", video: ["h264"], audio: ["aac"])), .extended)
        XCTAssertEqual(EngineSelector.choose(for: info("avi", video: ["mpeg4"], audio: ["mp3"])), .extended)
        XCTAssertEqual(EngineSelector.choose(for: info("mp3", video: [], audio: ["mp3"])), .native)
        XCTAssertEqual(EngineSelector.choose(for: info("flac", video: [], audio: ["flac"])), .native)
        XCTAssertEqual(EngineSelector.choose(for: info("matroska,webm", video: ["h264"], audio: ["aac"]), mode: .native), .native)
    }

    func testTimeFormatting() {
        XCTAssertEqual(TimeFormatting.clock(0), "0:00")
        XCTAssertEqual(TimeFormatting.clock(65), "1:05")
        XCTAssertEqual(TimeFormatting.clock(3725), "1:02:05")
        XCTAssertEqual(TimeFormatting.clock(65, forceHours: true), "0:01:05")
        XCTAssertEqual(TimeFormatting.duration(3725), "1 h 2 min")
        XCTAssertEqual(TimeFormatting.bitRate(1_500_000), "1.5 Mbit/s")
    }

    func testRateStepsAndLabels() {
        XCTAssertEqual(PlayerModel.nextRate(from: 1, up: true), 1.25)
        XCTAssertEqual(PlayerModel.nextRate(from: 1, up: false), 0.75)
        XCTAssertEqual(PlayerModel.nextRate(from: 4, up: true), 4)
        XCTAssertEqual(PlayerModel.rateLabel(1), "1×")
        XCTAssertEqual(PlayerModel.rateLabel(1.25), "1.25×")
        XCTAssertEqual(PlayerModel.rateLabel(1.5), "1.5×")
    }

    func testPlaylistNavigation() {
        let urls = (1...3).map { URL(fileURLWithPath: "/m/\($0).mkv") }
        var list = Playlist.single(urls[1], siblings: urls)
        XCTAssertEqual(list.index, 1)
        XCTAssertFalse(list.isExplicit)
        XCTAssertEqual(list.advance(), urls[2])
        XCTAssertNil(list.advance())
        XCTAssertEqual(list.retreat(), urls[1])
        var explicit = Playlist.explicit(urls)
        XCTAssertTrue(explicit.isExplicit)
        explicit.jump(to: URL(fileURLWithPath: "/m/9.mkv"))
        XCTAssertEqual(explicit.count, 4)
        XCTAssertEqual(explicit.index, 1)
    }

    func testBoundedQueueBlocksAndCloses() {
        let queue = BoundedQueue<Int>(capacity: 2)
        XCTAssertTrue(queue.push(1))
        XCTAssertTrue(queue.push(2))
        let pushed = expectation(description: "third push completes after a pop")
        Thread.detachNewThread {
            XCTAssertTrue(queue.push(3))
            pushed.fulfill()
        }
        usleep(50_000)
        XCTAssertEqual(queue.pop(), 1)
        wait(for: [pushed], timeout: 2)
        XCTAssertEqual(queue.count, 2)
        queue.close()
        XCTAssertFalse(queue.push(4))
        XCTAssertEqual(queue.pop(), 2)
        XCTAssertEqual(queue.pop(), 3)
        XCTAssertNil(queue.pop())
    }

    func testSystemMonitorSamples() {
        let monitor = SystemMonitor()
        _ = monitor.sample()
        var spin = 0.0
        let until = Date().addingTimeInterval(0.15)
        while Date() < until { spin += sin(spin) }   // keep a core busy so process CPU is measurable
        let sample = monitor.sample()
        XCTAssertGreaterThan(sample.processCPU, 1, "spinning this thread should show up as process CPU")
        XCTAssertLessThan(sample.processCPU, Double(sample.coreCount) * 100 + 1)
        XCTAssertGreaterThanOrEqual(sample.systemCPU, 0)
        XCTAssertLessThanOrEqual(sample.systemCPU, 100)
        XCTAssertGreaterThan(sample.memoryFootprint, 1_000_000)
        if let gpu = sample.gpuUtilization { XCTAssertTrue((0...100).contains(gpu)) }
    }

    func testStatisticsFormatting() {
        var stats = PlaybackStatistics(engine: .extended)
        XCTAssertNil(StatisticsOverlay.framesSummary(stats))
        stats.deliveryRate = 29.97
        stats.framesDelivered = 1200
        stats.droppedFrames = 2
        XCTAssertEqual(StatisticsOverlay.framesSummary(stats), "30.0 fps · 1200 delivered · 2 dropped")
        XCTAssertEqual(PlaybackStatistics.fps(nil), "—")
        XCTAssertEqual(StatisticsOverlay.pixelFormatName("x420"), "P010 10-bit")
        XCTAssertEqual(StatisticsOverlay.pixelFormatName("420v"), "NV12 8-bit")
    }

    func testMediaTypes() {
        XCTAssertTrue(MediaTypes.isMedia(URL(fileURLWithPath: "/a/b.MKV")))
        XCTAssertTrue(MediaTypes.isMedia(URL(fileURLWithPath: "/a/b.webm")))
        XCTAssertTrue(MediaTypes.isSubtitle(URL(fileURLWithPath: "/a/b.srt")))
        XCTAssertFalse(MediaTypes.isMedia(URL(fileURLWithPath: "/a/b.txt")))
    }
}

// MARK: - HDR

final class HDRTests: XCTestCase {
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
    }

    /// A PQ-encoded BT.2020 HEVC Main10 stream with ST 2086 mastering metadata and CTA-861.3 light levels.
    private func hdr10(_ container: String) throws -> URL {
        let md = "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400"
        return try Fixtures.make("hdr10.\(container)", [
            "-vf", "format=yuv420p10le",
            "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le",
            "-x265-params", "log-level=none:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:\(md):hdr10=1:repeat-headers=1",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-color_range", "tv",
            "-tag:v", "hvc1", "-c:a", "aac",
        ])
    }

    func testProbeFindsHDR10InMatroskaEvenWithoutContainerTags() throws {
        let info = try MediaProbe.probe(try hdr10("mkv"))
        let v = try XCTUnwrap(info.primaryVideo)
        XCTAssertEqual(v.hdr.transfer, "smpte2084")
        XCTAssertEqual(v.hdr.primaries, "bt2020")
        XCTAssertEqual(v.hdr.matrix, "bt2020nc")
        XCTAssertEqual(v.hdrFormat, .hdr10)
        XCTAssertTrue(v.isHDR)
        XCTAssertTrue(v.wantsEDR)
        XCTAssertEqual(v.bitDepth, 10)
        XCTAssertEqual(v.hdr.maxLuminance ?? 0, 1000, accuracy: 0.01)
        XCTAssertEqual(v.hdr.minLuminance ?? -1, 0.0001, accuracy: 0.00001)
        XCTAssertEqual(v.hdr.maxCLL, 1000)
        XCTAssertEqual(v.hdr.maxFALL, 400)
        XCTAssertNil(v.hdr.dolbyVisionProfile)
        XCTAssertEqual(v.hdr.formatLabel, "HDR10 (PQ)")
        XCTAssertTrue(v.hdr.details.contains("BT.2020 · PQ · mastered 1000 nits"), v.hdr.details)
        XCTAssertEqual(EngineSelector.choose(for: info), .extended)
    }

    func testProbeFindsHDR10InMP4() throws {
        let info = try MediaProbe.probe(try hdr10("mp4"))
        let v = try XCTUnwrap(info.primaryVideo)
        XCTAssertEqual(v.hdrFormat, .hdr10)
        XCTAssertEqual(v.hdr.maxCLL, 1000)
        XCTAssertEqual(EngineSelector.choose(for: info), .native, "HEVC in MP4 stays on AVFoundation, which renders HDR itself")
    }

    func testHLGIsRecognized() throws {
        let url = try Fixtures.make("hlg.mkv", [
            "-vf", "format=yuv420p10le", "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le",
            "-x265-params", "log-level=none:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:repeat-headers=1",
            "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc", "-c:a", "aac",
        ])
        let v = try XCTUnwrap(try MediaProbe.probe(url).primaryVideo)
        XCTAssertEqual(v.hdrFormat, .hlg)
        XCTAssertEqual(v.hdr.formatLabel, "HLG")
        XCTAssertNil(v.hdr.maxLuminance, "HLG carries no mastering display metadata")
    }

    func testSDRStaysSDR() throws {
        let url = try Fixtures.make("sdr.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let v = try XCTUnwrap(try MediaProbe.probe(url).primaryVideo)
        XCTAssertEqual(v.hdrFormat, .sdr)
        XCTAssertFalse(v.wantsEDR)
    }

    /// The pixel buffers handed to AVSampleBufferDisplayLayer must carry PQ/BT.2020 tags and the
    /// static metadata, or the system tone-maps wrong and never engages EDR.
    func testDecodedHDRFramesCarryAttachments() throws {
        for hardware in [true, false] {
            let demuxer = try Demuxer(url: try hdr10("mkv"))
            let v = try XCTUnwrap(demuxer.info.primaryVideo)
            let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                           frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: 0, hardware: hardware)
            demuxer.setActiveStreams([v.index])
            var output: VideoDecoder.Output?
            loop: while output == nil {
                switch demuxer.readPacket() {
                case .packet(let p):
                    guard p.streamIndex == v.index else { continue }
                    _ = decoder.send(p)
                    if case .frame(let out) = decoder.receive() { output = out }
                case .endOfStream:
                    _ = decoder.send(nil)
                    if case .frame(let out) = decoder.receive() { output = out }
                    break loop
                case .failure: break loop
                }
            }
            let out = try XCTUnwrap(output, "no frame decoded (hardware=\(hardware))")
            let pixelBuffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(out.sampleBuffer))
            XCTAssertEqual(decoder.usesHardware, hardware, "hardware=\(hardware)")
            XCTAssertEqual(decoder.outputPixelFormat, "x420", "10-bit HDR must stay 10-bit (P010), hardware=\(hardware)")
            XCTAssertEqual(CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String,
                           kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String, "hardware=\(hardware)")
            XCTAssertEqual(CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) as? String,
                           kCVImageBufferColorPrimaries_ITU_R_2020 as String)
            XCTAssertEqual(CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String,
                           kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
            let mastering = try XCTUnwrap(CVBufferCopyAttachment(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data, "mastering display attachment, hardware=\(hardware)")
            XCTAssertEqual(mastering.count, 24)
            // Bytes 16–19: max luminance in 0.0001 cd/m² → 1000 nits = 10,000,000.
            let maxLum = mastering[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            XCTAssertEqual(maxLum, 10_000_000)
            let light = try XCTUnwrap(CVBufferCopyAttachment(pixelBuffer, kCVImageBufferContentLightLevelInfoKey, nil) as? Data, "content light level attachment, hardware=\(hardware)")
            XCTAssertEqual(light.count, 4)
            XCTAssertEqual(UInt16(light[0]) << 8 | UInt16(light[1]), 1000)
            XCTAssertEqual(UInt16(light[2]) << 8 | UInt16(light[3]), 400)
            // And the format description the layer sees agrees.
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(out.sampleBuffer))
            XCTAssertEqual(CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                           kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            XCTAssertEqual(decoder.observedColor?.format, .hdr10)
            XCTAssertEqual(decoder.observedColor?.maxCLL, 1000)
            XCTAssertTrue(decoder.attachmentSummary.contains("PQ"), decoder.attachmentSummary)
        }
    }

    /// VP9 has no transfer field in the bitstream: a YouTube-style HDR WebM relies entirely on the
    /// Matroska Colour elements, which must reach both the probe and the pixel buffers.
    func testContainerTaggedVP9WebMPlaysAsHDR() throws {
        let webm = try Fixtures.transcode(try hdr10("mp4"), to: "hdr10-vp9.webm", [
            "-c:v", "libvpx-vp9", "-profile:v", "2", "-pix_fmt", "yuv420p10le", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "1M", "-an",
        ])
        let info = try MediaProbe.probe(webm)
        let v = try XCTUnwrap(info.primaryVideo)
        XCTAssertEqual(v.codecName, "vp9")
        XCTAssertEqual(v.hdrFormat, .hdr10)
        XCTAssertEqual(v.hdr.maxCLL, 1000, "light levels come from the container")
        XCTAssertEqual(v.hdr.maxLuminance ?? 0, 1000, accuracy: 0.01)

        let demuxer = try Demuxer(url: webm)
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                       frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: 0, hardware: true,
                                       containerColor: v.hdr)
        demuxer.setActiveStreams([v.index])
        var pixelBuffer: CVPixelBuffer?
        loop: while pixelBuffer == nil {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == v.index else { continue }
                _ = decoder.send(p)
                if case .frame(let out) = decoder.receive() { pixelBuffer = CMSampleBufferGetImageBuffer(out.sampleBuffer) }
            default: break loop
            }
        }
        let buffer = try XCTUnwrap(pixelBuffer)
        XCTAssertEqual(decoder.outputPixelFormat, "x420")
        XCTAssertEqual(CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        XCTAssertEqual(CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertNotNil(CVBufferCopyAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil))
        XCTAssertEqual(decoder.observedColor?.format, .hdr10)
    }

    /// Matroska Colour elements are read straight from the container, before any frame is decoded.
    func testMatroskaColourElementsAreReadWithoutDecoding() throws {
        let mkv = try Fixtures.transcode(try hdr10("mp4"), to: "hdr10-tagged.mkv", ["-c", "copy"])
        let unrefined = try Demuxer(url: mkv).info
        let v = try XCTUnwrap(unrefined.primaryVideo)
        XCTAssertEqual(v.hdr.transfer, "smpte2084")
        XCTAssertEqual(v.hdr.primaries, "bt2020")
        XCTAssertEqual(v.hdrFormat, .hdr10)
    }

    func testMasteringPayloadLayout() {
        var m = AVMasteringDisplayMetadata()
        m.display_primaries = ((AVRational(num: 34000, den: 50000), AVRational(num: 16000, den: 50000)),
                               (AVRational(num: 13250, den: 50000), AVRational(num: 34500, den: 50000)),
                               (AVRational(num: 7500, den: 50000), AVRational(num: 3000, den: 50000)))
        m.white_point = (AVRational(num: 15635, den: 50000), AVRational(num: 16450, den: 50000))
        m.max_luminance = AVRational(num: 1000, den: 1)
        m.min_luminance = AVRational(num: 1, den: 10000)
        m.has_primaries = 1
        m.has_luminance = 1
        let data = try! XCTUnwrap(VideoDecoder.masteringDisplayPayload(m))
        XCTAssertEqual(data.count, 24)
        // SEI order is G, B, R: first uint16 is green x = 13250.
        XCTAssertEqual(UInt16(data[0]) << 8 | UInt16(data[1]), 13250)
        XCTAssertEqual(UInt16(data[8]) << 8 | UInt16(data[9]), 34000)   // red x
        XCTAssertEqual(data[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, 10_000_000)
        XCTAssertEqual(data[20..<24].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, 1)
        let light = VideoDecoder.contentLightLevelPayload(AVContentLightMetadata(MaxCLL: 1000, MaxFALL: 400))
        XCTAssertEqual(Array(light), [0x03, 0xE8, 0x01, 0x90])
    }

    func testDolbyVisionLabels() {
        var meta = HDRMetadata(transfer: "smpte2084", primaries: "bt2020")
        meta.dolbyVisionProfile = 8
        meta.dolbyVisionCompatibility = 1
        XCTAssertEqual(meta.format, .hdr10)
        XCTAssertEqual(meta.formatLabel, "HDR10 (PQ) · Dolby Vision profile 8.1 (HDR10-compatible)")
        XCTAssertFalse(meta.needsDolbyVisionProcessing)
        meta.dolbyVisionProfile = 5
        XCTAssertEqual(meta.format, .dolbyVision)
        XCTAssertTrue(meta.needsDolbyVisionProcessing)
        XCTAssertEqual(meta.formatLabel, "Dolby Vision profile 5")
    }
}


// MARK: - Hardening

final class HardeningTests: XCTestCase {
    func testTimeFormattingSurvivesAbsurdValues() {
        XCTAssertEqual(TimeFormatting.clock(1e300), "11111:06:39")
        XCTAssertEqual(TimeFormatting.clock(-5), "0:00")
        XCTAssertEqual(TimeFormatting.clock(.nan), "--:--")
        XCTAssertEqual(TimeFormatting.clock(.infinity), "--:--")
        XCTAssertEqual(TimeFormatting.duration(1e300), "11111 h 6 min")
        XCTAssertEqual(TimeFormatting.duration(-1), "—")
    }

    func testClampedIntegerConversions() {
        XCTAssertEqual(FFmpeg.clampedInt64(.nan), 0)
        XCTAssertEqual(FFmpeg.clampedInt64(.infinity), Int64.max)
        XCTAssertEqual(FFmpeg.clampedInt64(-.infinity), Int64.min)
        XCTAssertEqual(FFmpeg.clampedInt64(1e30), Int64.max)
        XCTAssertEqual(FFmpeg.clampedInt64(12.7), 12)
    }

    func testSubtitleTrackScalesToHugeTracks() {
        let track = SubtitleTrack()
        var cues: [SubtitleCue] = []
        for i in 0..<60_000 { cues.append(SubtitleCue(start: Double(i) * 0.5, end: Double(i) * 0.5 + 0.4, text: "cue \(i)")) }
        cues.shuffle()
        // The time this thread computes, not the time on the wall: with other programs at work it waits its turn (4.0 s for what takes well under 1).
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for chunk in stride(from: 0, to: cues.count, by: 500) { track.add(Array(cues[chunk..<min(chunk + 500, cues.count)])) }
        track.add(cues.prefix(1000).map { $0 })   // duplicates after a seek
        let elapsed = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e9
        XCTAssertEqual(track.count, 60_000)
        XCTAssertLessThan(elapsed, 3, "inserting must stay near O(log n) per cue, took \(elapsed) s")
        XCTAssertEqual(track.cues(at: 1234.6).first?.text, "cue 2469")
        XCTAssertEqual(track.cues(at: 1234.95).count, 0)
    }

    func testSubtitleTrackClosesOpenEndedBitmapCuesInOrder() throws {
        let track = SubtitleTrack()
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        for i in 0..<2_000 {
            track.add([SubtitleCue(start: Double(i), end: .infinity, text: nil, bitmaps: [.init(image: image, rect: CGRect(x: 0, y: 0, width: 2, height: 2))], canvasSize: nil)])
        }
        track.add([.clear(at: 2_000)])
        XCTAssertEqual(track.cues(at: 5.5).count, 1)
        XCTAssertEqual(track.cues(at: 5.5).first?.start, 5)
        XCTAssertEqual(track.cues(at: 2_500).count, 0)
    }

    func testDemuxerRefusesProtocolTricksAndMissingFiles() {
        XCTAssertThrowsError(try MediaProbe.probe(URL(string: "concat:/etc/hosts|/etc/hosts")!))
        XCTAssertThrowsError(try MediaProbe.probe(URL(fileURLWithPath: "/nonexistent.mkv")))
        // Whatever a remote source references, the disk and the multiplexing protocols stay off limits.
        for banned in ["file", "concat", "subfile", "pipe", "unix"] {
            XCTAssertFalse(Demuxer.remoteProtocols.split(separator: ",").contains(Substring(banned)), banned)
        }
        for banned in ["http", "https", "tcp", "udp", "rtsp", "rtmp", "concat", "subfile", "pipe"] {
            XCTAssertFalse(Demuxer.localProtocols.split(separator: ",").contains(Substring(banned)), banned)
        }
    }

    func testLocalConcatScriptCannotReadAbsolutePaths() throws {
        let dir = Fixtures.dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("evil.ffconcat")
        try "ffconcat version 1.0\nfile '/etc/hosts'\n".write(to: script, atomically: true, encoding: .utf8)
        // The concat demuxer runs in safe mode: absolute paths are rejected, so there is nothing to play.
        if let info = try? MediaProbe.probe(script) {
            XCTAssertTrue(info.streams.isEmpty, "a concat script must not open files outside its folder")
        }
    }

    func testInterruptTokenAbortsAStalledConnect() {
        // A non-routable address: the TCP connect hangs until the interrupt (or timeout) fires.
        let token = IOInterruptToken()
        let started = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { token.cancel() }
        XCTAssertThrowsError(try Demuxer(url: URL(string: "http://10.255.255.1:81/stream.mkv")!, interrupt: token))
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "the interrupt must cut a stalled connect short")
    }

    /// A playlist fetched over HTTP must not be able to pull segments from the local disk.
    func testRemotePlaylistCannotReachLocalFiles() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let segment = try Fixtures.make("segment.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-f", "mpegts"])
        let site = Fixtures.dir.appendingPathComponent("site", isDirectory: true)
        try? FileManager.default.removeItem(at: site)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: segment, to: site.appendingPathComponent("seg.ts"))
        let port = 18_000 + Int.random(in: 0..<1000)
        let head = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:3\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:2.0,\n"
        try (head + "http://127.0.0.1:\(port)/seg.ts\n#EXT-X-ENDLIST\n").write(to: site.appendingPathComponent("ok.m3u8"), atomically: true, encoding: .utf8)
        try (head + "file://\(segment.path)\n#EXT-X-ENDLIST\n").write(to: site.appendingPathComponent("evil.m3u8"), atomically: true, encoding: .utf8)

        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", site.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }

        var good: MediaInfo?
        for _ in 0..<20 where good == nil {
            good = try? MediaProbe.probe(URL(string: "http://127.0.0.1:\(port)/ok.m3u8")!)
            if good == nil { usleep(250_000) }
        }
        XCTAssertEqual(good?.videoStreams.count, 1, "HTTP playback itself must keep working")
        let evil = try? MediaProbe.probe(URL(string: "http://127.0.0.1:\(port)/evil.m3u8")!)
        XCTAssertTrue(evil == nil || evil!.streams.isEmpty, "a remote playlist reached a local file")
    }
}


// MARK: - Hardware decoder selection

final class HardwareDecoderTests: XCTestCase {
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
    }

    private func av1() throws -> URL {
        try Fixtures.make("av1.mkv", ["-c:v", "libsvtav1", "-preset", "12", "-crf", "40", "-pix_fmt", "yuv420p", "-svtav1-params", "lp=1", "-c:a", "libopus"])
    }

    private func decodeAll(_ url: URL, hardware: Bool, simulateHardwareFailure: Bool = false) throws -> (frames: Int, decoder: VideoDecoder, first: Double) {
        let demuxer = try Demuxer(url: url)
        let v = try XCTUnwrap(demuxer.info.primaryVideo)
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                       frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                       hardware: hardware, simulateHardwareFailure: simulateHardwareFailure)
        demuxer.setActiveStreams([v.index])
        var frames = 0
        var first = Double.infinity
        func drain() {
            while case .frame(let out) = decoder.receive() { frames += 1; first = min(first, out.presentationTime.seconds) }
        }
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == v.index else { continue }
                var sent = decoder.send(p)
                while sent == REEL_AVERROR_EAGAIN { drain(); sent = decoder.send(p) }
                drain()
            case .endOfStream:
                _ = decoder.send(nil); drain(); break loop
            case .failure(let code):
                XCTFail("read failed: \(code)"); break loop
            }
        }
        return (frames, decoder, first)
    }

    /// AV1 outside MP4 must reach the chip's AV1 decoder; libavcodec's default (libdav1d) is software-only.
    func testAV1InMatroskaUsesVideoToolboxWhenTheChipDecodesAV1() throws {
        try reelSkipUnless(VideoDecoder.hardwareOnlyDecoder(for: AV_CODEC_ID_AV1) != nil, "this Mac has no hardware AV1 decoder")
        let result = try decodeAll(try av1(), hardware: true)
        XCTAssertEqual(result.frames, 60)
        XCTAssertEqual(result.decoder.decoderName, "av1")
        XCTAssertEqual(result.decoder.usesHardware, true)
        XCTAssertEqual(result.first, 0, accuracy: 0.05)
    }

    /// When VideoToolbox refuses the stream, the software decoder takes over without losing the first frames.
    func testAV1FallsBackToSoftwareWithoutLosingFrames() throws {
        try reelSkipUnless(VideoDecoder.hardwareOnlyDecoder(for: AV_CODEC_ID_AV1) != nil, "this Mac has no hardware AV1 decoder")
        let result = try decodeAll(try av1(), hardware: true, simulateHardwareFailure: true)
        XCTAssertEqual(result.frames, 60, "every frame, including the first keyframe, must survive the switch")
        XCTAssertEqual(result.decoder.decoderName, "libdav1d")
        XCTAssertEqual(result.decoder.usesHardware, false)
        XCTAssertEqual(result.first, 0, accuracy: 0.05)
    }

    func testAV1WithHardwareDecodingTurnedOffUsesSoftware() throws {
        let result = try decodeAll(try av1(), hardware: false)
        XCTAssertEqual(result.frames, 60)
        XCTAssertEqual(result.decoder.decoderName, "libdav1d")
        XCTAssertEqual(result.decoder.usesHardware, false)
    }

    func testOnlyAV1HasAHardwareOnlyDecoder() {
        XCTAssertNil(VideoDecoder.hardwareOnlyDecoder(for: AV_CODEC_ID_HEVC))
        XCTAssertNil(VideoDecoder.hardwareOnlyDecoder(for: AV_CODEC_ID_VP9))
        XCTAssertNil(VideoDecoder.hardwareOnlyDecoder(for: AV_CODEC_ID_MPEG2VIDEO))
    }
}


// MARK: - HDR brightness

@MainActor
final class HDRBrightnessTests: XCTestCase {
    /// Regression: Reel used to lower the video layers to "automatic" for HDR files and to "standard"
    /// (tone-mapped SDR) for files it did not recognize as HDR. Both engines must keep the full range,
    /// whatever the probe thinks of the file.
    func testBothEnginesAlwaysAskForTheFullRange() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let sdr = try Fixtures.make("range-sdr.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let hybrid = try HybridEngine(url: sdr, options: EngineOptions())
        XCTAssertEqual(hybrid.displayLayer.preferredDynamicRange, .high)
        XCTAssertTrue(hybrid.hdrStatus.requestsFullRange)
        XCTAssertEqual(hybrid.hdrStatus.format, .sdr, "an SDR file is still reported, and shown, as SDR")
        hybrid.shutdown()

        let native = NativeEngine(url: sdr, info: nil)   // no probe result at all
        XCTAssertEqual(native.playerLayer.preferredDynamicRange, .high)
        native.shutdown()
    }

    /// The request reaches the inner layer that draws the picture, which is what the display obeys.
    func testTheRequestIsWhatTheSystemLayersDefaultTo() {
        XCTAssertEqual(AVPlayerLayer().preferredDynamicRange, .high)
        XCTAssertEqual(AVSampleBufferDisplayLayer().preferredDynamicRange, .high)
        let layer = AVSampleBufferDisplayLayer()
        layer.preferredDynamicRange = .standard
        EDR.requestFullRange(on: layer)
        XCTAssertTrue(EDR.requestsFullRange(layer))
    }

    /// SDR video must not be pushed into HDR: its frames carry no PQ or HLG tagging, and that
    /// tagging is the only thing the display raises its range for.
    func testSDRFramesCarryNoHDRTagging() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let sdr = try Fixtures.make("range-sdr709.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                          "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-c:a", "aac"])
        let demuxer = try Demuxer(url: sdr)
        let v = try XCTUnwrap(demuxer.info.primaryVideo)
        for hardware in [true, false] {
            try demuxer.seek(to: 0)
            let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                           frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: 0, hardware: hardware)
            demuxer.setActiveStreams([v.index])
            var buffer: CVPixelBuffer?
            loop: while buffer == nil {
                switch demuxer.readPacket() {
                case .packet(let p):
                    guard p.streamIndex == v.index else { continue }
                    _ = decoder.send(p)
                    if case .frame(let out) = decoder.receive() { buffer = CMSampleBufferGetImageBuffer(out.sampleBuffer) }
                case .endOfStream:
                    _ = decoder.send(nil)
                    if case .frame(let out) = decoder.receive() { buffer = CMSampleBufferGetImageBuffer(out.sampleBuffer) }
                    break loop
                case .failure: break loop
                }
            }
            let pixelBuffer = try XCTUnwrap(buffer, "hardware=\(hardware)")
            let transfer = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String
            XCTAssertNotEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String, "hardware=\(hardware)")
            XCTAssertNotEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG as String, "hardware=\(hardware)")
            XCTAssertEqual(decoder.outputPixelFormat, "420v", "8-bit SDR stays 8-bit, hardware=\(hardware)")
            XCTAssertNil(CVBufferCopyAttachment(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil))
            XCTAssertEqual(decoder.observedColor?.format, .sdr)
        }
    }

    func testStatusWordingForEachSituation() {
        var meta = HDRMetadata(transfer: "smpte2084", primaries: "bt2020")
        meta.maxCLL = 1000
        let hdrDisplay = DisplayHDR(name: "XDR", potentialHeadroom: 16, currentHeadroom: 4)
        let idleHDRDisplay = DisplayHDR(name: "XDR", potentialHeadroom: 16, currentHeadroom: 1)
        let sdrDisplay = DisplayHDR(name: "Office", potentialHeadroom: 1, currentHeadroom: 1)

        let playing = HDRStatus(format: .hdr10, metadata: meta, display: hdrDisplay)
        XCTAssertTrue(playing.isDeliveringHDR)
        XCTAssertEqual(playing.summary, "HDR10 (PQ) · full HDR · highlights up to 4.0× SDR white")
        XCTAssertEqual(playing.displaySummary, "XDR · HDR up to 16× · now 4.0×")

        let waiting = HDRStatus(format: .hdr10, metadata: meta, display: idleHDRDisplay)
        XCTAssertFalse(waiting.isDeliveringHDR)
        XCTAssertTrue(waiting.summary.contains("has not raised its range"))

        let onSDR = HDRStatus(format: .hdr10, metadata: meta, display: sdrDisplay)
        XCTAssertFalse(onSDR.isDeliveringHDR)
        XCTAssertTrue(onSDR.summary.contains("System Settings ▸ Displays"))
        XCTAssertEqual(onSDR.displaySummary, "Office · SDR only (or HDR turned off for it)")

        let sdrFile = HDRStatus(format: .sdr, display: hdrDisplay)
        XCTAssertEqual(sdrFile.summary, "SDR")
        XCTAssertFalse(sdrFile.isDeliveringHDR, "an SDR file never counts as HDR, even on an HDR display")
    }
}
