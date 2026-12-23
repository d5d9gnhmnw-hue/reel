import XCTest
@testable import Reel

/// Hunt X6, area 5: every combination of audio effects with the rest of the stage stays finite and below full scale, at every rate and layout,
/// with damaged input, and switching effects on and off in a storm does not click.
final class BugHuntX6EffectsTests: XCTestCase {
    struct Rng: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    }

    private func randomEffects(_ g: inout Rng) -> AudioEffectsSettings {
        let c = CompressorSettings(enabled: Bool.random(using: &g), thresholdDB: Double.random(in: -80...10, using: &g), ratio: Double.random(in: 0...40, using: &g),
                                   attackMS: Double.random(in: -5...500, using: &g), releaseMS: Double.random(in: -5...5000, using: &g), makeupDB: Double.random(in: -10...40, using: &g))
        return AudioEffectsSettings(compressor: c, widener: StereoWidth.allCases.randomElement(using: &g)!, crossfeed: CrossfeedLevel.allCases.randomElement(using: &g)!, karaoke: KaraokeAmount.allCases.randomElement(using: &g)!)
    }

    func testCompressorSettingsFromDamagedValuesStayInRange() {
        let bad = [Double.nan, .infinity, -.infinity, 1e308, -1e308, 0, -0.0]
        for a in bad { for b in bad {
            let c = CompressorSettings(enabled: true, thresholdDB: a, ratio: b, attackMS: a, releaseMS: b, makeupDB: a)
            XCTAssertTrue(CompressorSettings.thresholdRange.contains(c.thresholdDB) && CompressorSettings.ratioRange.contains(c.ratio) && CompressorSettings.attackRange.contains(c.attackMS)
                          && CompressorSettings.releaseRange.contains(c.releaseMS) && CompressorSettings.makeupRange.contains(c.makeupDB), "\(a) \(b) -> \(c)")
        } }
        // A stored file with nonsense, missing keys and the wrong types.
        for json in ["{}", "{\"compressor\":5}", "{\"compressor\":{\"enabled\":true,\"thresholdDB\":1e999}}", "{\"widener\":\"huge\",\"crossfeed\":3,\"karaoke\":null}", "[]", "{\"compressor\":{\"enabled\":true,\"thresholdDB\":-20,\"ratio\":3,\"attackMS\":15,\"releaseMS\":250,\"makeupDB\":3}}"] {
            if let decoded = try? JSONDecoder().decode(AudioEffectsSettings.self, from: Data(json.utf8)) {
                let c = decoded.compressor
                XCTAssertTrue(CompressorSettings.thresholdRange.contains(c.thresholdDB) && CompressorSettings.ratioRange.contains(c.ratio), json)
            }
        }
    }

    func testEveryCombinationStaysFiniteAndBelowFullScale() {
        var g = Rng(s: 99)
        let rates = [1000.0, 8000, 11025, 22050, 44100, 48000, 96000, 192000]
        let layouts: [(AudioChannelRoles, Int)] = [(.stereo(), 2), (.mpegOrder(count: 1), 1), (.mpegOrder(count: 3), 3), (.mpegOrder(count: 6), 6), (.mpegOrder(count: 8), 8), (.full(mask: 0x63F, channels: 8), 8)]
        for round in 0..<300 {
            let rate = rates.randomElement(using: &g)!
            let (roles, channels) = layouts.randomElement(using: &g)!
            let controls = AudioStageControls()
            let eq = EqualizerCurve(enabled: Bool.random(using: &g), preampDB: Double.random(in: -20...20, using: &g), gains: (0..<10).map { _ in Double.random(in: -20...20, using: &g) })
            _ = controls.apply(stereoMode: StereoMode.allCases.randomElement(using: &g)!, equalizer: eq, normalize: Bool.random(using: &g), passThrough: false)
            controls.setNormalization(gainDB: Bool.random(using: &g) ? Double.random(in: -30...40, using: &g) : nil)
            _ = controls.effects.apply(randomEffects(&g), passThrough: false)
            let stage = AudioStage(sampleRate: rate, roles: roles, controls: controls)
            for block in 0..<12 {
                let frames = [1, 2, 3, 63, 64, 127, 1023, 4096, 5001].randomElement(using: &g)!
                var samples = [Float](repeating: 0, count: frames * channels)
                let kind = Int.random(in: 0..<6, using: &g)
                let bypassedBefore = stage.isBypassed
                for f in 0..<frames { for c in 0..<channels {
                    let t = Double(f + block * 4096) / rate
                    var x: Float
                    switch kind {
                    case 0: x = Float(sin(2 * .pi * 440 * t + Double(c)))
                    case 1: x = Float.random(in: -1...1, using: &g)
                    case 2: x = f % 97 == 0 ? 1 : 0
                    case 3: x = Float.random(in: -4...4, using: &g)                   // beyond full scale
                    case 4: x = f % 31 == 0 ? [Float.nan, .infinity, -.infinity, 3e38, -3e38, Float.leastNonzeroMagnitude][Int.random(in: 0..<6, using: &g)] : 0.5
                    default: x = c == 0 ? 0.9 : -0.9
                    }
                    samples[f * channels + c] = x
                } }
                if block % 4 == 3 { _ = controls.effects.apply(randomEffects(&g), passThrough: false) }
                samples.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: frames) }
                // Input beyond full scale or damaged passes an untouched (bypassed) stage as it is; with anything switched on it is limited and cleaned.
                if bypassedBefore && (kind == 3 || kind == 4) { continue }
                for (i, v) in samples.enumerated() where !(v.isFinite && abs(v) <= 1.0001) {
                    XCTFail("round \(round) block \(block): sample \(i) is \(v) (rate \(rate), \(channels) ch, signal \(kind))")
                    return
                }
            }
        }
    }

    /// Switching every effect on and off at random moments is a ramp, not a click: no step between two neighbors beyond what the signal itself has.
    func testOnOffStormsDoNotClick() {
        var g = Rng(s: 5)
        let rate = 48000.0
        for effectIndex in 0..<4 {
            let controls = AudioStageControls()
            let stage = AudioStage(sampleRate: rate, roles: .stereo(), controls: controls)
            var previous = [Float](repeating: 0, count: 2)
            var worst: Float = 0
            var started = false
            var on = false
            for block in 0..<400 {
                if Int.random(in: 0..<3, using: &g) == 0 { on.toggle() }
                var settings = AudioEffectsSettings()
                switch effectIndex {
                case 0: settings.compressor = CompressorPreset.tight.settings.switched(on)
                case 1: settings.widener = on ? .extraWide : .off
                case 2: settings.crossfeed = on ? .strong : .off
                default: settings.karaoke = on ? .full : .off
                }
                _ = controls.effects.apply(settings, passThrough: false)
                let frames = 256
                var samples = [Float](repeating: 0, count: frames * 2)
                for f in 0..<frames {
                    let t = Double(f + block * frames) / rate
                    samples[f * 2] = Float(0.3 * sin(2 * .pi * 220 * t) + 0.2 * sin(2 * .pi * 330 * t))
                    samples[f * 2 + 1] = Float(0.3 * sin(2 * .pi * 220 * t) + 0.2 * sin(2 * .pi * 440 * t + 1))
                }
                samples.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: frames) }
                for f in 0..<frames {
                    if started { for c in 0..<2 { worst = max(worst, abs(samples[f * 2 + c] - previous[c])) } }
                    previous = [samples[f * 2], samples[f * 2 + 1]]
                    started = true
                }
            }
            print("X6 effects storm, effect \(effectIndex): largest step between neighbors \(worst)")
            // The signal alone steps at most 2*pi*440/48000*0.5 = 0.03; an effect may add gain changes but no click.
            XCTAssertLessThan(worst, 0.12, "effect \(effectIndex) clicked")
        }
    }
}
