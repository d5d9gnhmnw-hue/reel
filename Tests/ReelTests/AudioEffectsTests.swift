import XCTest
@testable import Reel

/// The audio effects (Compressor, Stereo Widener, Headphone Crossfeed, Karaoke) measured on generated signals: levels, channel correlation,
/// center attenuation. Nothing here is judged by ear. Layout and bypass rules, parameter hygiene and the audio-thread rules come first.
final class AudioEffectsTests: XCTestCase {
    typealias R = AudioEffectsReport
    static let rate = 48_000.0

    func fx(compressor: CompressorSettings = CompressorSettings(), widener: StereoWidth = .off, crossfeed: CrossfeedLevel = .off, karaoke: KaraokeAmount = .off) -> AudioEffectsSettings {
        AudioEffectsSettings(compressor: compressor, widener: widener, crossfeed: crossfeed, karaoke: karaoke)
    }

    func f(_ x: [Double]) -> [Float] { x.map(Float.init) }

    /// Interleaved processing of arbitrary channels through a real AudioStage.
    func run(_ samples: inout [Float], channels: Int, roles: AudioChannelRoles, settings: AudioEffectsSettings, block: Int = 1024, rate: Double = rate) {
        let controls = AudioStageControls()
        controls.effects.apply(settings, passThrough: false)
        let stage = AudioStage(sampleRate: rate, roles: roles, controls: controls)
        let frames = samples.count / channels
        samples.withUnsafeMutableBufferPointer { b in
            var at = 0
            while at < frames { let n = min(block, frames - at); stage.process(interleaved: b.baseAddress! + at * channels, frames: n); at += n }
        }
    }

    // MARK: Defaults and parameters

    func testEverythingIsOffByDefaultAndTheSettingsRoundTrip() throws {
        XCTAssertFalse(AudioEffectsSettings().anyOn)
        XCTAssertFalse(AudioEffectsControls().isActive)
        let custom = fx(compressor: CompressorPreset.strong.settings, widener: .wide, crossfeed: .light, karaoke: .soft)
        let back = try JSONDecoder().decode(AudioEffectsSettings.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(back, custom)
        // Garbage in a hand-edited file decodes to defaults instead of failing.
        let junk = try JSONDecoder().decode(AudioEffectsSettings.self, from: Data(#"{"widener":"sideways","karaoke":7,"compressor":{"ratio":"x"}}"#.utf8))
        XCTAssertEqual(junk, AudioEffectsSettings())
    }

    func testExtremeAndNotANumberParametersAreClamped() {
        let c = CompressorSettings(enabled: true, thresholdDB: .nan, ratio: .infinity, attackMS: -5, releaseMS: 1e12, makeupDB: -.infinity)
        XCTAssertEqual(c.thresholdDB, -20)
        XCTAssertEqual(c.ratio, 20)
        XCTAssertEqual(c.attackMS, 0.1)
        XCTAssertEqual(c.releaseMS, 2000)
        XCTAssertEqual(c.makeupDB, 0)
        var raw = CompressorSettings(); raw.ratio = .nan; raw.thresholdDB = 1e9
        let state = AudioEffectsControls.state(for: AudioEffectsSettings(compressor: raw.switched(true)), passThrough: false)
        XCTAssertEqual(state.ratio, 3); XCTAssertEqual(state.threshold, 0)
        let controls = AudioEffectsControls()
        XCTAssertTrue(controls.apply(AudioEffectsSettings(compressor: raw.switched(true)), passThrough: false))
        XCTAssertFalse(controls.apply(AudioEffectsSettings(compressor: raw.switched(true)), passThrough: false), "the same values twice is not a change (NaN must not compare unequal forever)")
    }

    func testPresetsAreMatchedByTheirValues() {
        for p in CompressorPreset.allCases { XCTAssertEqual(CompressorPreset.matching(p.settings), p); XCTAssertEqual(p.settings, p.settings.sanitized) }
        var custom = CompressorPreset.gentle.settings; custom.ratio = 2.5
        XCTAssertNil(CompressorPreset.matching(custom))
    }

    // MARK: Bypass

    func testOffIsBitIdenticalOnEveryLayoutAndTheStageReportsBypassed() {
        for (roles, ch) in [(AudioChannelRoles.stereo(1), 1), (.stereo(), 2), (.full(mask: 0x3F, channels: 6), 6), (.full(mask: 0x63F, channels: 8), 8)] {
            var x = R.signalForTests(channels: ch, frames: 4800)
            let original = x
            let controls = AudioStageControls()
            let stage = AudioStage(sampleRate: Self.rate, roles: roles, controls: controls)
            x.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 4800) }
            XCTAssertEqual(x.map(\.bitPattern), original.map(\.bitPattern), "\(ch) channels")
            XCTAssertTrue(stage.isBypassed)
        }
    }

    func testAnEffectSwitchedOffFadesOutAndThenTheBufferIsUntouched() {
        let controls = AudioStageControls()
        let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: controls)
        controls.effects.apply(fx(widener: .extraWide, karaoke: .full), passThrough: false)
        var x = R.signalForTests(channels: 2, frames: 4800)
        x.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 4800) }
        XCTAssertFalse(stage.isBypassed)
        controls.effects.apply(AudioEffectsSettings(), passThrough: false)
        var y = R.signalForTests(channels: 2, frames: 4800)
        y.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 4800) }   // 100 ms: the 10 ms fade is over
        var z = R.signalForTests(channels: 2, frames: 4800)
        let original = z
        z.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 4800) }
        XCTAssertEqual(z.map(\.bitPattern), original.map(\.bitPattern))
        XCTAssertTrue(stage.isBypassed)
    }

    func testPassThroughSwitchesEveryEffectOff() {
        let box = AudioEnhancementBox()
        box.stage.effects.apply(fx(karaoke: .full), passThrough: false)
        XCTAssertTrue(box.isActive, "the tap or the decoder stage is needed for an effect")
        box.stage.effects.apply(fx(karaoke: .full), passThrough: true)
        XCTAssertFalse(box.stage.effects.isActive)
    }

    // MARK: Karaoke

    func testKaraokeRemovesWhatSitsInTheMiddleAndKeepsTheBass() {
        let t1k = R.tone(1000), t60 = R.tone(60), silence = [Double](repeating: 0, count: R.tone(1000).count)
        let ref1k = R.db(f(t1k)), ref60 = R.db(f(t60))
        let full = fx(karaoke: .full)
        let center = R.process(t1k, t1k, settings: full)
        XCTAssertLessThan(R.db(center.l) - ref1k, -40, "a centered 1 kHz tone loses at least 40 dB")
        let panned = R.process(t1k, silence, settings: full)
        XCTAssertEqual(R.db(panned.l) - ref1k, -6.02, accuracy: 0.3, "a hard-left tone is half side signal (-6 dB) and stays audible")
        let bass = R.process(t60, t60, settings: full)
        XCTAssertEqual(R.db(bass.l) - ref60, 0, accuracy: 0.5, "the bass of a centered tone is kept")
        let soft = R.process(t1k, t1k, settings: fx(karaoke: .soft))
        XCTAssertEqual(R.db(soft.l) - ref1k, 20 * log10(0.4), accuracy: 0.8)
    }

    func testKaraokeOnA51TakesTheCenterChannelDownAndLeavesTheLowFrequencyChannel() {
        let n = 48_000
        let roles = AudioChannelRoles.full(mask: 0x3F, channels: 6)   // L R C LFE Ls Rs
        var x = [Float](repeating: 0, count: n * 6)
        let tone = R.tone(1000, seconds: 1)
        for i in 0..<n { for c in 0..<6 { x[i * 6 + c] = Float(tone[i]) } }
        let input = x
        run(&x, channels: 6, roles: roles, settings: fx(karaoke: .full))
        func ch(_ a: [Float], _ c: Int) -> [Float] { (0..<n).map { a[$0 * 6 + c] } }
        XCTAssertLessThan(R.db(ch(x, 2)) - R.db(ch(input, 2)), -60, "center channel")
        XCTAssertEqual(ch(x, 3).map(\.bitPattern), ch(input, 3).map(\.bitPattern), "low-frequency channel untouched")
        XCTAssertEqual(ch(x, 4).map(\.bitPattern), ch(input, 4).map(\.bitPattern), "surrounds untouched")
        XCTAssertLessThan(R.db(ch(x, 0)) - R.db(ch(input, 0)), -40, "centered front pair")
    }

    // MARK: Widener

    func testWidenerRaisesTheSideSignalByItsFactorAndLeavesMonoAlone() {
        let a = R.tone(1000), b = R.tone(1000, phase: 1.0)
        func sideMid(_ r: (l: [Float], r: [Float])) -> Double { R.db(zip(r.l, r.r).map { ($0 - $1) * 0.5 }) - R.db(zip(r.l, r.r).map { ($0 + $1) * 0.5 }) }
        let base = sideMid(R.process(a, b, settings: AudioEffectsSettings()))
        for w in [StereoWidth.subtle, .wide, .extraWide] {
            let wide = sideMid(R.process(a, b, settings: fx(widener: w)))
            XCTAssertEqual(wide - base, 20 * log10(Double(w.factor)), accuracy: 0.05, w.title)
        }
        let mono = R.process(a, a, settings: fx(widener: .extraWide))
        XCTAssertEqual(R.db(mono.l), R.db(f(a)), accuracy: 0.01)
        XCTAssertEqual(R.correlation(mono.l, mono.r), 1, accuracy: 1e-6)
    }

    func testWidenerDecorrelatesPartiallyCorrelatedNoise() {
        var seed: UInt64 = 7
        func noise(_ n: Int) -> [Double] { (0..<n).map { _ in seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(Int64(bitPattern: seed >> 11) % 2000) / 2000 - 0.5 } }
        let common = noise(48_000), l = noise(48_000), r = noise(48_000)
        let left = zip(common, l).map { $0 * 0.5 + $1 * 0.3 }, right = zip(common, r).map { $0 * 0.5 + $1 * 0.3 }
        let before = R.process(left, right, settings: AudioEffectsSettings())
        let after = R.process(left, right, settings: fx(widener: .wide))
        XCTAssertLessThan(R.correlation(after.l, after.r), R.correlation(before.l, before.r) - 0.1)
    }

    func testWidenerWorksOnEveryPairOfA71AndLeavesTheCenterAlone() {
        let roles = AudioChannelRoles.full(mask: 0x63F, channels: 8)
        let n = 24_000
        var x = [Float](repeating: 0, count: n * 8)
        for i in 0..<n { for c in 0..<8 { x[i * 8 + c] = Float(0.2 * sin(2 * Double.pi * 500 * Double(i) / Self.rate + Double(c))) } }
        let input = x
        run(&x, channels: 8, roles: roles, settings: fx(widener: .wide))
        func ch(_ a: [Float], _ c: Int) -> [Float] { (0..<n).map { a[$0 * 8 + c] } }
        XCTAssertEqual(ch(x, 2).map(\.bitPattern), ch(input, 2).map(\.bitPattern), "center")
        XCTAssertEqual(ch(x, 3).map(\.bitPattern), ch(input, 3).map(\.bitPattern), "low-frequency channel")
        for c in [0, 1, 4, 5, 6, 7] { XCTAssertNotEqual(ch(x, c).map(\.bitPattern), ch(input, c).map(\.bitPattern), "channel \(c) is part of a pair") }
    }

    // MARK: Crossfeed

    func testCrossfeedBringsTheLowsOfOneSideToTheOtherEarAndNotTheHighs() {
        let silence = [Double](repeating: 0, count: 48_000)
        let natural = fx(crossfeed: .natural)
        let low = R.process(R.tone(200), silence, settings: natural), high = R.process(R.tone(5000), silence, settings: natural)
        let lowDB = R.db(low.r) - R.db(low.l), highDB = R.db(high.r) - R.db(high.l)
        XCTAssertEqual(lowDB, -6.5 + 0.4, accuracy: 1.0, "200 Hz reaches the far ear about the preset's level")
        XCTAssertLessThan(highDB, lowDB - 9, "5 kHz is much weaker in the far ear")
        let light = R.process(R.tone(200), silence, settings: fx(crossfeed: .light))
        XCTAssertLessThan(R.db(light.r) - R.db(light.l), lowDB - 2, "Light feeds less than Natural")
    }

    func testCrossfeedRaisesTheCorrelationOfHardPannedMaterialAndKeepsMonoLevelAtTheLows() {
        var seed: UInt64 = 99
        func noise(_ n: Int) -> [Double] { (0..<n).map { _ in seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(Int64(bitPattern: seed >> 11) % 2000) / 2000 - 0.5 } }
        // Noise with its energy below about 400 Hz (a 100-sample moving average), different in each channel.
        func smooth(_ x: [Double]) -> [Double] { (0..<x.count).map { i in (max(0, i - 99)...i).reduce(0.0) { $0 + x[$1] } / 100 * 4 } }
        let l = smooth(noise(48_000)), r = smooth(noise(48_000))
        let before = R.process(l, r, settings: AudioEffectsSettings()), after = R.process(l, r, settings: fx(crossfeed: .strong))
        XCTAssertGreaterThan(R.correlation(after.l, after.r), R.correlation(before.l, before.r) + 0.2)
        let mono = R.process(R.tone(100), R.tone(100), settings: fx(crossfeed: .natural))
        XCTAssertEqual(R.db(mono.l) - R.db(f(R.tone(100))), 0, accuracy: 0.6, "a centered bass tone keeps its level")
    }

    // MARK: Compressor

    func testCompressorStaticCurveMatchesTheFormula() {
        let c = CompressorSettings(enabled: true, thresholdDB: -24, ratio: 3, attackMS: 5, releaseMS: 100, makeupDB: 6)
        // Peak -6 dBFS: 18 dB over, reduced by 18 × (1 − 1/3) = 12, plus 6 make-up → -12 dBFS peak.
        let loud = R.tone(1000, amplitude: pow(10, -6.0 / 20), seconds: 2), quiet = R.tone(1000, amplitude: pow(10, -40.0 / 20), seconds: 2)
        let cl = R.process(loud, loud, settings: fx(compressor: c)), cq = R.process(quiet, quiet, settings: fx(compressor: c))
        XCTAssertEqual(R.db(cl.l) - R.db(f(loud)), -6, accuracy: 0.7)
        XCTAssertEqual(R.db(cq.l) - R.db(f(quiet)), 6, accuracy: 0.1, "below the knee only the make-up gain acts")
    }

    func testCompressorRatioOneAndRatioTwentyBehave() {
        let t = R.tone(1000, amplitude: 0.5, seconds: 2)
        let unity = CompressorSettings(enabled: true, thresholdDB: -30, ratio: 1, attackMS: 5, releaseMS: 100, makeupDB: 0)
        var x = f(t) + f(t); x = (0..<t.count).flatMap { [Float(t[$0]), Float(t[$0])] }
        let original = x
        run(&x, channels: 2, roles: .stereo(), settings: fx(compressor: unity))
        XCTAssertEqual(x.map(\.bitPattern), original.map(\.bitPattern), "ratio 1 does nothing at all")
        let hard = CompressorSettings(enabled: true, thresholdDB: -30, ratio: 20, attackMS: 1, releaseMS: 100, makeupDB: 0)
        let out = R.process(t, t, settings: fx(compressor: hard))
        // -6 dBFS peak, 24 dB over, 20:1 → about 22.8 dB of reduction.
        XCTAssertEqual(R.db(out.l) - R.db(f(t)), -22.8, accuracy: 1.0)
    }

    func testCompressorAttackAndReleaseTimesOrderTheResponse() {
        func reductionAfter(ms: Double, attack: Double) -> Double {
            let c = CompressorSettings(enabled: true, thresholdDB: -30, ratio: 10, attackMS: attack, releaseMS: 500, makeupDB: 0)
            let n = Int(0.5 * Self.rate)
            var burst = [Double](repeating: 0.001, count: n)
            let start = n / 2
            for i in start..<n { burst[i] = 0.5 * sin(2 * Double.pi * 1000 * Double(i) / Self.rate) }
            let out = R.process(burst, burst, settings: fx(compressor: c))
            let at = start + Int(ms / 1000 * Self.rate)
            // Peak of the output in the 2 ms after `at` against the peak of the input: the gain at that moment.
            let o = out.l[at..<(at + 96)].map { abs(Double($0)) }.max() ?? 0, i = burst[at..<(at + 96)].map { abs($0) }.max() ?? 1
            return 20 * log10(max(o / i, 1e-9))
        }
        XCTAssertLessThan(reductionAfter(ms: 10, attack: 1), reductionAfter(ms: 10, attack: 50) - 3, "a 1 ms attack has reduced by 10 ms, a 50 ms attack has not")
        XCTAssertLessThan(reductionAfter(ms: 100, attack: 1), -15, "settled to nearly the full reduction")
    }

    func testCompressorStaysSeparateFromNightModeAndTheLowFrequencyChannelDoesNotSteerIt() {
        let controls = AudioStageControls()
        controls.effects.apply(fx(compressor: CompressorPreset.strong.settings), passThrough: false)
        let stage = AudioStage(sampleRate: Self.rate, roles: .full(mask: 0x3F, channels: 6), controls: controls)
        XCTAssertFalse(stage.dynamics.nightMode); XCTAssertFalse(stage.dynamics.isProcessing)
        // 5.1 with a loud low-frequency channel only: the other channels are not reduced (make-up gain aside, Strong adds 9 dB).
        var x = [Float](repeating: 0, count: 6 * 24_000)
        for i in 0..<24_000 { x[i * 6 + 3] = 0.9 * Float(sin(2 * Double.pi * 50 * Double(i) / Self.rate)); x[i * 6] = 0.001 }
        x.withUnsafeMutableBufferPointer { b in var at = 0; while at < 24_000 { stage.process(interleaved: b.baseAddress! + at * 6, frames: min(1024, 24_000 - at)); at += 1024 } }
        let left = (12_000..<24_000).map { x[$0 * 6] }.map { abs($0) }.max() ?? 0
        XCTAssertEqual(Double(left) / 0.001, pow(10, 9.0 / 20), accuracy: 0.05, "only make-up gain on the quiet front channel")
    }

    func testCompressorReadoutShowsTheReductionAndSeekResetsTheDetector() {
        let controls = AudioStageControls()
        controls.effects.apply(fx(compressor: CompressorPreset.tight.settings), passThrough: false)
        let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: controls)
        var x = (0..<48_000).flatMap { i -> [Float] in let v = Float(0.8 * sin(2 * Double.pi * 800 * Double(i) / Self.rate)); return [v, v] }
        x.withUnsafeMutableBufferPointer { b in var at = 0; while at < 48_000 { stage.process(interleaved: b.baseAddress! + at * 2, frames: min(1024, 48_000 - at)); at += 1024 } }
        XCTAssertGreaterThan(controls.effects.liveReadout.reductionDB ?? 0, 5)
        stage.resetState()
        var quiet = [Float](repeating: 0.0001, count: 2048)
        quiet.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 1024) }
        XCTAssertLessThan(controls.effects.liveReadout.reductionDB ?? 99, 0.5, "after a seek the old level says nothing")
    }

    // MARK: Layouts, rates, odd input

    func testMonoSourcesPassThroughSpatialEffectsAndAreCompressed() {
        var x = (0..<24_000).map { Float(0.3 * sin(2 * Double.pi * 440 * Double($0) / Self.rate)) }
        let original = x
        run(&x, channels: 1, roles: .stereo(1), settings: fx(widener: .extraWide, crossfeed: .strong, karaoke: .full))
        XCTAssertEqual(x.map(\.bitPattern), original.map(\.bitPattern), "no left/right pair, nothing to do")
        run(&x, channels: 1, roles: .stereo(1), settings: fx(compressor: CompressorPreset.strong.settings))
        XCTAssertNotEqual(x.map(\.bitPattern), original.map(\.bitPattern))
    }

    func testEveryEffectOnAtOddSampleRatesAndBlockSizesStaysFiniteAndBounded() {
        let all = fx(compressor: CompressorPreset.tight.settings, widener: .extraWide, crossfeed: .strong, karaoke: .soft)
        for rate in [8_000.0, 22_050, 44_100, 96_000, 192_000, 384_000] {
            for (roles, ch) in [(AudioChannelRoles.stereo(), 2), (.full(mask: 0x63F, channels: 8), 8)] {
                var x = R.signalForTests(channels: ch, frames: 20_000)
                run(&x, channels: ch, roles: roles, settings: all, block: 333, rate: rate)
                XCTAssertTrue(x.allSatisfy { $0.isFinite && abs($0) <= 1.0001 }, "\(rate) Hz \(ch) ch")
            }
        }
    }

    func testChangingTheFormatMidFileWithEveryEffectOnWorksStreamByStream() {
        // The engines make a new stage for each format; the effects state belongs to that stage and starts clean.
        let all = fx(compressor: CompressorPreset.dialogue.settings, widener: .wide, crossfeed: .natural, karaoke: .full)
        let controls = AudioStageControls()
        controls.effects.apply(all, passThrough: false)
        for (rate, roles, ch) in [(48_000.0, AudioChannelRoles.stereo(), 2), (44_100.0, .full(mask: 0x3F, channels: 6), 6), (96_000.0, .stereo(1), 1), (48_000.0, .full(mask: 0x63F, channels: 8), 8)] {
            let stage = AudioStage(sampleRate: rate, roles: roles, controls: controls)
            var x = R.signalForTests(channels: ch, frames: 9_000)
            x.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: 9_000) }
            XCTAssertTrue(x.allSatisfy { $0.isFinite && abs($0) <= 1.0001 }, "\(rate) \(ch)")
        }
    }

    func testTheSettingsReachTheStageFromAudioSettingsAndPersist() async throws {
        await MainActor.run {
            let defaults = MemoryDefaults()
            let audio = AudioSettings(defaults: defaults)
            XCTAssertFalse(audio.effects.anyOn)
            audio.effects.karaoke = .full
            audio.effects.compressor = CompressorPreset.dialogue.settings
            let again = AudioSettings(defaults: defaults)
            XCTAssertEqual(again.effects.karaoke, .full)
            XCTAssertEqual(again.effects.compressor, CompressorPreset.dialogue.settings)
            again.resetEffects()
            XCTAssertEqual(AudioSettings(defaults: defaults).effects, AudioEffectsSettings())
        }
    }

    func testStatisticsRowsNameWhatIsOn() {
        XCTAssertTrue(AudioEffectsStatistics.rows(AudioEffectsSettings(), passingThrough: false, live: nil).isEmpty)
        let rows = AudioEffectsStatistics.rows(fx(compressor: CompressorPreset.dialogue.settings, widener: .wide, crossfeed: .natural, karaoke: .full), passingThrough: false,
                                               live: AudioEffectsControls.Live(reductionDB: 4.2, running: true))
        XCTAssertEqual(rows.map(\.label), ["Compressor", "Stereo widener", "Crossfeed", "Karaoke"])
        XCTAssertTrue(rows[0].value.contains("Dialogue"), rows[0].value)
        XCTAssertEqual(AudioEffectsStatistics.rows(fx(karaoke: .soft), passingThrough: true, live: nil).first?.value, "Off while passing through")
    }

    func testTheReportListsTheMeasurements() {
        let text = AudioEffectsReport.measurementText()
        for word in ["karaoke", "stereo widener", "crossfeed", "compressor"] { XCTAssertTrue(text.contains(word), word) }
        print(text)
    }
}

extension AudioEffectsReport {
    /// A deterministic mix of tones, one phase per channel (tests).
    static func signalForTests(channels: Int, frames: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames * channels)
        for f in 0..<frames { for c in 0..<channels { out[f * channels + c] = Float(0.3 * sin(2 * Double.pi * (300 + 170 * Double(c)) * Double(f) / rate + Double(c))) } }
        return out
    }
}
