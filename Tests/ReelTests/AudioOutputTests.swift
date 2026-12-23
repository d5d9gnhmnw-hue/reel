import AVFoundation
import AudioToolbox
import CFFmpeg
import CoreMedia
import XCTest
@testable import Reel

/// Multichannel output: what the audio renderer is handed for every layout from mono to 7.1 on both audio paths (PCM from
/// libavcodec, compressed Dolby for the system decoder), the stereo downmix, and what the statistics say about it.
/// Channel placement is proven in the decoded buffers and the layout tags they carry; nothing here is played through speakers.
final class AudioOutputTests: XCTestCase {
    // CoreAudio channel labels (kAudioChannelLabel_*).
    private static let left = 1, right = 2, center = 3, lfe = 4, leftSurround = 5, rightSurround = 6, leftCenter = 7, rightCenter = 8
    private static let centerSurround = 9, leftSurroundDirect = 10, rightSurroundDirect = 11, rearLeft = 33, rearRight = 34

    /// FFmpeg channel names in mask-bit order, and the CoreAudio labels each may legitimately sit under.
    private static let allowedLabels: [String: [Int]] = [
        "FL": [left], "FR": [right], "FC": [center], "LFE": [lfe], "BL": [leftSurround, rearLeft], "BR": [rightSurround, rearRight],
        "FLC": [leftCenter], "FRC": [rightCenter], "BC": [centerSurround], "SL": [leftSurround, leftSurroundDirect], "SR": [rightSurround, rightSurroundDirect],
    ]

    struct Probe {
        var channels = 0
        var rate: Int32 = 0
        var samples: [Float] = []
        var tag: AudioChannelLayoutTag = 0
        var bitmap: UInt32 = 0
        var report: AudioDecoder.OutputReport?
        var asDecoded: AudioMatrixSupport.Decoded {
            var d = AudioMatrixSupport.Decoded(); d.rate = rate; d.channels = channels; d.samples = samples; return d
        }
        var peak: Float { samples.map { abs($0) }.max() ?? 0 }
        /// RMS in dB relative to full scale.
        var rmsDB: Double {
            guard !samples.isEmpty else { return -200 }
            let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
            return 10 * log10(max(sum / Double(samples.count), 1e-20))
        }
    }

    /// Everything the first audio stream of `url` becomes on the PCM path, with the layout the sample buffers declare.
    static func probe(_ url: URL, preferStereo: Bool = false, matrixEncoding: Int64 = 0, enhancement: AudioEnhancementBox? = nil) throws -> Probe {
        let demuxer = try Demuxer(url: url)
        let stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
        demuxer.setActiveStreams([stream])
        let decoder = try AudioDecoder(parameters: demuxer.codecParameters(stream), timeBase: demuxer.timeBase(stream),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, preferStereo: preferStereo, matrixEncoding: matrixEncoding, enhancement: enhancement)
        var out = Probe()
        func drain() {
            while case .sample(let o) = decoder.receive() {
                out.channels = Int(decoder.channels); out.rate = decoder.sampleRate; out.report = decoder.outputReport
                if let description = CMSampleBufferGetFormatDescription(o.sampleBuffer) {
                    var size = 0
                    if let layout = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &size) {
                        out.tag = layout.pointee.mChannelLayoutTag; out.bitmap = layout.pointee.mChannelBitmap.rawValue
                    }
                }
                guard let block = CMSampleBufferGetDataBuffer(o.sampleBuffer) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                var data = [UInt8](repeating: 0, count: length)
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &data)
                data.withUnsafeBytes { out.samples.append(contentsOf: $0.bindMemory(to: Float.self)) }
            }
        }
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p): if p.streamIndex == stream { _ = decoder.send(p); drain() }
            case .endOfStream, .failure: break loop
            }
        }
        _ = decoder.send(nil); drain()
        return out
    }

    private func wav(_ layout: String, name: String = "ao") throws -> URL {
        try XCTUnwrap(AudioFixtureMaker.tones(name, codec: ["-c:a", "pcm_f32le"], layout: layout, rate: 48000, ext: "wav"), "this ffmpeg cannot make \(layout)")
    }

    // MARK: - Layout tags and channel placement

    func testEveryLayoutReachesTheRendererWithItsTagAndEachToneInTheRightChannel() throws {
        guard Fixtures.available else { throw reelSkip("no ffmpeg") }
        let expected: [(layout: String, tag: AudioChannelLayoutTag?)] = [
            ("mono", kAudioChannelLayoutTag_Mono), ("stereo", kAudioChannelLayoutTag_Stereo), ("3.0", kAudioChannelLayoutTag_MPEG_3_0_A),
            ("quad", kAudioChannelLayoutTag_Quadraphonic), ("4.0", kAudioChannelLayoutTag_MPEG_4_0_A),
            ("5.0", kAudioChannelLayoutTag_MPEG_5_0_A), ("5.0(side)", kAudioChannelLayoutTag_MPEG_5_0_A),
            ("5.1", kAudioChannelLayoutTag_MPEG_5_1_A), ("5.1(side)", kAudioChannelLayoutTag_MPEG_5_1_A),
            ("6.1", kAudioChannelLayoutTag_MPEG_6_1_A), ("6.1(back)", kAudioChannelLayoutTag_MPEG_6_1_A),
            ("7.1", kAudioChannelLayoutTag_MPEG_7_1_C), ("7.1(wide)", kAudioChannelLayoutTag_MPEG_7_1_A),
            ("7.1(wide-side)", nil), ("hexagonal", nil),   // no CoreAudio tag matches: described by their channel bitmap
        ]
        for (layout, tag) in expected {
            let url = try wav(layout)
            let mask = try XCTUnwrap(AudioMatrixSupport.mask(of: layout))
            let bits = AudioMatrixSupport.setBits(mask)
            let p = try Self.probe(url)
            XCTAssertEqual(p.channels, bits.count, "\(layout): channel count reaches the renderer (not downmixed)")
            XCTAssertEqual(p.report?.downmixed, false, layout)
            if let tag {
                XCTAssertEqual(p.tag, tag, "\(layout): declared \(SurroundLayout.tagName(p.tag, bitmap: p.bitmap)), expected \(SurroundLayout.tagName(tag))")
            } else {
                XCTAssertEqual(p.tag, kAudioChannelLayoutTag_UseChannelBitmap, layout)
                XCTAssertEqual(UInt64(p.bitmap), mask, "\(layout): the bitmap is the source's channel mask")
            }
            // Each source channel's tone must sit in the output position whose label is one it may have.
            let labels = (tag ?? 0) != 0 ? SurroundLayout.labels(forTag: p.tag) : nil
            for (index, bit) in bits.enumerated() {
                let name = AudioFixtureMaker.channelNames[bit]
                let frequency = AudioMatrixSupport.frequencies[bit]
                let position = (0..<p.channels).max { AudioMatrixSupport.amplitude(p.asDecoded, channel: $0, frequency: frequency) < AudioMatrixSupport.amplitude(p.asDecoded, channel: $1, frequency: frequency) }!
                XCTAssertGreaterThan(AudioMatrixSupport.amplitude(p.asDecoded, channel: position, frequency: frequency), 0.1, "\(layout): the \(name) tone is missing")
                guard let labels, p.channels > 2 else {
                    if labels == nil { XCTAssertEqual(position, index, "\(layout): bitmap layouts keep FFmpeg's order (\(name))") }
                    continue
                }
                XCTAssertTrue(Self.allowedLabels[name]?.contains(labels[position]) ?? false,
                              "\(layout): the \(name) tone is in position \(position), labeled \(labels[position]) by \(SurroundLayout.tagName(p.tag))")
                // In 7.1 the tag's Ls Rs are the sides and Rls Rrs the rears: the two pairs must not be swapped.
                if layout == "7.1" {
                    switch name {
                    case "SL": XCTAssertEqual(labels[position], Self.leftSurround, "7.1 side left")
                    case "SR": XCTAssertEqual(labels[position], Self.rightSurround, "7.1 side right")
                    case "BL": XCTAssertEqual(labels[position], Self.rearLeft, "7.1 rear left")
                    case "BR": XCTAssertEqual(labels[position], Self.rearRight, "7.1 rear right")
                    default: break
                    }
                }
            }
        }
    }

    func testTagsMatchWhatCoreAudioSaysAboutEachLayout() {
        // The tables above rest on these CoreAudio facts; if a future macOS changes them this is the test that says so.
        XCTAssertEqual(SurroundLayout.labels(forTag: kAudioChannelLayoutTag_MPEG_5_1_A), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(SurroundLayout.labels(forTag: kAudioChannelLayoutTag_MPEG_7_1_C), [1, 2, 3, 4, 5, 6, 33, 34])
        XCTAssertEqual(SurroundLayout.labels(forTag: kAudioChannelLayoutTag_MPEG_6_1_A), [1, 2, 3, 4, 5, 6, 9])
    }

    func testHeightLayoutsBecomeSevenPointOneNotStereo() throws {
        guard Fixtures.available else { throw reelSkip("no ffmpeg") }
        let p = try Self.probe(try wav("7.1.4"))
        XCTAssertEqual(p.channels, 8, "a 12-channel layout is folded to 7.1, which the renderer can place or spatialize")
        XCTAssertEqual(p.tag, kAudioChannelLayoutTag_MPEG_7_1_C)
        XCTAssertEqual(p.report?.downmixed, true)
        XCTAssertLessThanOrEqual(p.peak, 1.0)
        // Front left, front right and center keep their own channels.
        let f = AudioMatrixSupport.frequencies
        func a(_ ch: Int, _ bit: Int) -> Double { AudioMatrixSupport.amplitude(p.asDecoded, channel: ch, frequency: f[bit]) }
        XCTAssertGreaterThan(a(0, 0), 0.1); XCTAssertGreaterThan(a(1, 1), 0.1); XCTAssertGreaterThan(a(2, 2), 0.1)
        XCTAssertGreaterThan(a(3, 3), 0.1, "LFE stays on its own channel")
    }

    func testDownmixSettingGivesStereoWithAStereoTag() throws {
        guard Fixtures.available else { throw reelSkip("no ffmpeg") }
        for layout in ["5.1", "7.1"] {
            let p = try Self.probe(try wav(layout), preferStereo: true)
            XCTAssertEqual(p.channels, 2, layout)
            XCTAssertEqual(p.tag, kAudioChannelLayoutTag_Stereo, layout)
            XCTAssertEqual(p.report?.downmixed, true)
            XCTAssertTrue(p.report?.line.contains("downmixed") ?? false)
        }
    }

    // MARK: - Downmix level (backlog a06)

    /// A 5.1 file with the same loud tone in every channel: the worst case for a downmix.
    private func loudFiveOne() throws -> URL {
        try Fixtures.make("ao-loud51.wav", ["-vn", "-filter_complex", "[1:a]volume=7.2,pan=5.1|c0=c0|c1=c0|c2=c0|c3=c0|c4=c0|c5=c0[a]", "-map", "[a]", "-c:a", "pcm_f32le"])
    }

    func testDownmixNeverPassesFullScaleAndLeavesNormalContentUntouched() throws {
        guard Fixtures.available else { throw reelSkip("no ffmpeg") }
        let loud = try loudFiveOne()
        let typical = try wav("5.1", name: "ao-typical")

        AudioDecoder.softLimiterEnabled = false
        let loudBefore = try Self.probe(loud, preferStereo: true)
        let typicalBefore = try Self.probe(typical, preferStereo: true)
        AudioDecoder.softLimiterEnabled = true
        let loudAfter = try Self.probe(loud, preferStereo: true)
        let typicalAfter = try Self.probe(typical, preferStereo: true)

        print(String(format: "downmix 5.1 → stereo, all channels loud:  peak before %.3f after %.3f · RMS before %.2f dBFS after %.2f dBFS",
                     loudBefore.peak, loudAfter.peak, loudBefore.rmsDB, loudAfter.rmsDB))
        print(String(format: "downmix 5.1 → stereo, one tone per channel: peak before %.3f after %.3f · RMS before %.2f dBFS after %.2f dBFS",
                     typicalBefore.peak, typicalAfter.peak, typicalBefore.rmsDB, typicalAfter.rmsDB))

        XCTAssertGreaterThan(loudBefore.peak, 1.5, "without the limiter the worst case really did pass full scale (the old behavior)")
        XCTAssertLessThanOrEqual(loudAfter.peak, 1.0, "no sample past full scale")
        XCTAssertEqual(loudAfter.samples.count, loudBefore.samples.count)
        // Content that never came near the knee is bit for bit what it was, so it is exactly as loud.
        XCTAssertLessThan(typicalBefore.peak, SoftLimiter.knee)
        XCTAssertEqual(typicalAfter.samples, typicalBefore.samples, "normal content is untouched")
        XCTAssertEqual(typicalAfter.rmsDB, typicalBefore.rmsDB, accuracy: 0.0001)
    }

    func testSoftLimiterMath() {
        var values: [Float] = [0, 0.5, -0.5, 0.89, -0.89, 0.95, -0.95, 1.0, 2.4, -2.4, 100, .nan, .infinity]
        let original = values
        values.withUnsafeMutableBufferPointer { SoftLimiter.process($0.baseAddress!, count: $0.count) }
        for i in 0..<5 { XCTAssertEqual(values[i], original[i], "below the knee nothing changes") }
        XCTAssertGreaterThan(values[5], 0.95 - 0.02); XCTAssertLessThan(values[5], 1.0)
        XCTAssertEqual(values[5], -values[6], "symmetric")
        XCTAssertLessThanOrEqual(values[7], 1.0); XCTAssertLessThanOrEqual(values[8], 1.0); XCTAssertEqual(values[8], -values[9])
        XCTAssertGreaterThan(values[7], values[5], "monotonic")
        XCTAssertGreaterThan(values[8], values[7])
        XCTAssertEqual(values[11], 0); XCTAssertEqual(values[12], 0)
        // Continuous at the knee: just above it the output is just above the knee.
        var near: [Float] = [SoftLimiter.knee + 0.001]
        near.withUnsafeMutableBufferPointer { SoftLimiter.process($0.baseAddress!, count: 1) }
        XCTAssertEqual(near[0], SoftLimiter.knee + 0.001, accuracy: 0.0001)
    }

    func testPermutationReordersFramesInPlace() {
        let layout = SurroundLayout.resolve(mask: 0x63F, channels: 8)
        XCTAssertEqual(layout.tag, kAudioChannelLayoutTag_MPEG_7_1_C)
        var frame: [Float] = [10, 11, 12, 13, 14, 15, 16, 17]   // FL FR FC LFE BL BR SL SR
        frame += frame.map { $0 + 100 }
        frame.withUnsafeMutableBufferPointer { layout.apply(to: $0.baseAddress!, frames: 2) }
        XCTAssertEqual(Array(frame[0..<8]), [10, 11, 12, 13, 16, 17, 14, 15], "sides before rears")
        XCTAssertEqual(Array(frame[8..<16]), [110, 111, 112, 113, 116, 117, 114, 115])
        // A layout whose order already is the tag's is left alone.
        let five = SurroundLayout.resolve(mask: 0x3F, channels: 6)
        XCTAssertTrue(five.permutation.isEmpty)
        XCTAssertEqual(five.tag, kAudioChannelLayoutTag_MPEG_5_1_A)
        XCTAssertEqual(SurroundLayout.resolve(mask: 0x3F3, channels: 8).tag, kAudioChannelLayoutTag_UseChannelBitmap)
    }

    // MARK: - The Dolby path declares the same layouts

    func testCompressedDolbyDeclaresTheTagsThePCMPathUses() throws {
        guard Fixtures.available else { throw reelSkip("no ffmpeg") }
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
        for (file, tag) in [("dolby-ac3-51.mkv", kAudioChannelLayoutTag_MPEG_5_1_A), ("dolby-eac3-51.ts", kAudioChannelLayoutTag_MPEG_5_1_A),
                            ("dolby-ac3-20.mkv", kAudioChannelLayoutTag_Stereo), ("dolby-eac3-20.ts", kAudioChannelLayoutTag_Stereo)] {
            let demuxer = try Demuxer(url: fixtures.appendingPathComponent(file))
            guard let stream = demuxer.info.audioStreams.first?.index else { continue }
            demuxer.setActiveStreams([stream])
            let decoder = DolbyPassthroughDecoder(parameters: demuxer.codecParameters(stream), timeBase: demuxer.timeBase(stream), startOffsetSeconds: demuxer.startOffsetSeconds)
            var declared: AudioChannelLayoutTag?
            loop: while declared == nil {
                switch demuxer.readPacket() {
                case .packet(let p):
                    guard p.streamIndex == stream else { continue }
                    _ = decoder.send(p)
                    if case .sample(let o) = decoder.receive(), let description = CMSampleBufferGetFormatDescription(o.sampleBuffer) {
                        var size = 0
                        declared = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &size)?.pointee.mChannelLayoutTag
                    }
                default: break loop
                }
            }
            XCTAssertEqual(declared, tag, "\(file): the compressed samples are described as \(SurroundLayout.tagName(declared ?? 0))")
        }
    }

    // MARK: - Engines: spatialization and the readout

    @MainActor
    private final class Events: PlaybackEngineDelegate {
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    @MainActor
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    @MainActor
    private func hybrid(_ file: String, options: EngineOptions = EngineOptions(), events: Events, configure: (HybridEngine) -> Void = { _ in }) throws -> HybridEngine {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(file)
        let engine = try HybridEngine(url: url, options: options)
        engine.delegate = events
        configure(engine)
        engine.load()
        spin(5) { engine.diagnostics.audioBuffers > 0 }
        return engine
    }

    @MainActor
    func testRendererMayRenderMultichannelAsSpatialAudioAndStaysThatAfterAReplacement() throws {
        let events = Events()
        let options = EngineOptions()
        let e = try hybrid("dolby-ac3-51.mkv", options: options, events: events)
        XCTAssertEqual(e.audioRenderer.allowedAudioSpatializationFormats, .multichannel, "multichannel may be spatialized; mono and stereo are left to the system")
        // A renderer that failed is replaced by a fresh one (the PCM fallback): it has the same permission.
        let simulated = try hybrid("dolby-ac3-51.mkv", options: options, events: events) { $0.simulateSystemAudioFailure = true }
        simulated.seek(to: 0.5)
        simulated.play()
        spin(6) { simulated.systemAudioFallbackReason != nil }
        XCTAssertNotNil(simulated.systemAudioFallbackReason)
        XCTAssertEqual(simulated.audioRenderer.allowedAudioSpatializationFormats, .multichannel)
        e.shutdown(); simulated.shutdown()
    }

    @MainActor
    func testNativeEngineAllowsMultichannelSpatializationWithoutTakingAnythingAway() throws {
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        item.allowedAudioSpatializationFormats = .monoAndStereo
        NativeEngine.allowSpatialization(on: item)
        XCTAssertEqual(item.allowedAudioSpatializationFormats, .monoStereoAndMultichannel, "adds multichannel, keeps what was allowed")
        let plain = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        let before = plain.allowedAudioSpatializationFormats
        NativeEngine.allowSpatialization(on: plain)
        XCTAssertTrue(plain.allowedAudioSpatializationFormats.contains(.multichannel))
        XCTAssertTrue(plain.allowedAudioSpatializationFormats.isSuperset(of: before))
        let off = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        off.allowedAudioSpatializationFormats = []
        NativeEngine.allowSpatialization(on: off)
        XCTAssertEqual(off.allowedAudioSpatializationFormats, .multichannel)
    }

    @MainActor
    func testStatisticsNameSourceLayoutRendererLayoutAndOutputDevice() throws {
        let events = Events()
        let compressed = try hybrid("dolby-ac3-51.mkv", events: events)
        let st = compressed.statistics()
        XCTAssertEqual(st.audioOutput, "5.1 → AC-3 packets · system decoder · MPEG 5.1 A")
        XCTAssertEqual(st.audioSpatial, "multichannel allowed · system decides per output")
        XCTAssertFalse(st.audioDevice?.isEmpty ?? true)
        XCTAssertTrue(compressed.audioOutputReport.hasPrefix("audio out: 5.1 → AC-3 packets"), compressed.audioOutputReport)
        compressed.shutdown()

        var options = EngineOptions()
        options.downmixToStereo = true
        let folded = try hybrid("dolby-eac3-51.mkv", options: options, events: events)
        spin(3) { folded.statistics().audioOutput != nil }
        let line = try XCTUnwrap(folded.statistics().audioOutput)
        XCTAssertTrue(line.hasSuffix("→ PCM float 2 ch · stereo (downmixed, peak-limited)"), line)
        XCTAssertTrue(line.hasPrefix("5.1"), line)
        folded.shutdown()
    }

    @MainActor
    func testAnOutputRouteChangeRestartsTheAudioWithoutLosingTheLayout() throws {
        let events = Events()
        let e = try hybrid("dolby-ac3-51.mkv", events: events)
        e.play()
        spin(4) { e.currentTime > 0.4 }
        let before = e.currentTime
        spin(0.3)
        e.handleAudioOutputConfigurationChanged()
        spin(4) { e.currentTime > before + 0.5 }
        XCTAssertGreaterThan(e.currentTime, before + 0.4, "playback goes on from the clock")
        XCTAssertEqual(e.diagnostics.audioStatus, "rendering")
        XCTAssertEqual(e.audioRenderer.allowedAudioSpatializationFormats, .multichannel)
        XCTAssertEqual(e.statistics().audioOutput, "5.1 → AC-3 packets · system decoder · MPEG 5.1 A")
        e.shutdown()
    }

    func testOutputRouteIsReadFromCoreAudio() {
        if let route = AudioOutputRoute.current() {
            XCTAssertFalse(route.name.isEmpty)
            XCTAssertGreaterThanOrEqual(route.channels, 0)
        }
        let route = AudioOutputRoute(name: "Studio Display Speakers", channels: 2, transport: "DisplayPort", sampleRate: 48000)
        XCTAssertEqual(route.summary, "Studio Display Speakers · DisplayPort · 2 ch · 48 kHz")
        XCTAssertEqual(SpatializationText.line(allowed: .multichannel, route: route),
                       "Studio Display Speakers · DisplayPort · 2 ch · 48 kHz · spatial audio: multichannel allowed · system decides per output")
        XCTAssertEqual(SpatializationText.allowedLine([]), "not allowed")
        XCTAssertEqual(SpatializationText.describe([]), "off")
        XCTAssertEqual(SpatializationText.describe(.monoStereoAndMultichannel), "mono, stereo and multichannel")
        XCTAssertTrue(SpatializationText.line(allowed: .multichannel, route: nil).hasPrefix("no output device"))
    }
}
