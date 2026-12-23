import AudioToolbox
import AVFoundation
import CFFmpeg
import CoreMedia
import XCTest
@testable import Reel

/// Dolby Digital / Digital Plus handed to the system as compressed audio: header parsing, format
/// descriptions, timestamps, seeks, track switches, end of file, downmix, and the automatic fallback to PCM.
/// Fixtures (3 s each, AC-3 and E-AC-3, 5.1 and stereo, MKV and MPEG-TS) live in Fixtures/dolby-*.
@MainActor
final class DolbyAudioTests: XCTestCase {
    private struct Case {
        let file: String
        let codec: DolbyAudioFormat.Codec
        let channels: Int
        let name: String
    }

    private static let cases: [Case] = [
        Case(file: "dolby-ac3-51.mkv", codec: .ac3, channels: 6, name: "Dolby Digital 5.1"),
        Case(file: "dolby-ac3-20.mkv", codec: .ac3, channels: 2, name: "Dolby Digital stereo"),
        Case(file: "dolby-eac3-51.mkv", codec: .eac3, channels: 6, name: "Dolby Digital Plus 5.1"),
        Case(file: "dolby-eac3-20.mkv", codec: .eac3, channels: 2, name: "Dolby Digital Plus stereo"),
        Case(file: "dolby-ac3-51.ts", codec: .ac3, channels: 6, name: "Dolby Digital 5.1"),
        Case(file: "dolby-ac3-20.ts", codec: .ac3, channels: 2, name: "Dolby Digital stereo"),
        Case(file: "dolby-eac3-51.ts", codec: .eac3, channels: 6, name: "Dolby Digital Plus 5.1"),
        Case(file: "dolby-eac3-20.ts", codec: .eac3, channels: 2, name: "Dolby Digital Plus stereo"),
    ]

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func engine(_ file: String, options: EngineOptions = EngineOptions(), events: Events, configure: (HybridEngine) -> Void = { _ in }) throws -> HybridEngine {
        let engine = try HybridEngine(url: fixture(file), options: options)
        engine.delegate = events
        configure(engine)
        engine.load()
        spin(5) { engine.diagnostics.audioBuffers > 0 }
        return engine
    }

    /// Every audio packet of a file, with the demuxer's timing facts.
    private func audioPackets(_ file: String, limit: Int = .max) throws -> (packets: [Packet], demuxer: Demuxer, stream: Int) {
        let demuxer = try Demuxer(url: fixture(file))
        let stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
        demuxer.setActiveStreams([stream])
        var packets: [Packet] = []
        loop: while packets.count < limit {
            switch demuxer.readPacket() {
            case .packet(let p): if p.streamIndex == stream { packets.append(p) }
            case .endOfStream, .failure: break loop
            }
        }
        return (packets, demuxer, stream)
    }

    private func bytes(of packet: Packet) -> [UInt8] {
        Array(UnsafeBufferPointer(start: packet.pointer.pointee.data, count: Int(packet.pointer.pointee.size)))
    }

    private func parse(_ data: [UInt8]) -> DolbyAudioFormat? {
        data.withUnsafeBufferPointer { DolbyAudioFormat.parse($0) }
    }

    // MARK: - Format description

    func testHeadersOfEveryFixtureAreReadFromTheBitstream() throws {
        for c in Self.cases {
            let first = try XCTUnwrap(audioPackets(c.file, limit: 1).packets.first, c.file)
            let data = bytes(of: first)
            let format = try XCTUnwrap(parse(data), "\(c.file): header")
            XCTAssertEqual(format.codec, c.codec, c.file)
            XCTAssertEqual(format.sampleRate, 48_000, c.file)
            XCTAssertEqual(format.channelCount, c.channels, c.file)
            XCTAssertEqual(format.framesPerSyncframe, 1536, "\(c.file): AC-3 is 6 blocks of 256, so is ffmpeg's E-AC-3")
            XCTAssertEqual(format.syncframeSize, data.count, "\(c.file): the header's frame size must be the packet size")
            XCTAssertFalse(format.isDependentSubstream)
            XCTAssertFalse(format.isAtmos, "nothing signals Atmos in these files")
            XCTAssertEqual(format.displayName, c.name, c.file)
        }
    }

    func testFormatDescriptionCarriesRateChannelsFramesPerPacketAndLayout() throws {
        for c in Self.cases {
            let first = try XCTUnwrap(audioPackets(c.file, limit: 1).packets.first)
            let format = try XCTUnwrap(parse(bytes(of: first)))
            let description = try XCTUnwrap(format.makeFormatDescription(), c.file)
            let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
            XCTAssertEqual(asbd.mFormatID, c.codec == .ac3 ? kAudioFormatAC3 : kAudioFormatEnhancedAC3, c.file)
            XCTAssertEqual(asbd.mSampleRate, 48_000)
            XCTAssertEqual(asbd.mFramesPerPacket, 1536)
            XCTAssertEqual(Int(asbd.mChannelsPerFrame), c.channels)
            var size = 0
            let layout = try XCTUnwrap(CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &size)?.pointee)
            XCTAssertEqual(layout.mChannelLayoutTag, c.channels == 6 ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_Stereo, c.file)
        }
    }

    /// Builds a syncframe header (no payload) from fields, MSB first.
    private func eac3Header(strmtyp: Int = 0, frmsiz: Int = 100, fscod: Int, fscod2: Int = 0, numblkscod: Int = 3, acmod: Int, lfe: Int, bsid: Int = 16) -> [UInt8] {
        var bits: [Int] = []
        func put(_ v: Int, _ n: Int) { for i in (0..<n).reversed() { bits.append((v >> i) & 1) } }
        put(0x0B77, 16); put(strmtyp, 2); put(0, 3); put(frmsiz, 11); put(fscod, 2)
        put(fscod == 3 ? fscod2 : numblkscod, 2)
        put(acmod, 3); put(lfe, 1); put(bsid, 5)
        put(0, 40)
        var out = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
        for (i, b) in bits.enumerated() where b == 1 { out[i / 8] |= UInt8(0x80 >> (i % 8)) }
        return out
    }

    func testEAC3FramesPerPacketFollowTheBlockCount() throws {
        for (code, blocks) in [(0, 1), (1, 2), (2, 3), (3, 6)] {
            let f = try XCTUnwrap(parse(eac3Header(fscod: 0, numblkscod: code, acmod: 7, lfe: 1)))
            XCTAssertEqual(f.framesPerSyncframe, 256 * blocks, "numblkscod \(code)")
            XCTAssertEqual(f.syncframeSize, 202)
            XCTAssertEqual(f.channelCount, 6)
        }
        // fscod 3 selects the reduced rates and always 6 blocks.
        let half = try XCTUnwrap(parse(eac3Header(fscod: 3, fscod2: 0, acmod: 2, lfe: 0)))
        XCTAssertEqual(half.sampleRate, 24_000)
        XCTAssertEqual(half.framesPerSyncframe, 1536)
        let f44 = try XCTUnwrap(parse(eac3Header(fscod: 1, acmod: 7, lfe: 1)))
        XCTAssertEqual(f44.sampleRate, 44_100)
        let dependent = try XCTUnwrap(parse(eac3Header(strmtyp: 1, fscod: 0, acmod: 7, lfe: 0)))
        XCTAssertTrue(dependent.isDependentSubstream)
    }

    func testOddRatesAndTheFrameSizeTableMatchWhatFFmpegWrites() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        for rate in [44_100, 32_000] {
            let url = try Fixtures.make("dolby-ac3-\(rate).ac3", ["-map", "0:v:0", "-map", "1:a:0", "-vn", "-c:a", "ac3", "-ar", "\(rate)", "-b:a", "192k"], seconds: 1)
            let demuxer = try Demuxer(url: url)
            let stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
            demuxer.setActiveStreams([stream])
            var checked = 0
            while case .packet(let p) = demuxer.readPacket(), checked < 20 {
                let data = bytes(of: p)
                let f = try XCTUnwrap(parse(data))
                XCTAssertEqual(f.sampleRate, rate)
                XCTAssertEqual(f.syncframeSize, data.count, "frame size table at \(rate) Hz")
                checked += 1
            }
            XCTAssertGreaterThan(checked, 10)
        }
    }

    func testStreamsTheSystemCannotCarryAreRefusedForPCM() throws {
        // Dependent substream first (7.1 extension), garbage, and 1+1 dual mono.
        let cases: [[UInt8]] = [eac3Header(strmtyp: 1, fscod: 0, acmod: 7, lfe: 1) + [UInt8](repeating: 0, count: 200),
                                [UInt8](repeating: 0x55, count: 400),
                                eac3Header(fscod: 0, acmod: 0, lfe: 0) + [UInt8](repeating: 0, count: 200),
                                eac3Header(fscod: 0, acmod: 3, lfe: 1) + [UInt8](repeating: 0, count: 200)]   // 3/0 + LFE has no system layout here
        for data in cases {
            let source = try audioPackets("dolby-eac3-51.mkv", limit: 1)
            let decoder = DolbyPassthroughDecoder(parameters: source.demuxer.codecParameters(source.stream), timeBase: source.demuxer.timeBase(source.stream), startOffsetSeconds: 0)
            let packet = try XCTUnwrap(Packet())
            av_new_packet(packet.pointer, Int32(data.count))
            _ = data.withUnsafeBufferPointer { memcpy(packet.pointer.pointee.data, $0.baseAddress, data.count) }
            _ = decoder.send(packet)
            XCTAssertTrue(decoder.needsPCMFallback, "\(Array(data.prefix(8)))")
        }
    }

    func testAtmosIsNamedOnlyWhenSignaled() {
        let plain = DolbyAudioFormat(codec: .eac3, sampleRate: 48_000, acmod: 7, mainChannels: 5, hasLFE: true, framesPerSyncframe: 1536,
                                     bitstreamID: 16, syncframeSize: 768, isDependentSubstream: false)
        XCTAssertEqual(plain.displayName, "Dolby Digital Plus 5.1")
        var atmos = plain
        atmos.isAtmos = true
        XCTAssertEqual(atmos.displayName, "Dolby Digital Plus 5.1 Atmos")
    }

    // MARK: - Timestamps

    func testPacketsBecomeContiguousTimedSamplesWithTheRightDuration() throws {
        for file in ["dolby-ac3-51.mkv", "dolby-eac3-20.ts"] {
            let source = try audioPackets(file)
            let decoder = DolbyPassthroughDecoder(parameters: source.demuxer.codecParameters(source.stream),
                                                  timeBase: source.demuxer.timeBase(source.stream), startOffsetSeconds: source.demuxer.startOffsetSeconds)
            var outputs: [AudioDecoder.Output] = []
            for packet in source.packets {
                XCTAssertEqual(decoder.send(packet), 0)
                while case .sample(let o) = decoder.receive() { outputs.append(o) }
            }
            XCTAssertEqual(outputs.count, source.packets.count, file)
            XCTAssertFalse(decoder.needsPCMFallback)
            let duration = 1536.0 / 48_000
            for (i, o) in outputs.enumerated() {
                XCTAssertEqual(CMSampleBufferGetDuration(o.sampleBuffer).seconds, duration, accuracy: 1e-9, file)
                XCTAssertEqual((o.end - o.start).seconds, duration, accuracy: 1e-9)
                XCTAssertEqual(CMSampleBufferGetNumSamples(o.sampleBuffer), 1)
                if i > 0 { XCTAssertEqual(o.start, outputs[i - 1].end, "\(file): gapless at \(i)") }
            }
            // The first sample starts at the first packet's timestamp, relative to the stream start.
            let first = source.packets[0]
            let expected = FFmpeg.seconds(first.pts, source.demuxer.timeBase(source.stream)).map { $0 - source.demuxer.startOffsetSeconds } ?? 0
            XCTAssertEqual(outputs[0].start.seconds, expected, accuracy: 0.001, file)
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(outputs[0].sampleBuffer))
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), file.contains("eac3") ? kAudioFormatEnhancedAC3 : kAudioFormatAC3)
            XCTAssertEqual(outputs.last!.end.seconds, Double(source.packets.count) * duration + outputs[0].start.seconds, accuracy: 0.001)
        }
    }

    func testAFlushRestartsTheTimelineAtTheNextPacket() throws {
        let source = try audioPackets("dolby-ac3-51.mkv")
        let decoder = DolbyPassthroughDecoder(parameters: source.demuxer.codecParameters(source.stream),
                                              timeBase: source.demuxer.timeBase(source.stream), startOffsetSeconds: 0)
        _ = decoder.send(source.packets[0]); _ = decoder.send(source.packets[1])
        decoder.flush()
        if case .sample = decoder.receive() { XCTFail("a flush must drop queued samples") }
        _ = decoder.send(source.packets[40])
        guard case .sample(let out) = decoder.receive() else { return XCTFail("no sample after flush") }
        let expected = FFmpeg.seconds(source.packets[40].pts, source.demuxer.timeBase(source.stream)) ?? 0
        XCTAssertEqual(out.start.seconds, expected, accuracy: 0.001, "re-anchored to the packet's own time, not the old counter")
    }

    // MARK: - The engine, system path

    func testEveryFixturePlaysOnTheSystemDecoderWithoutFallback() throws {
        for c in Self.cases {
            let events = Events()
            let e = try engine(c.file, events: events)
            e.play()
            spin(6) { e.currentTime > 1.0 }
            XCTAssertGreaterThan(e.currentTime, 0.9, "\(c.file): the clock advances")
            let stats = e.statistics()
            XCTAssertEqual(stats.audioPath, "\(c.name) · system decoder", c.file)
            XCTAssertNil(e.systemAudioFallbackReason, c.file)
            XCTAssertGreaterThan(e.diagnostics.audioBuffers, 0, c.file)
            XCTAssertEqual(e.diagnostics.audioStatus, "rendering", c.file)
            XCTAssertNil(events.failure, c.file)
            e.shutdown()
        }
    }

    func testSeekPauseResumeAndRateChangesKeepTheSystemPath() throws {
        let events = Events()
        let e = try engine("dolby-eac3-51.mkv", events: events)
        e.play()
        spin(4) { e.currentTime > 0.5 }
        e.seek(to: 1.7)
        spin(4) { e.diagnostics.audioBuffers > 0 && e.currentTime >= 1.7 }
        XCTAssertGreaterThan(e.diagnostics.audioBuffers, 0, "audio flows again after the seek")
        XCTAssertEqual(e.currentTime, 1.8, accuracy: 0.4)
        // The first buffers after a seek are the packets at or just before the target.
        e.pause()
        let held = e.currentTime
        spin(0.4)
        XCTAssertEqual(e.currentTime, held, accuracy: 0.03, "paused clock holds")
        e.rate = 1.5
        e.play()
        let before = e.currentTime
        spin(0.8)
        XCTAssertGreaterThan(e.currentTime - before, 0.7, "1.5× advances faster than real time")
        XCTAssertNil(e.systemAudioFallbackReason)
        XCTAssertTrue(e.statistics().audioPath?.hasSuffix("system decoder") ?? false)
        XCTAssertEqual(e.diagnostics.audioStatus, "rendering")
        XCTAssertNil(events.failure)
        e.shutdown()
    }

    func testSeekWhilePausedLandsAtTheTargetAndAudioFollowsOnResume() throws {
        let events = Events()
        let e = try engine("dolby-ac3-20.ts", events: events)
        e.seek(to: 2.0)
        spin(4) { e.diagnostics.audioBuffers > 0 }
        XCTAssertEqual(e.currentTime, 2.0, accuracy: 0.05)
        e.play()
        spin(3) { e.currentTime > 2.4 }
        XCTAssertGreaterThan(e.currentTime, 2.3)
        XCTAssertNil(e.systemAudioFallbackReason)
        e.shutdown()
    }

    func testPlayingToTheEndFinishesCleanly() throws {
        let events = Events()
        let e = try engine("dolby-eac3-20.mkv", events: events)
        e.play()
        spin(8) { events.reachedEnd }
        XCTAssertTrue(events.reachedEnd)
        XCTAssertNil(events.failure)
        XCTAssertNil(e.systemAudioFallbackReason)
        XCTAssertEqual(e.diagnostics.audioStatus, "rendering")
        // And it plays again from the start.
        e.seek(to: 0)
        e.play()
        spin(4) { e.currentTime > 0.5 }
        XCTAssertGreaterThan(e.currentTime, 0.4)
        e.shutdown()
    }

    func testSwitchingAudioTracksBetweenDolbyAndAACKeepsPositionAndPicksThePath() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("dolby-two-tracks.mkv", ["-map", "0:v", "-map", "1:a", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                              "-c:a:0", "eac3", "-ac:a:0", "6", "-c:a:1", "aac"], seconds: 4)
        let events = Events()
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.delegate = events
        e.load()
        spin(5) { e.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(e.statistics().audioPath?.hasSuffix("system decoder") ?? false)
        e.play()
        spin(4) { e.currentTime > 1.0 }
        let second = try XCTUnwrap(e.audioTracks.last)
        e.selectAudioTrack(second.id)
        spin(4) { e.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(e.statistics().audioPath?.hasPrefix("libavcodec → PCM") ?? false, e.statistics().audioPath ?? "nil")
        XCTAssertGreaterThan(e.currentTime, 0.9, "position survives the switch")
        e.selectAudioTrack(e.audioTracks[0].id)
        spin(4) { e.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(e.statistics().audioPath?.hasSuffix("system decoder") ?? false)
        XCTAssertGreaterThan(e.currentTime, 0.9)
        XCTAssertNil(e.systemAudioFallbackReason)
        XCTAssertNil(events.failure)
        e.shutdown()
    }

    // MARK: - Fallback and downmix

    func testForcedSystemFailureFallsBackToPCMWithoutLosingPosition() throws {
        for file in ["dolby-ac3-51.mkv", "dolby-eac3-51.ts"] {
            let events = Events()
            let e = try engine(file, events: events) { $0.simulateSystemAudioFailure = true }
            e.seek(to: 1.0)
            e.play()
            spin(6) { e.systemAudioFallbackReason != nil && e.currentTime > 1.4 }
            XCTAssertEqual(e.systemAudioFallbackReason, "system renderer rejected it", file)
            let path = try XCTUnwrap(e.statistics().audioPath)
            XCTAssertTrue(path.contains("decoded to PCM"), path)
            XCTAssertTrue(path.hasPrefix(file.contains("eac3") ? "Dolby Digital Plus 5.1" : "Dolby Digital 5.1"), path)
            XCTAssertGreaterThan(e.currentTime, 0.95, "no jump back to the start")
            XCTAssertLessThan(e.currentTime, 2.9, "no jump forward")
            XCTAssertTrue(e.isPlaying)
            XCTAssertEqual(e.diagnostics.audioStatus, "rendering", "the replacement renderer is healthy")
            XCTAssertNil(events.failure, "the user never sees an error")
            XCTAssertTrue(e.decoderDescription.contains("PCM"))
            // The PCM path keeps working through a seek and to the end.
            e.seek(to: 2.2)
            spin(6) { events.reachedEnd }
            XCTAssertTrue(events.reachedEnd, file)
            e.shutdown()
        }
    }

    func testFailureStaysOnPCMForTheRestOfTheFile() throws {
        let events = Events()
        let e = try engine("dolby-ac3-20.mkv", events: events) { $0.simulateSystemAudioFailure = true }
        e.play()
        spin(5) { e.systemAudioFallbackReason != nil }
        XCTAssertNotNil(e.systemAudioFallbackReason)
        e.seek(to: 0.5)
        spin(3) { e.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(e.statistics().audioPath?.contains("decoded to PCM") ?? false, "does not retry the failing path on every seek")
        e.shutdown()
    }

    func testDownmixToStereoKeepsThePCMPath() throws {
        let events = Events()
        var options = EngineOptions()
        options.downmixToStereo = true
        let e = try engine("dolby-eac3-51.mkv", options: options, events: events)
        e.play()
        spin(4) { e.currentTime > 0.6 }
        let path = try XCTUnwrap(e.statistics().audioPath)
        XCTAssertEqual(path, "Dolby Digital Plus 5.1 · decoded to PCM (downmix to stereo is on)")
        XCTAssertNil(e.systemAudioFallbackReason, "choosing PCM is not a fallback")
        XCTAssertTrue(e.decoderDescription.contains("stereo"), e.decoderDescription)
        XCTAssertGreaterThan(e.currentTime, 0.5)
        XCTAssertNil(events.failure)
        e.shutdown()
    }

    func testReportLineNamesPathAndFallbackForDecodeTest() throws {
        let events = Events()
        let e = try engine("dolby-eac3-51.ts", events: events)
        XCTAssertEqual(e.audioPathReport, "Dolby Digital Plus 5.1 · system decoder · fallback: none")
        e.shutdown()
    }
}
