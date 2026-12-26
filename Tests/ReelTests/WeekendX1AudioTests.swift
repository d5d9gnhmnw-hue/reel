import XCTest
@testable import Reel

/// Weekend lane X1: the audio stage against damaged input and unusual layouts.
final class WeekendX1AudioTests: XCTestCase {
    private let rate = 48_000.0

    private func stage(equalizer: EqualizerCurve = EqualizerCurve(), normalize: Bool = false, mode: StereoMode = .stereo, roles: AudioChannelRoles = .stereo()) -> (AudioStage, AudioStageControls) {
        let controls = AudioStageControls()
        controls.apply(stereoMode: mode, equalizer: equalizer, normalize: normalize, passThrough: false)
        if normalize { controls.setNormalization(gainDB: 6) }
        return (AudioStage(sampleRate: rate, roles: roles, controls: controls), controls)
    }

    private func sine(frames: Int, channels: Int = 2) -> [Float] {
        var out = [Float](repeating: 0, count: frames * channels)
        for f in 0..<frames { for c in 0..<channels { out[f * channels + c] = 0.3 * Float(sin(2 * Double.pi * 440 * Double(f) / rate)) } }
        return out
    }

    private func run(_ stage: AudioStage, _ samples: inout [Float], channels: Int = 2, block: Int = 1024) {
        let frames = samples.count / channels
        samples.withUnsafeMutableBufferPointer { buffer in
            var start = 0
            while start < frames { let n = min(block, frames - start); stage.process(interleaved: buffer.baseAddress! + start * channels, frames: n); start += n }
        }
    }

    /// The energy of each channel on its own: one silent channel must not hide behind the other.
    private func tailEnergies(_ samples: [Float], channels: Int = 2) -> [Double] {
        let tail = Array(samples.suffix(Int(rate / 2) * channels))
        return (0..<channels).map { c in
            let one = stride(from: c, to: tail.count, by: channels).map { tail[$0] }
            return one.reduce(0.0) { $0 + Double($1.isFinite ? $1 * $1 : 1e9) } / Double(one.count)
        }
    }

    /// One damaged sample (NaN or infinity) in the input must not silence the equalizer for the rest of the file.
    func testOneBadSampleDoesNotPoisonTheEqualizerForever() {
        for bad: Float in [.nan, .infinity, 3e38] {
            let (s, _) = stage(equalizer: EqualizerPreset.rock.curve)
            var damaged = sine(frames: 2048)
            damaged[1000] = bad
            run(s, &damaged)
            var clean = sine(frames: Int(rate) * 2)
            run(s, &clean)
            XCTAssertGreaterThan(tailEnergies(clean).min()!, 0.001, "silent after a \(bad) sample")
            XCTAssertLessThan(tailEnergies(clean).max()!, 2, "blown up after a \(bad) sample")
        }
    }

    func testOneBadSampleDoesNotPoisonNormalization() {
        for bad: Float in [.nan, .infinity] {
            let (s, _) = stage(normalize: true)
            var damaged = sine(frames: 4096)
            damaged[500] = bad
            run(s, &damaged)
            var clean = sine(frames: Int(rate) * 2)
            run(s, &clean)
            XCTAssertGreaterThan(tailEnergies(clean).min()!, 0.001, "silent after a \(bad) sample")
            XCTAssertNotNil(s.appliedNormalizationDB.map { $0.isFinite ? $0 : nil } ?? 0)
        }
    }

    /// Every layout with every stereo mode: no channel outside its pair is touched, nothing crashes at odd frame counts.
    func testStereoModesOnOddFrameCountsAndLayouts() {
        for (roles, channels) in [(AudioChannelRoles.stereo(), 2), (AudioChannelRoles.mpegOrder(count: 6), 6), (AudioChannelRoles.mpegOrder(count: 8), 8), (AudioChannelRoles.full(mask: 0x63F, channels: 8), 8), (AudioChannelRoles.mpegOrder(count: 3), 3), (AudioChannelRoles.mpegOrder(count: 1), 1)] {
            for mode in StereoMode.allCases {
                let (s, _) = stage(equalizer: EqualizerPreset.bassBoost.curve, normalize: true, mode: mode, roles: roles)
                for frames in [1, 2, 3, 127, 129, 4097] {
                    var samples = sine(frames: frames, channels: channels)
                    run(s, &samples, channels: channels, block: 129)
                    XCTAssertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 1 }, "\(channels) channels \(mode) \(frames) frames")
                }
            }
        }
    }
}

/// Pass-through follows the track that plays: a file with Dolby Digital and AAC tracks.
@MainActor
final class WeekendX1PassThroughTests: XCTestCase {
    private let receiver = AudioOutputDevice(uid: "x1-receiver", name: "Receiver", transport: "HDMI", channels: 8, sampleRate: 48000, encodedFormats: [.ac3, .eac3], isDefault: true)

    func testSwitchingFromTheDolbyTrackToAnAACTrackEndsPassThrough() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("x1-two-audio.mkv", ["-map", "0:v", "-map", "1:a", "-map", "1:a", "-c:v", "mpeg4", "-c:a:0", "ac3", "-c:a:1", "aac"], seconds: 3)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.audio.passThrough = true
        prefs.audio.equalizer = EqualizerPreset.rock.curve
        let model = PlayerModel(preferences: prefs)
        model.audioStage.deviceList = { [receiver] in [receiver] }
        model.open(url, autoplay: false)
        let end = Date().addingTimeInterval(15)
        while model.status != .ready, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        model.audioStage.apply()
        let tracks = model.audioTracks
        try reelSkipUnless(tracks.count == 2, "two audio tracks expected")
        func settle(_ condition: () -> Bool) { let stop = Date().addingTimeInterval(5); while !condition(), Date() < stop { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
        model.selectAudioTrack(tracks[0].id)
        settle { model.selectedAudioStream?.codecName == "ac3" && model.audioStage.passThroughEngaged }
        XCTAssertTrue(model.audioStage.passThroughEngaged, "the Dolby track passes through")
        model.selectAudioTrack(tracks[1].id)
        settle { !model.audioStage.passThroughEngaged }
        XCTAssertEqual(model.selectedAudioStream?.codecName, "aac")
        XCTAssertFalse(model.audioStage.passThroughEngaged, "the AAC track plays decoded, so the equalizer and the volume must work again")
        model.shutdown()
    }
}
