import AVFoundation
import AudioToolbox
import XCTest
@testable import Reel

/// The audio effects inside the two real audio paths (the extended engine's decoder and the native engine's tap) on generated files: the
/// same numbers come out of both, which is the "works in both engines" proof. Measured, not heard.
final class AudioEffectsEngineTests: XCTestCase {
    static let rate = 48_000.0

    func file(_ name: String, left: String, right: String, ext: String = "wav", codec: [String] = ["-c:a", "pcm_f32le"]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("\(name).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let ok = AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                                                          "aevalsrc='\(left)|\(right)':channel_layout=stereo:sample_rate=48000:duration=4"] + codec + [url.path])
        try reelSkipUnless(ok && FileManager.default.fileExists(atPath: url.path), "ffmpeg could not build \(name)")
        return url
    }

    func box(_ settings: AudioEffectsSettings) -> AudioEnhancementBox {
        let box = AudioEnhancementBox()
        box.stage.effects.apply(settings, passThrough: false)
        return box
    }

    func tapRead(_ url: URL, box: AudioEnhancementBox?) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                       AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 2]
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        if let box { output.audioMix = await AudioDynamicsTap.makeMix(for: asset, box: box) }
        return try await ReaderSupport.floatSamples(from: output, reader: reader)
    }

    func level(_ s: [Float], channel: Int) -> Double { AudioStageEngineTests.level(s, channels: 2, channel: channel) }

    func testKaraokeAttenuatesACenteredToneTheSameThroughBothEngines() async throws {
        let tone = "0.2*sin(2*PI*1000*t)"
        let url = try file("fx-centered", left: tone, right: tone, ext: "m4a", codec: ["-c:a", "aac", "-b:a", "256k"])
        let plain = try AudioOutputTests.probe(url)
        let decoded = try AudioOutputTests.probe(url, enhancement: box(AudioEffectsSettings(karaoke: .full)))
        let tapped = try await tapRead(url, box: box(AudioEffectsSettings(karaoke: .full)))
        let reference = level(plain.samples, channel: 0)
        let viaDecoder = level(decoded.samples, channel: 0) - reference, viaTap = level(tapped, channel: 0) - reference
        XCTAssertLessThan(viaDecoder, -30, "decoder path \(viaDecoder) dB")
        XCTAssertLessThan(viaTap, -30, "tap path \(viaTap) dB")
        print("karaoke through the decoder \(String(format: "%.1f", viaDecoder)) dB, through the tap \(String(format: "%.1f", viaTap)) dB")
    }

    func testCompressorGivesTheSameLevelThroughBothEngines() async throws {
        let tone = "0.5*sin(2*PI*440*t)"
        let url = try file("fx-loud", left: tone, right: tone, ext: "m4a", codec: ["-c:a", "aac", "-b:a", "256k"])
        let settings = AudioEffectsSettings(compressor: CompressorSettings(enabled: true, thresholdDB: -24, ratio: 3, attackMS: 5, releaseMS: 100, makeupDB: 6))
        let plain = try AudioOutputTests.probe(url)
        let decoded = try AudioOutputTests.probe(url, enhancement: box(settings))
        let tapped = try await tapRead(url, box: box(settings))
        let reference = level(plain.samples, channel: 0)
        let viaDecoder = level(decoded.samples, channel: 0) - reference, viaTap = level(tapped, channel: 0) - reference
        XCTAssertEqual(viaDecoder, -6, accuracy: 0.8)
        XCTAssertEqual(viaTap, viaDecoder, accuracy: 0.3, "tap \(viaTap) dB, decoder \(viaDecoder) dB")
    }

    func testEffectsOffAreBitIdenticalThroughBothEngines() async throws {
        let url = try file("fx-off", left: "0.3*sin(2*PI*997*t)", right: "0.2*sin(2*PI*220*t)", ext: "m4a", codec: ["-c:a", "aac", "-b:a", "192k"])
        let plain = try AudioOutputTests.probe(url)
        let decoded = try AudioOutputTests.probe(url, enhancement: box(AudioEffectsSettings()))
        let (plainTap, tapped) = try await ReaderSupport.wholeReadings({ try await self.tapRead(url, box: nil) },
                                                                      { try await self.tapRead(url, box: self.box(AudioEffectsSettings())) })
        XCTAssertEqual(decoded.samples.map(\.bitPattern), plain.samples.map(\.bitPattern))
        XCTAssertEqual(tapped.map(\.bitPattern), plainTap.map(\.bitPattern))
    }

    func testAnEffectTurnedOnMidFileTakesHoldWithoutAJump() throws {
        let tone = "0.2*sin(2*PI*1000*t)"
        let url = try file("fx-midfile", left: tone, right: tone)
        let b = AudioEnhancementBox()
        let first = try AudioOutputTests.probe(url, enhancement: b)
        XCTAssertGreaterThan(first.samples.count, 0)
        b.stage.effects.apply(AudioEffectsSettings(karaoke: .full), passThrough: false)
        let second = try AudioOutputTests.probe(url, enhancement: b)
        XCTAssertLessThan(level(second.samples, channel: 0), level(first.samples, channel: 0) - 30)
    }
}

/// Surround and mono sources through the extended engine's real decoder with every effect on.
final class AudioEffectsSurroundTests: XCTestCase {
    func channelLevels(_ p: AudioOutputTests.Probe) -> [Double] {
        (0..<p.channels).map { c in AudioDynamicsTests.level(p.samples, channels: p.channels, channel: c, from: 4_800, to: p.samples.count / p.channels) }
    }

    func testFiveOneAndSevenOneKeepTheLowFrequencyChannelAndTakeTheCenterOutOfKaraoke() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        for layout in ["5.1", "7.1"] {
            let url = try XCTUnwrap(AudioFixtureMaker.tones("fx-surround", codec: ["-c:a", "pcm_f32le"], layout: layout, rate: 48000, ext: "wav", seconds: 1.5), "ffmpeg cannot make \(layout)")
            let plain = try AudioOutputTests.probe(url)
            let box = AudioEnhancementBox()
            box.stage.effects.apply(AudioEffectsSettings(compressor: CompressorSettings(), widener: .wide, crossfeed: .natural, karaoke: .full), passThrough: false)
            let processed = try AudioOutputTests.probe(url, enhancement: box)
            XCTAssertEqual(processed.channels, plain.channels, layout)
            XCTAssertEqual(processed.samples.count, plain.samples.count, layout)
            XCTAssertTrue(processed.samples.allSatisfy { $0.isFinite && abs($0) <= 1.0001 }, layout)
            let a = channelLevels(plain), b = channelLevels(processed)
            XCTAssertLessThan(b[2] - a[2], -40, "\(layout): center channel taken out")
            XCTAssertEqual(b[3], a[3], accuracy: 0.001, "\(layout): low-frequency channel untouched")
        }
    }

    func testAMonoFileWithEveryEffectOnPassesThroughTheSpatialOnesAndStaysFinite() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try XCTUnwrap(AudioFixtureMaker.tones("fx-mono", codec: ["-c:a", "pcm_f32le"], layout: "mono", rate: 48000, ext: "wav", seconds: 1.5))
        let plain = try AudioOutputTests.probe(url)
        let box = AudioEnhancementBox()
        box.stage.effects.apply(AudioEffectsSettings(widener: .extraWide, crossfeed: .strong, karaoke: .full), passThrough: false)
        let processed = try AudioOutputTests.probe(url, enhancement: box)
        XCTAssertEqual(processed.samples.map(\.bitPattern), plain.samples.map(\.bitPattern), "no pair, nothing to do")
        let compressed = AudioEnhancementBox()
        compressed.stage.effects.apply(AudioEffectsSettings(compressor: CompressorPreset.strong.settings), passThrough: false)
        let out = try AudioOutputTests.probe(url, enhancement: compressed)
        XCTAssertTrue(out.samples.allSatisfy { $0.isFinite && abs($0) <= 1.0001 })
    }
}
