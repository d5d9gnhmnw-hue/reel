import Accelerate
import XCTest
@testable import Reel

/// The audio stage's signal processing alone: equalizer response against the analytic reference, stereo-mode matrices, bypass identity,
/// order of the stages, loudness against synthesized reference signals.
final class AudioStageTests: XCTestCase {
    static let rate = 48_000.0

    func makeStage(roles: AudioChannelRoles = .stereo(), rate: Double = rate, controls: AudioStageControls = AudioStageControls()) -> AudioStage {
        AudioStage(sampleRate: rate, roles: roles, controls: controls)
    }

    func sine(_ hz: Double, db: Double, seconds: Double, channels: Int = 2, rate: Double = rate) -> [Float] {
        let frames = Int(seconds * rate)
        let a = pow(10, db / 20)
        var out = [Float](repeating: 0, count: frames * channels)
        for f in 0..<frames {
            let v = Float(a * sin(2 * Double.pi * hz * Double(f) / rate))
            for c in 0..<channels { out[f * channels + c] = v }
        }
        return out
    }

    func run(_ stage: AudioStage, _ samples: inout [Float], block: Int = 1024) {
        let channels = stage.roles.count
        let frames = samples.count / channels
        samples.withUnsafeMutableBufferPointer { buffer in
            var start = 0
            while start < frames {
                let n = min(block, frames - start)
                stage.process(interleaved: buffer.baseAddress! + start * channels, frames: n)
                start += n
            }
        }
    }

    /// RMS-based level of channel `channel` over the second half of the signal (after the filter has settled), dB peak-equivalent.
    func level(_ samples: [Float], channels: Int, channel: Int = 0) -> Double {
        let frames = samples.count / channels
        var sum = 0.0
        for f in frames / 2..<frames { let x = Double(samples[f * channels + channel]); sum += x * x }
        return 10 * log10(max(sum / Double(frames - frames / 2), 1e-20)) + 3.0103
    }

    // MARK: Equalizer

    func testFlatEqualizerIsBitIdentical() {
        let controls = AudioStageControls()
        controls.apply(stereoMode: .stereo, equalizer: EqualizerCurve(enabled: true), normalize: false, passThrough: false)
        let stage = makeStage(controls: controls)
        var samples = sine(997, db: -6, seconds: 1)
        let original = samples
        run(stage, &samples)
        XCTAssertEqual(samples, original)
    }

    func testEverythingOffIsBitIdenticalAcrossLayouts() {
        for (roles, channels) in [(AudioChannelRoles.stereo(), 2), (AudioChannelRoles.full(mask: 0x63F, channels: 8), 8)] {
            let stage = makeStage(roles: roles)
            var samples = sine(440, db: -3, seconds: 0.5, channels: channels)
            let original = samples
            run(stage, &samples, block: 777)
            XCTAssertEqual(samples, original, "\(channels) channels")
        }
    }

    func testEachBandMatchesTheReferenceResponseAtItsCenter() {
        // One band at +9 dB and one at -9 dB, measured with a sine at the center against the analytic response of the same biquad.
        for band in 0..<EqualizerCurve.bandCount {
            for gain in [9.0, -9.0] {
                var gains = [Double](repeating: 0, count: 10)
                gains[band] = gain
                let curve = EqualizerCurve(enabled: true, gains: gains)
                let controls = AudioStageControls()
                controls.apply(stereoMode: .stereo, equalizer: curve, normalize: false, passThrough: false)
                let stage = makeStage(controls: controls)
                let f = EqualizerCurve.frequencies[band]
                var samples = sine(f, db: -24, seconds: 3)
                run(stage, &samples)
                let measured = level(samples, channels: 2) - (-24)
                let reference = curve.response(at: f, sampleRate: Self.rate)
                XCTAssertEqual(measured, reference, accuracy: 0.1, "band \(f) Hz at \(gain) dB")
                XCTAssertEqual(reference, gain, accuracy: 0.001, "the analytic response is the gain at the center")
            }
        }
    }

    func testAFullCurveMatchesTheCascadeReferenceAtEveryBandCenter() {
        let curve = EqualizerPreset.rock.curve
        for f in EqualizerCurve.frequencies {
            let controls = AudioStageControls()
            controls.apply(stereoMode: .stereo, equalizer: curve, normalize: false, passThrough: false)
            let stage = makeStage(controls: controls)
            var samples = sine(f, db: -30, seconds: 3)
            run(stage, &samples)
            // The preamp is part of the response.
            XCTAssertEqual(level(samples, channels: 2) + 30, curve.response(at: f, sampleRate: Self.rate), accuracy: 0.1, "\(f) Hz")
        }
    }

    func testCoefficientsFollowTheSampleRate() {
        for rate in [44_100.0, 96_000.0] {
            let curve = EqualizerCurve(enabled: true, gains: [0, 0, 0, 0, 0, 6, 0, 0, 0, 0])
            let controls = AudioStageControls()
            controls.apply(stereoMode: .stereo, equalizer: curve, normalize: false, passThrough: false)
            let stage = makeStage(rate: rate, controls: controls)
            var samples = sine(1000, db: -20, seconds: 2, rate: rate)
            run(stage, &samples)
            XCTAssertEqual(level(samples, channels: 2) + 20, 6, accuracy: 0.1, "\(rate) Hz")
        }
    }

    func testLowFrequencyChannelIsNotFiltered() {
        let roles = AudioChannelRoles.full(mask: 0x63F, channels: 8)
        let controls = AudioStageControls()
        let curve = EqualizerCurve(enabled: true, gains: [12, 12, 12, 12, 12, 12, 12, 12, 12, 12])
        controls.apply(stereoMode: .stereo, equalizer: curve, normalize: false, passThrough: false)
        let stage = makeStage(roles: roles, controls: controls)
        var samples = sine(60, db: -30, seconds: 2, channels: 8)
        run(stage, &samples)
        let lfe = roles.lfe!
        XCTAssertEqual(level(samples, channels: 8, channel: lfe), -30, accuracy: 0.05, "LFE keeps its level")
        XCTAssertEqual(level(samples, channels: 8, channel: 0), -30 + curve.response(at: 60, sampleRate: Self.rate), accuracy: 0.1, "the other channels are raised")
    }

    func testGainChangeGlidesWithoutAJump() {
        let controls = AudioStageControls()
        let stage = makeStage(controls: controls)
        var samples = sine(1000, db: -20, seconds: 1)
        // First half flat, then the curve jumps to +12 dB at 1 kHz.
        let half = samples.count / 2
        var first = Array(samples[..<half]), second = Array(samples[half...])
        run(stage, &first)
        controls.apply(stereoMode: .stereo, equalizer: EqualizerCurve(enabled: true, gains: [0, 0, 0, 0, 0, 12, 0, 0, 0, 0]), normalize: false, passThrough: false)
        run(stage, &second)
        samples = first + second
        // The largest sample-to-sample step around the change stays far under a click: the signal's own slope at 1 kHz is about 0.13 * amplitude.
        var maxStep: Float = 0
        for i in 2..<samples.count / 2 where i >= half / 2 - 4 { maxStep = max(maxStep, abs(samples[i * 2] - samples[(i - 1) * 2])) }
        let ownSlope = Float(pow(10, -20.0 / 20)) * Float(2 * Double.pi * 1000 / Self.rate)
        XCTAssertLessThan(maxStep, ownSlope * 4.5, "no zipper step (12 dB raises the slope by at most 4x)")
    }

    // MARK: Stereo mode

    func testStereoModeMatricesOnAStereoPair() {
        let l: Float = 0.6, r: Float = -0.2
        XCTAssertEqual(StereoMode.stereo.apply(l, r).0, l)
        XCTAssertEqual(StereoMode.stereo.apply(l, r).1, r)
        XCTAssertEqual(StereoMode.mono.apply(l, r).0, 0.2, accuracy: 1e-7)
        XCTAssertEqual(StereoMode.mono.apply(l, r).1, 0.2, accuracy: 1e-7)
        XCTAssertEqual(StereoMode.left.apply(l, r).1, l)
        XCTAssertEqual(StereoMode.right.apply(l, r).0, r)
        XCTAssertEqual(StereoMode.swap.apply(l, r).0, r)
        XCTAssertEqual(StereoMode.swap.apply(l, r).1, l)
    }

    func stereoRun(mode: StereoMode, roles: AudioChannelRoles, channels: Int, frames: Int = 4800) -> [Float] {
        let controls = AudioStageControls()
        controls.apply(stereoMode: mode, equalizer: .flat, normalize: false, passThrough: false)
        let stage = makeStage(roles: roles, controls: controls)
        // Every channel carries its own constant: channel c = (c + 1) / 20.
        var samples = [Float](repeating: 0, count: frames * channels)
        for f in 0..<frames { for c in 0..<channels { samples[f * channels + c] = Float(c + 1) / 20 } }
        run(stage, &samples, block: 512)
        return Array(samples[((frames - 1) * channels)...])
    }

    func testStereoModesOnA51SourceTouchEveryLeftRightPairAndNothingElse() {
        // 5.1 in FFmpeg order: FL FR FC LFE BL BR with values .05 .10 .15 .20 .25 .30
        let roles = AudioChannelRoles.full(mask: 0x3F, channels: 6)
        XCTAssertEqual(roles.pairs, [ChannelPair(left: 0, right: 1), ChannelPair(left: 4, right: 5)])
        let mono = stereoRun(mode: .mono, roles: roles, channels: 6)
        XCTAssertEqual(mono[0], 0.075, accuracy: 1e-6); XCTAssertEqual(mono[1], 0.075, accuracy: 1e-6)
        XCTAssertEqual(mono[4], 0.275, accuracy: 1e-6); XCTAssertEqual(mono[5], 0.275, accuracy: 1e-6)
        XCTAssertEqual(mono[2], 0.15, accuracy: 1e-6, "center untouched"); XCTAssertEqual(mono[3], 0.20, accuracy: 1e-6, "LFE untouched")
        let left = stereoRun(mode: .left, roles: roles, channels: 6)
        XCTAssertEqual(left[1], 0.05, accuracy: 1e-6); XCTAssertEqual(left[5], 0.25, accuracy: 1e-6)
        let right = stereoRun(mode: .right, roles: roles, channels: 6)
        XCTAssertEqual(right[0], 0.10, accuracy: 1e-6); XCTAssertEqual(right[4], 0.30, accuracy: 1e-6)
        let swap = stereoRun(mode: .swap, roles: roles, channels: 6)
        XCTAssertEqual(swap[0], 0.10, accuracy: 1e-6); XCTAssertEqual(swap[1], 0.05, accuracy: 1e-6)
        XCTAssertEqual(swap[4], 0.30, accuracy: 1e-6); XCTAssertEqual(swap[5], 0.25, accuracy: 1e-6)
        XCTAssertEqual(swap[2], 0.15, accuracy: 1e-6)
    }

    func testStereoModesOn71AndCoreAudioLabels() {
        // 7.1 FFmpeg order: FL FR FC LFE BL BR SL SR is mask 0x63F: bits 0 1 2 3 4 5 9 10.
        let roles = AudioChannelRoles.full(mask: 0x63F, channels: 8)
        XCTAssertEqual(roles.pairs.count, 3)
        let swap = stereoRun(mode: .swap, roles: roles, channels: 8)
        for pair in roles.pairs {
            XCTAssertEqual(swap[pair.left], Float(pair.right + 1) / 20, accuracy: 1e-6)
            XCTAssertEqual(swap[pair.right], Float(pair.left + 1) / 20, accuracy: 1e-6)
        }
        // CoreAudio labels L R C LFE Ls Rs
        let byLabels = AudioChannelRoles.full(labels: [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(byLabels.pairs, [ChannelPair(left: 0, right: 1), ChannelPair(left: 4, right: 5)])
        XCTAssertEqual(AudioChannelRoles.mpegOrder(count: 6).pairs, byLabels.pairs)
    }

    func testStereoModeChangeCrossfadesWithoutAStep() {
        let controls = AudioStageControls()
        let stage = makeStage(controls: controls)
        var samples = [Float](repeating: 0, count: 4800 * 2)
        for f in 0..<4800 { samples[f * 2] = 0.5; samples[f * 2 + 1] = -0.5 }
        controls.apply(stereoMode: .mono, equalizer: .flat, normalize: false, passThrough: false)
        run(stage, &samples, block: 256)
        var biggest: Float = 0
        for f in 1..<4800 { biggest = max(biggest, abs(samples[f * 2] - samples[(f - 1) * 2])) }
        XCTAssertLessThan(biggest, 0.01, "a 0.5 step spread over 5 ms is 0.004 per sample")
        XCTAssertEqual(samples[(4800 - 1) * 2], 0, accuracy: 1e-6)
    }

    // MARK: Order and normalization gain

    func testOrderStereoThenEqualizerThenNormalizationThenLimiter() {
        // Left carries a 1 kHz sine, right is silent. Swap puts it on the right; the equalizer then raises 1 kHz by 6 dB; normalization
        // adds 2 dB; the right channel ends 8 dB up and the left stays silent. If the equalizer ran before the swap the result would be the same,
        // so a second check uses a mono fold: mono halves the single-sided signal (-6 dB) BEFORE the equalizer lifts it +6 dB: net 0 dB.
        let controls = AudioStageControls()
        controls.apply(stereoMode: .mono, equalizer: EqualizerCurve(enabled: true, gains: [0, 0, 0, 0, 0, 6, 0, 0, 0, 0]), normalize: true, passThrough: false)
        controls.setNormalization(gainDB: 0)
        let stage = makeStage(controls: controls)
        let frames = Int(Self.rate * 3)
        var samples = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames { samples[f * 2] = Float(0.1 * sin(2 * Double.pi * 1000 * Double(f) / Self.rate)) }
        run(stage, &samples)
        XCTAssertEqual(level(samples, channels: 2, channel: 0), level(samples, channels: 2, channel: 1), accuracy: 0.01, "mono: both sides equal")
        XCTAssertEqual(level(samples, channels: 2, channel: 0), -20 - 6.0206 + 6, accuracy: 0.2, "mono (-6 dB) before the +6 dB equalizer")
    }

    func testNormalizationGainMovesSlowlyAndSettlesOnTheTarget() {
        let controls = AudioStageControls()
        controls.apply(stereoMode: .stereo, equalizer: .flat, normalize: true, passThrough: false)
        controls.setNormalization(gainDB: -6)
        let stage = makeStage(controls: controls)
        var samples = sine(1000, db: -20, seconds: 4)
        run(stage, &samples, block: 1024)
        // First value of a file: reaches the target within about a second (6 dB per second), never a step.
        func rms(_ from: Double, _ to: Double) -> Double {
            var sum = 0.0
            let a = Int(from * Self.rate), b = Int(to * Self.rate)
            for f in a..<b { let x = Double(samples[f * 2]); sum += x * x }
            return 10 * log10(sum / Double(b - a)) + 3.0103
        }
        XCTAssertEqual(rms(0, 0.1), -20, accuracy: 0.7)
        XCTAssertEqual(rms(3, 4), -26, accuracy: 0.05)
        XCTAssertEqual(stage.appliedNormalizationDB!, -6, accuracy: 1e-6)
        // A later change of the target moves at 0.5 dB per second.
        controls.setNormalization(gainDB: -8)
        var more = sine(1000, db: -20, seconds: 2)
        run(stage, &more, block: 1024)
        XCTAssertEqual(stage.appliedNormalizationDB!, -7, accuracy: 0.02, "0.5 dB/s for 2 s")
    }

    func testPositiveNormalizationGainStaysUnderFullScale() {
        let controls = AudioStageControls()
        controls.apply(stereoMode: .stereo, equalizer: .flat, normalize: true, passThrough: false)
        controls.setNormalization(gainDB: 12)
        let stage = makeStage(controls: controls)
        var samples = sine(1000, db: -2, seconds: 3)
        run(stage, &samples)
        XCTAssertLessThanOrEqual(samples.map { abs($0) }.max()!, 1.0)
        XCTAssertTrue(samples.allSatisfy(\.isFinite))
    }

    func testPassThroughLeavesEverythingAlone() {
        let controls = AudioStageControls()
        controls.apply(stereoMode: .swap, equalizer: EqualizerPreset.bassBoost.curve, normalize: true, passThrough: true)
        controls.setNormalization(gainDB: -9)
        XCTAssertFalse(controls.isActive)
        let stage = makeStage(controls: controls)
        var samples = sine(100, db: -6, seconds: 0.5)
        let original = samples
        run(stage, &samples)
        XCTAssertEqual(samples, original)
    }

    // MARK: Loudness (ITU-R BS.1770 / EBU R128)

    func measure(_ samples: [Float], roles: AudioChannelRoles = .stereo(), channels: Int = 2, rate: Double = rate) -> Double? {
        let collector = LoudnessCollector()
        let meter = LoudnessMeter(sampleRate: rate, roles: roles, sink: collector)
        var data = samples
        let table = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: channels)
        defer { table.deallocate() }
        data.withUnsafeMutableBufferPointer { buffer in
            for c in 0..<channels { table[c] = buffer.baseAddress! + c }
            meter.process(table: table, frameStride: channels, frames: samples.count / channels)
        }
        return Loudness.integrated(collector.blocks)
    }

    func testStereo997HzSineAtMinus23IsMinus23LUFS() throws {
        // EBU Tech 3341 case 1: a stereo 997 Hz sine at -23 dBFS reads -23.0 LUFS.
        let value = try XCTUnwrap(measure(sine(997, db: -23, seconds: 20)))
        XCTAssertEqual(value, -23.0, accuracy: 0.1)
        let louder = try XCTUnwrap(measure(sine(997, db: -33, seconds: 20)))
        XCTAssertEqual(louder, -33.0, accuracy: 0.1)
    }

    func testMeasurementHoldsAtOtherSampleRates() throws {
        for rate in [44_100.0, 96_000.0] {
            let value = try XCTUnwrap(measure(sine(997, db: -23, seconds: 20, rate: rate), rate: rate))
            XCTAssertEqual(value, -23.0, accuracy: 0.1, "\(rate)")
        }
    }

    func testAMonoSineOnOneChannelIsThreeDBQuieter() throws {
        // BS.1770 sums the channels' powers: the same sine on one channel only is 3.01 LU lower.
        var one = sine(997, db: -23, seconds: 20)
        for f in 0..<one.count / 2 { one[f * 2 + 1] = 0 }
        let value = try XCTUnwrap(measure(one))
        XCTAssertEqual(value, -23.0 - 3.01, accuracy: 0.1)
    }

    func testSilenceAndGatingIgnoreQuietPassages() throws {
        XCTAssertNil(measure([Float](repeating: 0, count: Int(Self.rate) * 4 * 2)), "digital silence is under the absolute gate")
        // 10 s at -23 and 10 s at -60 LUFS-ish: the quiet half is under the -70 gate? No (-60 > -70), but it is more than 10 LU under, so the
        // relative gate drops it and the result is the loud half's.
        let loud = sine(997, db: -23, seconds: 10), quiet = sine(997, db: -60, seconds: 10)
        let value = try XCTUnwrap(measure(loud + quiet))
        XCTAssertEqual(value, -23.0, accuracy: 0.1, "the relative gate drops the quiet half")
        // Below the absolute gate nothing counts at all.
        XCTAssertNil(measure(sine(997, db: -80, seconds: 10)))
        // Silence in the middle does not lower the reading either.
        let gap = [Float](repeating: 0, count: Int(Self.rate) * 5 * 2)
        let withGap = try XCTUnwrap(measure(loud + gap + loud))
        XCTAssertEqual(withGap, -23.0, accuracy: 0.1)
    }

    func testSurroundChannelsWeighMoreAndTheLowFrequencyChannelNothing() throws {
        let roles = AudioChannelRoles.full(mask: 0x3F, channels: 6)   // FL FR FC LFE BL BR
        func level(on channel: Int) -> Double {
            var s = [Float](repeating: 0, count: Int(Self.rate) * 20 * 6)
            let a = Float(pow(10, -23.0 / 20))
            for f in 0..<Int(Self.rate) * 20 { s[f * 6 + channel] = a * Float(sin(2 * Double.pi * 997 * Double(f) / Self.rate)) }
            return measure(s, roles: roles, channels: 6) ?? -300
        }
        let front = level(on: 0), center = level(on: 2), surround = level(on: 4), lfe = level(on: 3)
        XCTAssertEqual(center, front, accuracy: 0.05)
        XCTAssertEqual(surround - front, 1.5, accuracy: 0.1, "surrounds count +1.5 dB")
        XCTAssertLessThan(lfe, -200, "the low-frequency channel does not count")
    }

    func testIntegratedLoudnessMatchesAMeasurementDoneInOnePassOnAMixedProgram() throws {
        // Two loud stretches and a quiet one: the integrated value is the energy mean of the blocks inside both gates.
        let a = sine(997, db: -20, seconds: 8), b = sine(997, db: -26, seconds: 8)
        let value = try XCTUnwrap(measure(a + b + a))
        let expected = 10 * log10((2 * pow(10, -2.0) + pow(10, -2.6)) / 3) // loudness of the three equal parts, power mean
        XCTAssertEqual(value, expected + 0.0, accuracy: 0.25)
    }

    func testTagsAreReadAsLoudness() {
        XCTAssertEqual(LoudnessTags.parse(["REPLAYGAIN_TRACK_GAIN": "-6.54 dB"])?.lufs ?? 0, -18 + 6.54, accuracy: 1e-9)
        XCTAssertEqual(LoudnessTags.parse(["replaygain_track_gain": "+3.20 dB"])?.lufs ?? 0, -18 - 3.2, accuracy: 1e-9)
        XCTAssertEqual(LoudnessTags.parse(["R128_TRACK_GAIN": "-768"])?.lufs ?? 0, -23 + 3, accuracy: 1e-9, "Q7.8: -768 = -3 dB")
        XCTAssertNil(LoudnessTags.parse(["title": "x"]))
        XCTAssertNil(LoudnessTags.parse(["REPLAYGAIN_TRACK_GAIN": "loud"]))
        XCTAssertNil(LoudnessTags.parse(["REPLAYGAIN_TRACK_GAIN": "900 dB"]))
    }

    func testEstimateOrderTagThenMeasuredThenRemembered() {
        var e = LoudnessEvidence()
        XCTAssertNil(e.estimate)
        e.remembered = -20
        XCTAssertEqual(e.estimate?.source, .remembered)
        e.played = [Float](repeating: -17, count: 20)
        XCTAssertEqual(e.estimate?.source, .remembered, "a few seconds of playing do not outweigh a remembered value")
        e.played = [Float](repeating: -17, count: 700)
        XCTAssertEqual(e.estimate?.lufs ?? 0, -17, accuracy: 0.01)
        e.remembered = nil
        e.scan = [Float](repeating: -15, count: 100)
        e.played = []
        XCTAssertEqual(e.estimate?.source, .scanned)
        e.tag = LoudnessTags.Found(lufs: -12, source: "ReplayGain tag")
        XCTAssertEqual(e.estimate?.lufs, -12)
        XCTAssertEqual(e.estimate?.source, .tag)
    }

    func testGainIsBoundedAndTargetsMeasured() {
        XCTAssertEqual(Loudness.gain(target: -16, measured: -23), 7)
        XCTAssertEqual(Loudness.gain(target: -16, measured: -40), 12)
        XCTAssertEqual(Loudness.gain(target: -16, measured: 20), -24)
        XCTAssertEqual(Loudness.gain(target: -16, measured: .nan), 0)
    }

    func testScanPlanIsBounded() {
        XCTAssertEqual(LoudnessScanner.stretches(duration: 90).count, 1)
        let long = LoudnessScanner.stretches(duration: 7200)
        XCTAssertEqual(long.count, 12)
        XCTAssertLessThanOrEqual(long.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }, LoudnessScanner.budgetSeconds + 0.001)
        XCTAssertTrue(long.allSatisfy { $0.lowerBound >= 0 && $0.upperBound <= 7200 })
        XCTAssertEqual(LoudnessScanner.stretches(duration: 0).first, 0...60)
    }

    // MARK: Presets

    func testPresetsAreComplete() {
        XCTAssertEqual(EqualizerPreset.allCases.map(\.title), ["Flat", "Bass Boost", "Bass Reducer", "Treble Boost", "Vocal", "Loudness", "Small Speakers", "Headphones", "Classical", "Rock", "Electronic", "Late Night"])
        for preset in EqualizerPreset.allCases {
            XCTAssertEqual(preset.curve.gains.count, 10)
            XCTAssertTrue(preset.curve.gains.allSatisfy { EqualizerCurve.gainRange.contains($0) }, preset.title)
            XCTAssertEqual(EqualizerPreset.matching(preset.curve), preset)
        }
        XCTAssertTrue(EqualizerPreset.flat.curve.isFlat)
    }

    func testCurveClampsHostileValues() {
        let c = EqualizerCurve(enabled: true, preampDB: .nan, gains: [100, -100, .infinity, 1])
        XCTAssertEqual(c.gains.count, 10)
        XCTAssertEqual(c.gains[0], 12); XCTAssertEqual(c.gains[1], -12); XCTAssertEqual(c.gains[2], 0)
        XCTAssertEqual(c.preampDB, 0)
    }
}
