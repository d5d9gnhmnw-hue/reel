import XCTest
@testable import Reel

/// Lane V bug hunt over the audio effects: hostile input and rapid changes. Each test here was written to fail first.
final class BugHuntVEffectsTests: XCTestCase {
    static let rate = 48_000.0

    func tone(_ frames: Int, channels: Int = 2) -> [Float] {
        var x = [Float](repeating: 0, count: frames * channels)
        for f in 0..<frames { for c in 0..<channels { x[f * channels + c] = Float(0.3 * sin(2 * Double.pi * 500 * Double(f) / Self.rate + Double(c))) } }
        return x
    }

    func block(_ stage: AudioStage, _ x: inout [Float], channels: Int = 2) {
        let frames = x.count / channels
        x.withUnsafeMutableBufferPointer { stage.process(interleaved: $0.baseAddress!, frames: frames) }
    }

    /// A single NaN or infinite sample in the input must not leave the effects' filters (or the compressor's detector) poisoned: the sound
    /// after it has to come back.
    func testOneNotANumberSampleDoesNotSilenceTheEffectsForever() {
        for (name, settings) in [("karaoke", AudioEffectsSettings(karaoke: .soft)), ("crossfeed", AudioEffectsSettings(crossfeed: .natural)),
                                 ("widener", AudioEffectsSettings(widener: .wide)), ("compressor", AudioEffectsSettings(compressor: CompressorPreset.tight.settings))] {
            for bad in [Float.nan, .infinity, -.infinity] {
                let controls = AudioStageControls()
                controls.effects.apply(settings, passThrough: false)
                let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: controls)
                var a = tone(1024)
                a[100] = bad
                block(stage, &a)
                var b = tone(48_000)
                block(stage, &b)
                let tail = b[(b.count - 4096)...]
                XCTAssertTrue(tail.allSatisfy { $0.isFinite }, "\(name) after \(bad): the filters stayed poisoned")
                XCTAssertGreaterThan(tail.map { abs($0) }.max() ?? 0, 0.01, "\(name) after \(bad): the sound did not come back")
            }
        }
    }

    /// Switching every effect on and off in the middle of a seek storm (reset between tiny buffers, settings flipped each time) never leaves a
    /// non-finite or out-of-range sample.
    func testASeekStormWithEffectsFlippingStaysFiniteAndBounded() {
        let controls = AudioStageControls()
        let stage = AudioStage(sampleRate: Self.rate, roles: .full(mask: 0x3F, channels: 6), controls: controls)
        let all = AudioEffectsSettings(compressor: CompressorPreset.tight.settings, widener: .extraWide, crossfeed: .strong, karaoke: .full)
        var seed: UInt32 = 1
        for i in 0..<400 {
            seed = seed &* 1664525 &+ 1013904223
            controls.effects.apply(i % 3 == 0 ? AudioEffectsSettings() : all, passThrough: seed % 17 == 0)
            if seed % 5 == 0 { stage.resetState() }
            if seed % 11 == 0 { stage.resetFilters() }
            var x = tone(Int(seed % 700) + 1, channels: 6)
            block(stage, &x, channels: 6)
            XCTAssertTrue(x.allSatisfy { $0.isFinite && abs($0) <= 1.0001 }, "iteration \(i)")
        }
    }

    /// An output-device change replaces the renderer but the stage lives on: the setting changes from a second thread while the audio
    /// thread processes must not tear or wait.
    func testSettingsChangedFromAnotherThreadWhileProcessingNeverTearsTheState() {
        let controls = AudioStageControls()
        let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: controls)
        let stop = ManagedFlag()
        let writer = Thread {
            var i = 0
            while !stop.value {
                controls.effects.apply(AudioEffectsSettings(compressor: i % 2 == 0 ? CompressorPreset.dialogue.settings : CompressorSettings(), widener: i % 3 == 0 ? .wide : .off,
                                                            crossfeed: i % 5 == 0 ? .strong : .off, karaoke: i % 7 == 0 ? .full : .off), passThrough: false)
                i += 1
            }
        }
        writer.start()
        for _ in 0..<2000 {
            var x = tone(512)
            block(stage, &x)
            XCTAssertTrue(x.allSatisfy { $0.isFinite && abs($0) <= 1.0001 })
        }
        stop.value = true
    }

    /// Values read back from a hand-edited preferences file are cleaned the same way as values typed in.
    func testExtremeCompressorValuesFromAFileNeverProduceAnythingButFiniteSound() throws {
        let json = #"{"compressor":{"enabled":true,"thresholdDB":-1e300,"ratio":1e300,"attackMS":0,"releaseMS":0,"makeupDB":1e300}}"#
        let settings = try JSONDecoder().decode(AudioEffectsSettings.self, from: Data(json.utf8))
        let controls = AudioStageControls()
        controls.effects.apply(settings, passThrough: false)
        let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: controls)
        var x = tone(48_000)
        block(stage, &x)
        XCTAssertTrue(x.allSatisfy { $0.isFinite && abs($0) <= 1.0001 })
    }

    /// An effect that was switched off and later on again must start from silence, not replay what its filters last held (a burst of old sound).
    func testAnEffectSwitchedBackOnDoesNotReplayItsOldMemory() {
        for (name, on) in [("crossfeed", AudioEffectsSettings(crossfeed: .strong)), ("karaoke", AudioEffectsSettings(karaoke: .full))] {
            let controls = AudioStageControls()
            let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: controls)
            controls.effects.apply(on, passThrough: false)
            var loud = tone(4800)
            block(stage, &loud)                                   // the filters hold loud sound now
            controls.effects.apply(AudioEffectsSettings(), passThrough: false)
            var fade = tone(4800)
            block(stage, &fade)                                   // fades out, then idle
            var idle = [Float](repeating: 0, count: 2 * 4800)
            block(stage, &idle)
            controls.effects.apply(on, passThrough: false)
            var silence = [Float](repeating: 0, count: 2 * 480)   // 10 ms of nothing: must stay nothing
            block(stage, &silence)
            XCTAssertEqual(silence.map { abs($0) }.max() ?? 0, 0, "\(name): old sound came back after switching on")
        }
    }

    /// The same while another effect keeps the stage running (so the stage itself is never idle in between).
    func testAnEffectSwitchedBackOnWhileAnotherRunsDoesNotReplayItsOldMemory() {
        let keep = CompressorPreset.gentle.settings
        for (name, on) in [("crossfeed", AudioEffectsSettings(compressor: keep, crossfeed: .strong)), ("karaoke", AudioEffectsSettings(compressor: keep, karaoke: .full))] {
            let controls = AudioStageControls()
            let stage = AudioStage(sampleRate: Self.rate, roles: .stereo(), controls: controls)
            controls.effects.apply(on, passThrough: false)
            var loud = tone(4800)
            block(stage, &loud)
            controls.effects.apply(AudioEffectsSettings(compressor: keep), passThrough: false)
            var fade = tone(4800)
            block(stage, &fade)
            var quiet = [Float](repeating: 0, count: 2 * 4800)
            block(stage, &quiet)
            controls.effects.apply(on, passThrough: false)
            var silence = [Float](repeating: 0, count: 2 * 480)
            block(stage, &silence)
            XCTAssertEqual(silence.map { abs($0) }.max() ?? 0, 0, "\(name): old sound came back after switching on")
        }
    }
}

final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}
