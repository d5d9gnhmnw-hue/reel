import AVFoundation
import XCTest
@testable import Reel

/// Volume above 100 % (0.1.25): up to 200 %, the extra gain in the same stage as Night Mode with the limiter after it.
final class VolumeBoostDSPTests: XCTestCase {
    private func gain(boost: Double, db: Double = -40) -> Double {
        let d = AudioDynamics(sampleRate: 48_000, roles: .stereo())
        d.volumeBoost = boost
        var samples = AudioDynamicsTests.sine(db: db, seconds: 1)
        let plain = samples
        AudioDynamicsTests.run(d, &samples)
        let frames = samples.count / 2
        return AudioDynamicsTests.level(samples, channels: 2, channel: 0, from: frames - 12_000, to: frames) - AudioDynamicsTests.level(plain, channels: 2, channel: 0, from: frames - 12_000, to: frames)
    }

    func testTheBoostIsExactlyTheLinearGainInDecibels() {
        for boost in [1.25, 1.5, 2.0] { XCTAssertEqual(gain(boost: boost), 20 * log10(boost), accuracy: 0.01, "boost \(boost)") }
    }

    func testNoBoostAndNoSwitchesLeavesEverySampleAlone() {
        let d = AudioDynamics(sampleRate: 48_000, roles: .stereo())
        var samples = AudioDynamicsTests.sine(db: -2, seconds: 0.5)
        let plain = samples
        AudioDynamicsTests.run(d, &samples)
        XCTAssertEqual(samples.map(\.bitPattern), plain.map(\.bitPattern))
        XCTAssertFalse(d.isProcessing)
    }

    func testNothingLeavesAboveFullScaleAtTwiceTheLevel() {
        for db in [0.0, -1.0, -3.0, -6.0] {
            let d = AudioDynamics(sampleRate: 48_000, roles: .stereo())
            d.volumeBoost = 2
            var samples = AudioDynamicsTests.sine(db: db, seconds: 0.5)
            AudioDynamicsTests.run(d, &samples)
            XCTAssertLessThanOrEqual(samples.map { abs($0) }.max() ?? 0, 1.0, "\(db) dB at 200 %")
            XCTAssertFalse(samples.contains(where: { !$0.isFinite }))
        }
        // Everything below the limiter's knee comes out as exactly twice the input.
        let d = AudioDynamics(sampleRate: 48_000, roles: .stereo())
        d.volumeBoost = 2
        var samples = AudioDynamicsTests.sine(db: -12, seconds: 0.5)
        let plain = samples
        AudioDynamicsTests.run(d, &samples)
        for f in stride(from: 600, to: samples.count / 2, by: 7) { XCTAssertEqual(samples[f * 2], plain[f * 2] * 2, accuracy: 1e-5) }
    }

    func testTheBoostRampsInAndOutWithoutAJump() {
        let d = AudioDynamics(sampleRate: 48_000, roles: .stereo())
        var samples = [Float](repeating: 0.2, count: 48_000 * 2)
        d.volumeBoost = 2
        d.process(interleaved: &samples, frames: 2400)
        var step = 0.0
        for f in 1..<2400 { step = max(step, Double(abs(samples[f * 2] - samples[(f - 1) * 2]))) }
        XCTAssertEqual(Double(samples[2399 * 2]), 0.4, accuracy: 1e-6, "full boost after 50 ms")
        XCTAssertLessThan(step, 0.4 / 100, "no sample-to-sample jump of more than 1 % of the change: the ramp is smooth")
        let ramp = (0..<2400).first { abs(Double(samples[$0 * 2]) - 0.4) < 1e-6 } ?? 99_999
        XCTAssertLessThanOrEqual(Double(ramp) / 48_000 * 1000, 6, "the ramp takes about 5 ms")
        d.volumeBoost = 1
        var more = [Float](repeating: 0.2, count: 4800 * 2)
        d.process(interleaved: &more, frames: 4800)
        XCTAssertEqual(more[4799 * 2], 0.2, accuracy: 1e-6, "back to the original level")
        XCTAssertFalse(d.isProcessing, "and back to touching nothing")
    }

    func testTheBoostComesAfterNightModeAndTheLimiterStillHoldsTheCeiling() {
        let d = AudioDynamics(sampleRate: 48_000, roles: .stereo())
        d.nightMode = true
        d.volumeBoost = 2
        var samples = AudioDynamicsTests.sine(db: -40, seconds: 3)
        AudioDynamicsTests.run(d, &samples)
        let frames = samples.count / 2
        let level = AudioDynamicsTests.level(samples, channels: 2, channel: 0, from: frames - 24_000, to: frames)
        XCTAssertEqual(level, -40 + 6 + 6.02, accuracy: 0.5, "make-up gain plus the boost")
        XCTAssertEqual(d.totalGainDB, 12.02, accuracy: 0.1)
    }

    func testTheBoxClampsAndKnowsWhenItIsActive() {
        let box = AudioEnhancementBox()
        XCTAssertFalse(box.isActive)
        box.volumeBoost = 1.5
        XCTAssertTrue(box.isActive)
        XCTAssertFalse(box.enhancementsOn, "the volume boost is not one of the two switches")
        box.volumeBoost = 99
        XCTAssertEqual(box.volumeBoost, 2)
        box.volumeBoost = -4
        XCTAssertEqual(box.volumeBoost, 1)
        box.volumeBoost = .nan
        XCTAssertEqual(box.volumeBoost, 1)
        XCTAssertFalse(box.isActive)
    }

    func testTheStatisticsText() {
        var readout = AudioEnhancementBox.Readout()
        XCTAssertNil(AudioEnhancementText.volumeBoost(requested: 1, readout: readout))
        XCTAssertNil(AudioEnhancementText.volumeBoost(requested: 0.4, readout: readout))
        XCTAssertEqual(AudioEnhancementText.volumeBoost(requested: 1.5, readout: readout), "volume 150% · waiting for audio")
        XCTAssertEqual(AudioEnhancementText.volumeBoost(requested: 1.5, readout: readout, paused: true), "volume 150% · the gain shows while playing")
        readout.boostDB = 3.52
        XCTAssertEqual(AudioEnhancementText.volumeBoost(requested: 1.5, readout: readout), "+3.5 dB (volume 150%)")
    }

    func testTheBoostThroughTheDecoderIsTwiceTheOriginalAndNeverClips() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let quiet = try Fixtures.make("vb-quiet.wav", ["-map", "1:a", "-c:a", "pcm_f32le", "-af", "volume=0.5"])
        let loud = try Fixtures.make("vb-loud.wav", ["-map", "1:a", "-c:a", "pcm_f32le", "-af", "volume=7.5"])   // sine at 0.94 of full scale
        for url in [quiet, loud] {
            let plain = try AudioOutputTests.probe(url)
            let box = AudioEnhancementBox()
            box.volumeBoost = 2
            let boosted = try AudioOutputTests.probe(url, enhancement: box)
            XCTAssertEqual(boosted.samples.count, plain.samples.count)
            XCTAssertLessThanOrEqual(boosted.peak, 1.0, url.lastPathComponent)
            if url == quiet {
                let at = plain.samples.count / 2
                XCTAssertEqual(boosted.samples[at + 1], plain.samples[at + 1] * 2, accuracy: 1e-5)
                XCTAssertEqual(box.readout.boostDB ?? 99, 6.02, accuracy: 0.05)
            }
        }
    }
}

// MARK: - The model: range, keys, remembered value

@MainActor
final class VolumeBoostModelTests: XCTestCase {
    private func model() -> (PlayerModel, Preferences) {
        let prefs = Preferences(defaults: MemoryDefaults())
        return (PlayerModel(preferences: prefs), prefs)
    }

    func testTheKeysAndTheSliderReachTwoHundredPercentAndStopThere() {
        let (m, prefs) = model()
        XCTAssertEqual(m.volume, 1)
        m.adjustVolume(by: 0.05)
        XCTAssertEqual(m.volume, 1.05, accuracy: 1e-9)
        XCTAssertEqual(m.hud?.text, "105%")
        for _ in 0..<40 { m.adjustVolume(by: 0.05) }
        XCTAssertEqual(m.volume, 2)
        XCTAssertEqual(m.hud?.text, "200%")
        XCTAssertEqual(prefs.volume, 2, "remembered")
        m.volume = 5
        XCTAssertEqual(m.volume, 2)
        m.volume = -1
        XCTAssertEqual(m.volume, 0)
        m.volume = 1.5
        XCTAssertEqual(PlayerModel.volumeText(m.volume), "150%")
        for _ in 0..<60 { m.adjustVolume(by: -0.05) }
        XCTAssertEqual(m.volume, 0)
    }

    func testTheRememberedVolumeClampsSanely() {
        for (stored, expected) in [(1.5, 1.5), (2.0, 2.0), (1e9, 2.0), (-3.0, 0.0), (Double.nan, 1.0), (Double.infinity, 1.0)] {
            let defaults = MemoryDefaults()
            defaults.set(stored, forKey: "volume")
            XCTAssertEqual(Preferences(defaults: defaults).volume, expected, "stored \(stored)")
        }
        let defaults = MemoryDefaults()
        defaults.set("loud", forKey: "volume")
        XCTAssertEqual(Preferences(defaults: defaults).volume, 1)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.volume = 1.75
        XCTAssertEqual(PlayerModel(preferences: prefs).volume, 1.75)
    }

    func testMuteShowsTheBoostedLevelWhenUnmuting() {
        let (m, _) = model()
        m.volume = 1.5
        m.toggleMute()
        XCTAssertEqual(m.hud?.text, "Muted")
        m.toggleMute()
        XCTAssertEqual(m.hud?.text, "150%")
    }
}

// MARK: - The engines

@MainActor
final class VolumeBoostEngineTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func quietAudio() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("vb-quiet.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume=0.05"], seconds: 6)   // 440 Hz at -26 dB
    }

    /// At 100 % and below the engines behave exactly as before: the player's own volume, no processing stage, no tap.
    func testAtOrBelowFullVolumeNothingIsInstalled() throws {
        let native = NativeEngine(url: try quietAudio(), info: nil)
        native.load()
        for v: Float in [0, 0.3, 1] {
            native.volume = v
            XCTAssertEqual(native.volume, v)
            XCTAssertEqual(native.player.volume, v, "the player's own volume is the viewer's volume")
            XCTAssertFalse(native.hasEnhancementTap, "volume \(v)")
            XCTAssertEqual(native.enhancementBox.volumeBoost, 1)
        }
        native.shutdown()

        let hybrid = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        hybrid.load()
        for v: Float in [0, 0.3, 1] {
            hybrid.volume = v
            XCTAssertEqual(hybrid.audioRenderer.volume, v)
            XCTAssertEqual(hybrid.enhancementBox.volumeBoost, 1)
            XCTAssertFalse(hybrid.enhancementBox.isActive)
        }
        hybrid.shutdown()
    }

    func testNativeTapIsInstalledOnlyWhileTheVolumeIsAboveFullAndReportsTheGain() throws {
        let engine = NativeEngine(url: try quietAudio(), info: try Demuxer(url: quietAudio()).info)
        engine.load()
        engine.play()
        spin(3) { engine.currentTime > 0.5 }
        XCTAssertFalse(engine.hasEnhancementTap)
        engine.volume = 1.5
        spin(5) { engine.hasEnhancementTap }
        XCTAssertTrue(engine.hasEnhancementTap, "installed once the volume passes 100 %")
        XCTAssertEqual(engine.player.volume, 1, "the player stays at full; the tap adds the rest")
        spin(5) { engine.audioEnhancementReadout.boostDB != nil }
        XCTAssertEqual(engine.audioEnhancementReadout.boostDB ?? 99, 3.52, accuracy: 0.1)
        XCTAssertEqual(engine.statistics().audioVolumeBoost, "+3.5 dB (volume 150%)")
        XCTAssertTrue(engine.audioEnhancementReport.contains("volume boost: +3.5 dB (volume 150%)"), engine.audioEnhancementReport)
        engine.volume = 2
        XCTAssertEqual(engine.volume, 2)
        engine.volume = 1
        XCTAssertTrue(engine.hasEnhancementTap, "it stays while the film plays: taking it off is heard")
        XCTAssertEqual(engine.statistics().audioVolumeBoost, nil)
        // With Night Mode on, the tap stays when the volume comes back down.
        engine.setAudioEnhancement(night: true, dialogue: false)
        engine.volume = 1.4
        engine.volume = 1
        spin(5) { engine.hasEnhancementTap }
        XCTAssertTrue(engine.hasEnhancementTap)
        engine.shutdown()
    }

    func testNativeBoostRaisesTheRealPlayerSamples() async throws {
        // The very same tap on the system's decoded samples through an AVAssetReader (headless), at 150 % and 200 %.
        let url = try quietAudio()
        func level(boost: Double?) async throws -> Double {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let track = try XCTUnwrap(tracks.first)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                                                                            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 2])
            if let boost {
                let box = AudioEnhancementBox()
                box.volumeBoost = boost
                output.audioMix = await AudioDynamicsTap.makeMix(for: asset, box: box)
            }
            let samples = try await ReaderSupport.floatSamples(from: output, reader: reader)
            let frames = samples.count / 2
            return AudioDynamicsTests.level(samples, channels: 2, channel: 0, from: frames - 48_000, to: frames)
        }
        let plain = try await level(boost: nil)
        for boost in [1.5, 2.0] {
            let boosted = try await level(boost: boost)
            XCTAssertEqual(boosted - plain, 20 * log10(boost), accuracy: 0.15, "boost \(boost) through the tap")
        }
    }

    func testHybridBoostAppliesLimitsTheRendererAndTheDolbyStreamChangesDecoders() throws {
        let hybrid = try HybridEngine(url: fixture("dolby-ac3-51.mkv"), options: EngineOptions())
        hybrid.load()
        spin(5) { hybrid.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(hybrid.audioDecoder is DolbyPassthroughDecoder, "the system decoder at 100 %")
        hybrid.play()
        spin(3) { hybrid.currentTime > 0.4 }
        hybrid.volume = 1.5
        XCTAssertEqual(hybrid.audioRenderer.volume, 1, "the renderer is at full; the samples carry the rest")
        XCTAssertEqual(hybrid.volume, 1.5)
        spin(5) { hybrid.audioDecoder is AudioDecoder && hybrid.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(hybrid.audioDecoder is AudioDecoder, "decoded to PCM so the gain can be applied")
        XCTAssertTrue(hybrid.audioPathReport.contains("the volume is above 100%"), hybrid.audioPathReport)
        spin(4) { hybrid.audioEnhancementReadout.boostDB != nil }
        XCTAssertEqual(hybrid.audioEnhancementReadout.boostDB ?? 99, 3.52, accuracy: 0.1)
        XCTAssertEqual(hybrid.statistics().audioVolumeBoost, "+3.5 dB (volume 150%)")
        XCTAssertTrue(hybrid.audioOutputReport.contains("volume boost: +3.5 dB (volume 150%)"), hybrid.audioOutputReport)
        hybrid.volume = 0.8
        XCTAssertEqual(hybrid.audioRenderer.volume, 0.8, accuracy: 1e-6)
        spin(4) { hybrid.audioDecoder is DolbyPassthroughDecoder && hybrid.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(hybrid.audioDecoder is DolbyPassthroughDecoder, "and back to the system decoder below 100 %")
        XCTAssertNil(hybrid.statistics().audioVolumeBoost)
        hybrid.shutdown()
    }

    func testHybridBoostMovesNeitherThePlayheadNorTheSound() throws {
        let hybrid = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        hybrid.load()
        spin(5) { hybrid.diagnostics.audioBuffers > 0 }
        hybrid.play()
        spin(3) { hybrid.currentTime > 0.8 }
        hybrid.volume = 1.8
        let before = hybrid.currentTime
        // Measured against the wall clock with a bounded wait, not a fixed 0.8 s: on a crowded machine the restart can take longer, and what
        // matters is that the playhead is not moved by it (no jump back or forward) and keeps going.
        let started = Date()
        spin(6) { hybrid.currentTime - before >= 0.8 }
        let after = hybrid.currentTime
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(after - before, 0.8, "the playhead keeps going through the restart the boost causes")
        XCTAssertLessThanOrEqual(after - before, elapsed + 0.3, "and is not moved forward by it")
        XCTAssertTrue(hybrid.isPlaying)
        let first = try XCTUnwrap(hybrid.firstAudioTimestamp)
        XCTAssertLessThan(abs(first - before), 0.5, "sound restarted near the playhead")
        hybrid.shutdown()
    }
}
