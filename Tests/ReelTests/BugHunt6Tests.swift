import AVFoundation
import CFFmpeg
import CoreMedia
import XCTest
@testable import Reel

/// Round 6: Dolby passthrough, native subtitle selection, language codes, rotated and interlaced files.
@MainActor
final class BugHunt6Tests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func packets(_ file: String, limit: Int) throws -> (packets: [Packet], demuxer: Demuxer, stream: Int) {
        let demuxer = try Demuxer(url: fixture(file))
        let stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
        demuxer.setActiveStreams([stream])
        var out: [Packet] = []
        loop: while out.count < limit {
            switch demuxer.readPacket() {
            case .packet(let p): if p.streamIndex == stream { out.append(p) }
            case .endOfStream, .failure: break loop
            }
        }
        return (out, demuxer, stream)
    }

    private func makePacket(_ data: [UInt8], pts: Int64 = Int64(REEL_AV_NOPTS_VALUE)) throws -> Packet {
        let packet = try XCTUnwrap(Packet())
        av_new_packet(packet.pointer, Int32(data.count))
        _ = data.withUnsafeBufferPointer { memcpy(packet.pointer.pointee.data, $0.baseAddress, data.count) }
        packet.pointer.pointee.pts = pts
        return packet
    }

    private func bytes(_ p: Packet) -> [UInt8] {
        Array(UnsafeBufferPointer(start: p.pointer.pointee.data, count: Int(p.pointer.pointee.size)))
    }

    // MARK: - 1. Dolby header parser and decoder

    func testParserSurvivesRandomAndTruncatedInput() throws {
        var rng = SystemRandomNumberGenerator()
        let real = try packets("dolby-eac3-51.mkv", limit: 1).packets[0]
        let ac3 = try packets("dolby-ac3-51.ts", limit: 1).packets[0]
        for seed in [bytes(real), bytes(ac3)] {
            for cut in 0...min(seed.count, 64) {   // every truncation of the header
                let part = Array(seed.prefix(cut))
                part.withUnsafeBufferPointer { _ = DolbyAudioFormat.parse($0); if let f = DolbyAudioFormat.parse($0) { _ = DolbyAudioFormat.frameCount(in: $0, format: f) } }
            }
            for _ in 0..<20_000 {
                var data = seed
                for _ in 0..<Int.random(in: 1...6, using: &rng) { data[Int.random(in: 0..<min(data.count, 16), using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
                data.withUnsafeBufferPointer {
                    guard let f = DolbyAudioFormat.parse($0) else { return }
                    XCTAssertTrue([48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000].contains(f.sampleRate), "\(f.sampleRate)")
                    XCTAssertTrue((1...8).contains(f.channelCount))
                    XCTAssertGreaterThan(f.syncframeSize, 0)
                    XCTAssertTrue([256, 512, 768, 1536].contains(f.framesPerSyncframe))
                    _ = DolbyAudioFormat.frameCount(in: $0, format: f)
                    _ = f.makeFormatDescription()
                }
            }
        }
    }

    /// A transport stream that switches from AC-3 to E-AC-3 (or changes rate/layout) must not have the new
    /// packets thrown away: the system description is fixed to the first frame, so the stream goes to PCM.
    func testCodecSwitchMidStreamIsNotSilentlyDropped() throws {
        let first = try packets("dolby-ac3-51.ts", limit: 2)
        let other = try packets("dolby-eac3-51.ts", limit: 2)
        let decoder = DolbyPassthroughDecoder(parameters: first.demuxer.codecParameters(first.stream),
                                              timeBase: first.demuxer.timeBase(first.stream), startOffsetSeconds: 0)
        XCTAssertEqual(decoder.send(first.packets[0]), 0)
        if case .sample = decoder.receive() {} else { XCTFail("first packet should produce a sample") }
        let r = decoder.send(other.packets[0])
        var produced = false
        if case .sample = decoder.receive() { produced = true }
        XCTAssertTrue(decoder.needsPCMFallback || produced, "an E-AC-3 packet after AC-3 vanished without a fallback (send returned \(r))")
    }

    func testSampleRateChangeMidStreamRequestsFallback() throws {
        let first = try packets("dolby-ac3-51.mkv", limit: 1)
        let real = bytes(first.packets[0])
        let decoder = DolbyPassthroughDecoder(parameters: first.demuxer.codecParameters(first.stream),
                                              timeBase: first.demuxer.timeBase(first.stream), startOffsetSeconds: 0)
        XCTAssertEqual(decoder.send(first.packets[0]), 0)
        _ = decoder.receive()
        // Same frame size table row, fscod 1 (44.1 kHz): bits 32-33 of the header. Size now disagrees; make a clean 44.1 frame.
        var changed = real
        changed[4] = (changed[4] & 0x3F) | 0x40
        // frmsizecod stays; frame size for 44.1 kHz is 1 or 2 words longer, so pad to it.
        let f = changed.withUnsafeBufferPointer { DolbyAudioFormat.parse($0) }
        let size = try XCTUnwrap(f).syncframeSize
        changed += [UInt8](repeating: 0, count: max(0, size - changed.count))
        XCTAssertEqual(try XCTUnwrap(f).sampleRate, 44_100)
        _ = decoder.send(try makePacket(changed))
        var produced = false
        if case .sample(let o) = decoder.receive() { produced = true
            XCTAssertEqual(CMTimeGetSeconds(o.end - o.start), 1536.0 / 48_000, accuracy: 1e-6, "timeline must use the new rate or not be used") }
        XCTAssertTrue(decoder.needsPCMFallback, "a 44.1 kHz frame was played as 48 kHz (produced sample: \(produced))")
    }

    /// Two Dolby tracks the system path cannot carry (3.1): after the first falls back, switching to the
    /// second must fall back too instead of leaving it silent.
    func testSecondUnsupportedDolbyTrackStillFallsBack() throws {
        let events = NullEvents()
        let e = try HybridEngine(url: fixture("dolby-two-31.mkv"), options: EngineOptions())
        e.delegate = events
        e.load()
        spin(5) { e.diagnostics.audioBuffers > 0 && e.systemAudioFallbackReason != nil }
        XCTAssertNotNil(e.systemAudioFallbackReason)
        e.play()
        spin(2) { e.currentTime > 0.5 }
        e.selectAudioTrack(e.audioTracks[1].id)
        spin(5) { e.diagnostics.audioBuffers > 3 }
        XCTAssertGreaterThan(e.diagnostics.audioBuffers, 3, "second track is silent after the first one fell back: \(e.statistics().audioPath ?? "nil")")
        e.shutdown()
    }

    /// Gapless timeline against the container's own timestamps over ten minutes of audio.
    func testTenMinuteTimelineStaysWithinAFrameOfTheContainerClock() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        for (codec, rate) in [("ac3", 48_000), ("eac3", 44_100), ("ac3", 32_000)] {
            let url = Fixtures.dir.appendingPathComponent("drift-\(codec)-\(rate).ts")
            try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
                p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=\(rate)",
                               "-t", "600", "-ac", "6", "-c:a", codec, url.path]
                try p.run(); p.waitUntilExit()
                XCTAssertEqual(p.terminationStatus, 0)
            }
            let demuxer = try Demuxer(url: url)
            let stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
            demuxer.setActiveStreams([stream])
            let decoder = DolbyPassthroughDecoder(parameters: demuxer.codecParameters(stream), timeBase: demuxer.timeBase(stream),
                                                  startOffsetSeconds: demuxer.startOffsetSeconds)
            var worst = 0.0, count = 0
            loop: while true {
                switch demuxer.readPacket() {
                case .packet(let p):
                    guard p.streamIndex == stream else { continue }
                    XCTAssertEqual(decoder.send(p), 0)
                    guard case .sample(let o) = decoder.receive(), let t = FFmpeg.seconds(p.pts, demuxer.timeBase(stream)) else { continue }
                    worst = max(worst, abs(o.start.seconds - (t - demuxer.startOffsetSeconds)))
                    count += 1
                default: break loop
                }
            }
            print("DRIFT \(codec) \(rate) Hz: \(count) packets, worst |timeline - container| = \(worst * 1000) ms")
            XCTAssertGreaterThan(count, 10_000)
            XCTAssertLessThan(worst, 0.01, "\(codec) \(rate): timeline slid away from the container's timestamps")
        }
    }

    // MARK: - 3. Language codes and track choice

    func testSameLanguageNormalizesToOneCodeWhateverTheSpelling() {
        let pairs: [(String, String)] = [("tgl", "tl"), ("yid", "yi"), ("ji", "yi"), ("mal", "ml"), ("ltz", "lb"), ("bel", "be"), ("kaz", "kk"),
                                         ("bos", "bs"), ("mlt", "mt"), ("nep", "ne"), ("mar", "mr"), ("kan", "kn"), ("sin", "si"),
                                         ("zh-Hant-TW", "zh"), ("cmn-Hans-CN", "zh"), ("pt-BR", "pt"), ("PT_pt", "pt"), ("nob", "no"), ("iw", "he"),
                                         ("heb", "he"), ("  ENG ", "en"), ("fil", "fil")]
        for (raw, expected) in pairs { XCTAssertEqual(LanguageCodes.normalize(raw), expected, raw) }
        for raw in ["und", "mul", "zxx", "", "  ", "-", "_US", "und-Latn"] { XCTAssertNil(LanguageCodes.normalize(raw), "\(raw)") }
    }

    func testPreferredLanguageSkipsCommentaryAndDescriptiveAudio() {
        func c(_ id: String, _ title: String, _ lang: String = "eng") -> TrackCandidate { TrackCandidate(id: id, title: title, language: lang) }
        for extra in ["Commentary", "Director's Commentary", "English (Audio Description)", "Descriptive Audio", "Audio described", "English · Commentary track"] {
            let candidates = [c("a:0", extra), c("a:1", "English · Dolby Digital 5.1"), c("a:2", "German", "ger")]
            XCTAssertEqual(TrackMatching.decideAudio(remembered: nil, preferred: "en", candidates: candidates, currentID: "a:2"), .select("a:1"), extra)
        }
        // With nothing else in that language, the commentary is still better than another language.
        XCTAssertEqual(TrackMatching.decideAudio(remembered: nil, preferred: "en", candidates: [c("a:0", "Commentary"), c("a:1", "German", "ger")], currentID: "a:1"), .select("a:0"))
    }

    // MARK: - 4. Rotated and interlaced video

    private func run(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, args.joined(separator: " "))
    }

    /// 640x360, left half white, right half black, rotated by display matrix metadata (counterclockwise degrees).
    private func rotatedFixture(_ rotation: Int, ext: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let base = Fixtures.dir.appendingPathComponent("halves.mp4")
        if !FileManager.default.fileExists(atPath: base.path) {
            try run(["-f", "lavfi", "-i", "color=c=black:s=640x360:r=25:d=2,drawbox=x=0:y=0:w=320:h=360:color=white:t=fill",
                     "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "5", base.path])
        }
        let url = Fixtures.dir.appendingPathComponent("halves-rot\(rotation).\(ext)")
        if !FileManager.default.fileExists(atPath: url.path) {
            try run(["-display_rotation", "\(rotation)", "-i", base.path, "-c", "copy", url.path])
        }
        return url
    }

    func testRotationFromDisplayMatrixIsInTheProbeAndTheNaturalSize() throws {
        for (rotation, swapped) in [(90, true), (270, true), (180, false)] {
            for ext in ["mkv", "mp4"] {
                let url = try rotatedFixture(rotation, ext: ext)
                let info = try Demuxer(url: url).info
                let size = try XCTUnwrap(info.naturalSize)
                XCTAssertEqual(size, swapped ? CGSize(width: 360, height: 640) : CGSize(width: 640, height: 360), "\(rotation) \(ext)")
            }
        }
    }

    func testDecodedFramesComeOutUpright() throws {
        for (rotation, whiteSide) in [(90, "bottom"), (270, "top"), (180, "right")] {
            let url = try rotatedFixture(rotation, ext: "mkv")
            let demuxer = try Demuxer(url: url)
            let v = try XCTUnwrap(demuxer.info.primaryVideo)
            let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                           frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: 0, hardware: true)
            demuxer.setActiveStreams([v.index])
            var frame: VideoDecoder.Output?
            while frame == nil, case .packet(let p) = demuxer.readPacket() {
                guard p.streamIndex == v.index else { continue }
                _ = decoder.send(p)
                if case .frame(let o) = decoder.receive() { frame = o }
            }
            if frame == nil { _ = decoder.send(nil); if case .frame(let o) = decoder.receive() { frame = o } }
            let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(try XCTUnwrap(frame).sampleBuffer))
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
            XCTAssertEqual(rotation == 180 ? w > h : h > w, true, "\(rotation): \(w)x\(h)")
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            func at(_ fx: Double, _ fy: Double) -> Int { Int(luma[Int(fy * Double(h)) * stride + Int(fx * Double(w))]) }
            switch whiteSide {
            case "bottom": XCTAssertGreaterThan(at(0.5, 0.75), 200); XCTAssertLessThan(at(0.5, 0.25), 60)
            case "top": XCTAssertGreaterThan(at(0.5, 0.25), 200); XCTAssertLessThan(at(0.5, 0.75), 60)
            default: XCTAssertGreaterThan(at(0.75, 0.5), 200); XCTAssertLessThan(at(0.25, 0.5), 60)
            }
        }
    }

    private final class NullEvents: PlaybackEngineDelegate {
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }
}
