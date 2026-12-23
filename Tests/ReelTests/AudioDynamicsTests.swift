import AVFoundation
import AudioToolbox
import CoreMedia
import XCTest
@testable import Reel

/// Night Mode and Dialogue Boost, the signal processing alone: synthetic signals in, numbers out. No AVFoundation, no files.
/// (The decode path, both engines and the statistics are in AudioEnhancementDecodeTests and AudioDynamicsTapTests.)
final class AudioDynamicsTests: XCTestCase {
    static let rate = 48_000.0

    /// A sine of `db` dB (peak, relative to full scale) on every channel in `channels`, `seconds` long, interleaved.
    static func sine(db: Double, hz: Double = 1000, seconds: Double, channelCount: Int = 2, on channels: [Int]? = nil, phase: Double = 0) -> [Float] {
        let frames = Int(seconds * rate)
        let amplitude = pow(10, db / 20)
        var out = [Float](repeating: 0, count: frames * channelCount)
        for f in 0..<frames {
            let v = Float(amplitude * sin(2 * Double.pi * hz * Double(f) / rate + phase))
            for c in 0..<channelCount where channels?.contains(c) ?? true { out[f * channelCount + c] = v }
        }
        return out
    }

    /// Processes `samples` in blocks of `block` frames (as a real decoder hands them over).
    @discardableResult
    static func run(_ dynamics: AudioDynamics, _ samples: inout [Float], block: Int = 1024) -> [Double] {
        let channels = dynamics.roles.count
        var gains: [Double] = []
        let frames = samples.count / channels
        var start = 0
        samples.withUnsafeMutableBufferPointer { buffer in
            while start < frames {
                let n = min(block, frames - start)
                dynamics.process(interleaved: buffer.baseAddress! + start * channels, frames: n)
                gains.append(dynamics.appliedGainDB)
                start += n
            }
        }
        return gains
    }

    /// Level in dB (peak-equivalent: a full-scale sine is 0 dB) of one channel over a frame range.
    static func level(_ samples: [Float], channels: Int, channel: Int, from: Int, to: Int) -> Double {
        var sum = 0.0
        for f in from..<to { let x = Double(samples[f * channels + channel]); sum += x * x }
        return 10 * log10(max(sum / Double(to - from), 1e-20)) + 3.0103
    }

    func night(_ roles: AudioChannelRoles = .stereo()) -> AudioDynamics {
        let d = AudioDynamics(sampleRate: Self.rate, roles: roles)
        d.nightMode = true
        return d
    }

    // MARK: Static curve

    func testStaticCurveMatchesTheCompressorFormulaAcrossTheRange() {
        for input in stride(from: -60.0, through: 0.0, by: 6.0) {
            var samples = Self.sine(db: input, seconds: 4)
            let d = night()
            Self.run(d, &samples)
            let frames = samples.count / 2
            let out = Self.level(samples, channels: 2, channel: 0, from: frames - 24_000, to: frames)
            let expected = AudioDynamics.staticOutput(level: input) + AudioDynamicsDefaults.makeupDB
            XCTAssertEqual(out, expected, accuracy: 0.5, "input \(input) dB")
        }
    }

    func testStaticCurveShape() {
        // Below the knee: untouched; far above: 3:1; the knee is smooth (no jump) and never expands.
        XCTAssertEqual(AudioDynamics.staticOutput(level: -50), -50, accuracy: 1e-9)
        XCTAssertEqual(AudioDynamics.staticOutput(level: 0), -24 + 24.0 / 3, accuracy: 1e-9)
        var previous = AudioDynamics.staticOutput(level: -60)
        for level in stride(from: -59.5, through: 0, by: 0.5) {
            let out = AudioDynamics.staticOutput(level: level)
            XCTAssertGreaterThan(out, previous - 1e-9, "monotonic at \(level)")
            XCTAssertLessThan(out - previous, 0.5 + 1e-9, "slope never above 1 at \(level)")
            XCTAssertLessThanOrEqual(out, level + 1e-9)
            previous = out
        }
    }

    func testQuietMaterialComesUpByTheMakeupGainAndLoudMaterialStaysDown() {
        var quiet = Self.sine(db: -50, seconds: 3)
        Self.run(night(), &quiet)
        let frames = quiet.count / 2
        XCTAssertEqual(Self.level(quiet, channels: 2, channel: 0, from: frames - 24_000, to: frames), -44, accuracy: 0.3, "make-up gain")
        var loud = Self.sine(db: -6, seconds: 3)
        Self.run(night(), &loud)
        let loudOut = Self.level(loud, channels: 2, channel: 0, from: frames - 24_000, to: frames)
        XCTAssertLessThan(loudOut, -6, "a loud passage ends up lower than it came in")
        // Film levels: dialogue at -30 dB and effects at -6 dB are 24 dB apart; after Night Mode they are about 12 dB apart.
        var dialogue = Self.sine(db: -30, seconds: 3)
        Self.run(night(), &dialogue)
        let dialogueOut = Self.level(dialogue, channels: 2, channel: 0, from: frames - 24_000, to: frames)
        XCTAssertEqual(dialogueOut, -24, accuracy: 0.4)
        XCTAssertLessThan(loudOut - dialogueOut, 14)
    }

    // MARK: Timing

    func testAttackAndReleaseTiming() {
        let d = night()
        // 1 s quiet, then loud: the gain follows down, with a short attack.
        var quiet = Self.sine(db: -40, seconds: 1)
        Self.run(d, &quiet)
        let quietGain = d.appliedGainDB
        XCTAssertEqual(quietGain, 6, accuracy: 0.2)
        var loud = Self.sine(db: -6, seconds: 1)
        var gains: [Double] = []
        for chunk in 0..<1000 {   // 1 ms blocks
            var part = Array(loud[(chunk * 48 * 2)..<((chunk + 1) * 48 * 2)])
            Self.run(d, &part, block: 48)
            gains.append(d.appliedGainDB)
        }
        let finalGain = gains.last!
        let drop = quietGain - finalGain
        XCTAssertGreaterThan(drop, 10, "the loud passage is pulled down by more than 10 dB")
        func timeToFraction(_ fraction: Double) -> Int { gains.firstIndex { quietGain - $0 >= drop * fraction } ?? 9999 }
        XCTAssertLessThan(timeToFraction(0.9), 120, "attack: 90% of the move within 120 ms")
        XCTAssertGreaterThan(timeToFraction(0.5), 5, "the attack is not instantaneous")
        loud.removeAll()

        // Release: loud to quiet is slow.
        var quiet2 = Self.sine(db: -40, seconds: 3)
        var back: [Double] = []
        for chunk in 0..<3000 {
            var part = Array(quiet2[(chunk * 48 * 2)..<((chunk + 1) * 48 * 2)])
            Self.run(d, &part, block: 48)
            back.append(d.appliedGainDB)
        }
        quiet2.removeAll()
        let rise = back.last! - finalGain
        func releaseTime(_ fraction: Double) -> Int { back.firstIndex { $0 - finalGain >= rise * fraction } ?? 9999 }
        XCTAssertGreaterThan(releaseTime(0.5), 100, "release is slow: half of the recovery takes longer than 100 ms")
        XCTAssertLessThan(releaseTime(0.9), 2500, "and it is complete within about 2.5 s")
        XCTAssertGreaterThan(releaseTime(0.9), releaseTime(0.5) * 2 / 1)
    }

    func testASteadySineHasNoGainModulationAfterSettling() {
        for hz in [60.0, 100.0, 440.0, 1000.0, 5000.0] {
            var samples = Self.sine(db: -14, hz: hz, seconds: 6)
            let d = night()
            let gains = Self.run(d, &samples, block: 16)
            let tail = gains.suffix(Int(Self.rate * 2) / 16)
            let spread = (tail.max() ?? 0) - (tail.min() ?? 0)
            XCTAssertLessThan(spread, 0.15, "\(hz) Hz: gain wobbles by \(spread) dB")
        }
    }

    // MARK: Channels

    func testLinkedChannelsKeepTheStereoImage() {
        // Left is loud, right is 12 dB lower: both get the same gain, so the 12 dB difference stays exactly.
        let frames = Int(Self.rate * 3)
        var samples = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            let v = Float(sin(2 * Double.pi * 800 * Double(f) / Self.rate))
            samples[f * 2] = 0.5 * v
            samples[f * 2 + 1] = 0.125 * v
        }
        let before = samples
        Self.run(night(), &samples)
        let from = frames - 24_000
        let inDiff = Self.level(before, channels: 2, channel: 0, from: from, to: frames) - Self.level(before, channels: 2, channel: 1, from: from, to: frames)
        let outDiff = Self.level(samples, channels: 2, channel: 0, from: from, to: frames) - Self.level(samples, channels: 2, channel: 1, from: from, to: frames)
        XCTAssertEqual(outDiff, inDiff, accuracy: 0.05)
        // And the loud channel steers: the quiet channel alone would have been given +6 dB.
        XCTAssertLessThan(Self.level(samples, channels: 2, channel: 1, from: from, to: frames), Self.level(before, channels: 2, channel: 1, from: from, to: frames) + 3)
    }

    func testTheLowFrequencyChannelDoesNotSteerTheCompressor() {
        let roles = AudioChannelRoles.ffmpeg(mask: 0x3F, channels: 6)
        XCTAssertEqual(roles.lfe, 3)
        // A loud rumble on the LFE channel with quiet dialogue in the center: the dialogue still gets its +6 dB.
        var samples = Self.sine(db: -40, hz: 300, seconds: 3, channelCount: 6, on: [2])
        let rumble = Self.sine(db: -2, hz: 40, seconds: 3, channelCount: 6, on: [3])
        for i in samples.indices { samples[i] += rumble[i] }
        Self.run(night(roles), &samples)
        let frames = samples.count / 6
        XCTAssertEqual(Self.level(samples, channels: 6, channel: 2, from: frames - 24_000, to: frames), -34, accuracy: 0.4)
    }

    func testSilenceStaysSilence() {
        var samples = [Float](repeating: 0, count: 48_000 * 2)
        Self.run(night(), &samples)
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })
        // After a loud passage too.
        var loud = Self.sine(db: -3, seconds: 1)
        let d = night()
        Self.run(d, &loud)
        var silence = [Float](repeating: 0, count: 48_000 * 2)
        Self.run(d, &silence)
        XCTAssertTrue(silence.allSatisfy { $0 == 0 })
        XCTAssertTrue(silence.allSatisfy { $0.sign == .plus || $0 == 0 })
    }

    // MARK: Limiter

    func testNothingLeavesAboveFullScale() {
        // Loud noise bursts after silence (the hardest case for a compressor without lookahead), with both switches on.
        let roles = AudioChannelRoles.ffmpeg(mask: 0x3F, channels: 6)
        var generator = SystemRandomNumberGenerator()
        var samples = [Float](repeating: 0, count: 48_000 * 6 * 4)
        for f in 0..<(48_000 * 4) {
            let loud = (f / 12_000) % 2 == 1
            for c in 0..<6 { samples[f * 6 + c] = loud ? Float.random(in: -1...1, using: &generator) * 4 : Float.random(in: -0.01...0.01, using: &generator) }
        }
        let d = night(roles)
        d.dialogueBoost = true
        Self.run(d, &samples, block: 480)
        XCTAssertLessThanOrEqual(samples.map { abs($0) }.max() ?? 0, 1.0)
        XCTAssertTrue(samples.allSatisfy { $0.isFinite })
    }

    func testDialogueBoostAloneCannotPassFullScale() {
        let roles = AudioChannelRoles.ffmpeg(mask: 0x3F, channels: 6)
        let d = AudioDynamics(sampleRate: Self.rate, roles: roles)
        d.dialogueBoost = true
        var samples = Self.sine(db: -1, hz: 300, seconds: 1, channelCount: 6)
        Self.run(d, &samples)
        XCTAssertLessThanOrEqual(samples.map { abs($0) }.max() ?? 0, 1.0)
    }

    // MARK: Dialogue Boost

    func testCenterIsRaisedByTheStatedAmountAndTheOtherChannelsAreUntouched() {
        let roles = AudioChannelRoles.ffmpeg(mask: 0x3F, channels: 6)
        XCTAssertEqual(roles.center, 2)
        let original = Self.sine(db: -20, hz: 500, seconds: 1, channelCount: 6)
        var samples = original
        let d = AudioDynamics(sampleRate: Self.rate, roles: roles)
        d.dialogueBoost = true
        Self.run(d, &samples)
        let frames = samples.count / 6
        let from = 24_000
        XCTAssertEqual(Self.level(samples, channels: 6, channel: 2, from: from, to: frames) - Self.level(original, channels: 6, channel: 2, from: from, to: frames),
                       AudioDynamicsDefaults.dialogueBoostDB, accuracy: 0.01)
        for c in [0, 1, 3, 4, 5] {
            for f in 0..<frames { XCTAssertEqual(samples[f * 6 + c], original[f * 6 + c], "channel \(c) frame \(f)") }
        }
    }

    func testPlanarBuffersAreProcessedLikeInterleaved() {
        let roles = AudioChannelRoles.ffmpeg(mask: 0x3F, channels: 6)
        let interleavedSource = Self.sine(db: -20, hz: 500, seconds: 0.5, channelCount: 6)
        var interleaved = interleavedSource
        let a = night(roles); a.dialogueBoost = true
        Self.run(a, &interleaved, block: 480)
        let frames = interleavedSource.count / 6
        let planar = (0..<6).map { c in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
        defer { planar.forEach { $0.deallocate() } }
        for c in 0..<6 { for f in 0..<frames { planar[c][f] = interleavedSource[f * 6 + c] } }
        let b = night(roles); b.dialogueBoost = true
        var start = 0
        while start < frames {
            let n = min(480, frames - start)
            b.process(planar: planar.map { $0 + start }, frames: n)
            start += n
        }
        for c in 0..<6 { for f in 0..<frames { XCTAssertEqual(planar[c][f], interleaved[f * 6 + c], accuracy: 1e-6) } }
    }

    func testStereoAndMonoAreUnchangedByDialogueBoost() {
        for channels in [1, 2] {
            let roles = AudioChannelRoles.ffmpeg(mask: channels == 1 ? 0x4 : 0x3, channels: channels)
            XCTAssertNil(roles.center, "\(channels) channel(s) have no center to raise")
            var generator = SystemRandomNumberGenerator()
            // Includes samples above the limiter's knee: they must pass untouched too.
            let original = (0..<(4800 * channels)).map { _ in Float.random(in: -1...1, using: &generator) }
            var samples = original
            let d = AudioDynamics(sampleRate: Self.rate, roles: roles)
            d.dialogueBoost = true
            Self.run(d, &samples)
            XCTAssertEqual(samples, original)
        }
    }

    func testBothSwitchesOffIsBitIdenticalEvenForLoudSurround() {
        let roles = AudioChannelRoles.ffmpeg(mask: 0x3F, channels: 6)
        var generator = SystemRandomNumberGenerator()
        let original = (0..<(4800 * 6)).map { _ in Float.random(in: -2...2, using: &generator) }
        var samples = original
        let d = AudioDynamics(sampleRate: Self.rate, roles: roles)
        Self.run(d, &samples)
        XCTAssertEqual(samples.map(\.bitPattern), original.map(\.bitPattern))
        XCTAssertFalse(d.isProcessing)
    }

    func testRoleTables() {
        XCTAssertEqual(AudioChannelRoles.ffmpeg(mask: 0x3F, channels: 6), AudioChannelRoles(count: 6, center: 2, lfe: 3))
        XCTAssertEqual(AudioChannelRoles.ffmpeg(mask: 0x63F, channels: 8), AudioChannelRoles(count: 8, center: 2, lfe: 3))
        XCTAssertEqual(AudioChannelRoles.ffmpeg(mask: 0x7, channels: 3), AudioChannelRoles(count: 3, center: 2, lfe: nil))
        XCTAssertNil(AudioChannelRoles.ffmpeg(mask: 0x33, channels: 4).center, "quadraphonic has no center")
        XCTAssertNil(AudioChannelRoles.ffmpeg(mask: 0xB, channels: 3).center, "2.1 has no center")
        XCTAssertEqual(AudioChannelRoles.coreAudio(labels: [1, 2, 3, 4, 5, 6]), AudioChannelRoles(count: 6, center: 2, lfe: 3))
        XCTAssertNil(AudioChannelRoles.coreAudio(labels: [1, 2]).center)
        // Mono (a lone center channel) has nothing to raise.
        XCTAssertNil(AudioChannelRoles.ffmpeg(mask: 0x4, channels: 1).center)
    }

    // MARK: Toggling

    func testSwitchingOnAndOffRampsWithoutAJump() {
        for turningOn in [true, false] {
            let d = AudioDynamics(sampleRate: Self.rate, roles: .stereo())
            d.nightMode = !turningOn
            var settle = Self.sine(db: -34, hz: 300, seconds: 1)
            Self.run(d, &settle)
            var samples = Self.sine(db: -34, hz: 300, seconds: 0.5, phase: Double.pi / 3)
            let original = samples
            d.nightMode = turningOn
            Self.run(d, &samples, block: 4800)
            // The biggest sample-to-sample step: a sine's own steps are small; a 6 dB jump would add one near full amplitude.
            func maxStep(_ x: [Float]) -> Float { (1..<(x.count / 2)).map { abs(x[$0 * 2] - x[($0 - 1) * 2]) }.max() ?? 0 }
            XCTAssertLessThan(maxStep(samples), maxStep(original) * 2.5, "turning \(turningOn ? "on" : "off")")
            // And it does arrive at the target within a few milliseconds (5 ms ramp).
            let i = Int(Self.rate * 0.02)
            if turningOn {
                XCTAssertNotEqual(samples[i * 2 + 2], original[i * 2 + 2])
            } else {
                XCTAssertEqual(samples[20_000 * 2], original[20_000 * 2], "fully off after the ramp")
            }
        }
    }

    func testTheRampTakesAboutFiveMilliseconds() {
        let d = AudioDynamics(sampleRate: Self.rate, roles: .stereo())
        d.nightMode = true
        var ones = [Float](repeating: 0.001, count: 2 * 2400)   // -60 dB constant: the gain is +6 dB once on
        let before = ones
        var gains: [Double] = []
        for chunk in 0..<50 {
            var part = Array(ones[(chunk * 48 * 2)..<((chunk + 1) * 48 * 2)])
            Self.run(d, &part, block: 48)
            gains.append(part[part.count - 2] == before[0] ? 0 : 20 * log10(Double(part[part.count - 2] / before[0])))
        }
        ones.removeAll()
        let reached = gains.firstIndex { $0 > 5.5 } ?? 999
        XCTAssertLessThan(reached, 12, "ms until the gain is within 0.5 dB of its target: \(reached)")
        XCTAssertGreaterThan(gains[0], 0)
        XCTAssertLessThan(gains[0], 5.9, "it did not jump in the first millisecond")
    }

    // MARK: Text

    func testReadoutText() {
        var readout = AudioEnhancementBox.Readout()
        XCTAssertNil(AudioEnhancementText.night(on: false, readout: readout))
        XCTAssertEqual(AudioEnhancementText.night(on: true, readout: readout), "On · waiting for audio")
        readout.gainDB = -7.24
        XCTAssertEqual(AudioEnhancementText.night(on: true, readout: readout), "On · gain −7.2 dB now")
        readout.gainDB = 3.04
        XCTAssertEqual(AudioEnhancementText.night(on: true, readout: readout), "On · gain +3.0 dB now")
        XCTAssertNil(AudioEnhancementText.dialogue(on: false, readout: readout))
        XCTAssertEqual(AudioEnhancementText.dialogue(on: true, readout: readout), "On · waiting for audio")
        readout.hadCenter = true
        XCTAssertEqual(AudioEnhancementText.dialogue(on: true, readout: readout), "On · center +5 dB")
        readout.centerFolded = true
        XCTAssertEqual(AudioEnhancementText.dialogue(on: true, readout: readout), "On · center +5 dB, raised before the stereo downmix")
        readout.hadCenter = false
        XCTAssertTrue(AudioEnhancementText.dialogue(on: true, readout: readout)?.contains("no center channel") ?? false)
    }

    func testBoxSwitchesAreThreadSafeUnderContention() {
        let box = AudioEnhancementBox()
        DispatchQueue.concurrentPerform(iterations: 2000) { i in
            if i % 2 == 0 { box.nightMode = i % 4 == 0; box.publish(gainDB: Double(i)) } else { _ = box.isActive; _ = box.readout }
        }
        XCTAssertNotNil(box.readout.gainDB)
    }
}

// MARK: - The decode path, with real files

/// Night Mode and Dialogue Boost through `AudioDecoder` (libavcodec → resampler → processing → renderer buffers), on a 5.1 film-like
/// fixture: quiet dialogue in the center, loud effects in the front pair and surrounds, a loud rumble on the LFE channel.
final class AudioEnhancementDecodeTests: XCTestCase {
    /// 12 s: dialogue (center, 300 Hz at -30 dB) 0–3 s and 5–6 s of every 6 s; effects (front pair 150 Hz at -6 dB, surrounds
    /// 700 Hz at -10 dB, LFE 50 Hz at -3 dB) from 3 to 5 s.
    static func filmFixture() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = Fixtures.dir.appendingPathComponent("night-film-51.wav")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let dialogue = "(lt(mod(t,6),3)+gte(mod(t,6),5))"
        let effects = "between(mod(t,6),3,5)"
        let expression = [
            "0.5*sin(2*PI*150*t)*\(effects)",
            "0.5*sin(2*PI*150*t+1)*\(effects)",
            "0.0316*sin(2*PI*300*t)*\(dialogue)",
            "0.7*sin(2*PI*50*t)*\(effects)",
            "0.3*sin(2*PI*700*t)*\(effects)",
            "0.3*sin(2*PI*700*t+2)*\(effects)",
        ].joined(separator: "|")
        let ok = AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                                                          "aevalsrc='\(expression)':channel_layout=5.1:sample_rate=48000:duration=12",
                                                          "-c:a", "pcm_f32le", url.path])
        try reelSkipUnless(ok && FileManager.default.fileExists(atPath: url.path), "ffmpeg could not build the film fixture")
        return url
    }

    /// The loudness range of the audible channels (LFE left out): spread between the 10th and the 95th percentile of 400 ms levels.
    static func loudnessRange(_ probe: AudioOutputTests.Probe, skipping lfe: Int?) -> (range: Double, levels: [Double]) {
        let channels = probe.channels
        let window = Int(Double(probe.rate) * 0.4)
        var levels: [Double] = []
        var start = 0
        let frames = probe.samples.count / channels
        while start + window <= frames {
            var sum = 0.0
            for f in start..<(start + window) { for c in 0..<channels where c != lfe { let x = Double(probe.samples[f * channels + c]); sum += x * x } }
            levels.append(10 * log10(max(sum / Double(window), 1e-20)))
            start += window
        }
        let sorted = levels.sorted()
        func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(p * Double(sorted.count)))] }
        return (percentile(0.95) - percentile(0.10), levels)
    }

    func testNightModeShrinksTheLoudnessRangeOfAFilmMix() throws {
        let url = try Self.filmFixture()
        let plain = try AudioOutputTests.probe(url)
        let box = AudioEnhancementBox(night: true)
        let night = try AudioOutputTests.probe(url, enhancement: box)
        XCTAssertEqual(plain.channels, 6)
        XCTAssertEqual(night.channels, 6)
        let before = Self.loudnessRange(plain, skipping: 3)
        let after = Self.loudnessRange(night, skipping: 3)
        print("night mode fixture: loudness range \(String(format: "%.1f", before.range)) dB -> \(String(format: "%.1f", after.range)) dB; peak \(plain.peak) -> \(night.peak)")
        XCTAssertGreaterThan(before.range, 20, "the fixture really has a wide range")
        XCTAssertLessThan(after.range, before.range - 8, "Night Mode narrows it by more than 8 dB")
        XCTAssertLessThanOrEqual(night.peak, 1.0)
        XCTAssertNotNil(box.readout.gainDB)
        // Quiet dialogue rose, loud effects came down.
        // (Windows are 0.4 s long; window 4 starts at 1.6 s, in the first dialogue stretch, window 9 at 3.6 s, in the effects.)
        XCTAssertEqual(after.levels[4] - before.levels[4], 6, accuracy: 0.5, "dialogue comes up by the make-up gain")
        XCTAssertLessThan(after.levels[9], before.levels[9] - 3, "loud effects come down")
    }

    func testBothSwitchesOffThroughTheDecoderIsBitIdenticalToNoBox() throws {
        let url = try Self.filmFixture()
        let plain = try AudioOutputTests.probe(url)
        let off = try AudioOutputTests.probe(url, enhancement: AudioEnhancementBox())
        XCTAssertEqual(off.samples.map(\.bitPattern), plain.samples.map(\.bitPattern))
    }

    func testDialogueBoostRaisesTheCenterOfASurroundTrackAndLeavesTheRest() throws {
        let url = try Self.filmFixture()
        let plain = try AudioOutputTests.probe(url)
        let box = AudioEnhancementBox(dialogue: true)
        let boosted = try AudioOutputTests.probe(url, enhancement: box)
        let channels = 6, frames = plain.samples.count / channels
        // Dialogue sits at 0.2–2.8 s: measure the center there (channel order after the layout tag is L R C LFE Ls Rs for 5.1).
        let from = Int(0.5 * 48000), to = Int(2.5 * 48000)
        let center = AudioDynamicsTests.level(boosted.samples, channels: channels, channel: 2, from: from, to: to) - AudioDynamicsTests.level(plain.samples, channels: channels, channel: 2, from: from, to: to)
        XCTAssertEqual(center, 5, accuracy: 0.05, "measured center gain in dB")
        for c in [0, 1, 3, 4, 5] {
            for f in stride(from: 0, to: frames, by: 97) { XCTAssertEqual(boosted.samples[f * channels + c], plain.samples[f * channels + c], "channel \(c) frame \(f)") }
        }
        XCTAssertEqual(box.readout.hadCenter, true)
        XCTAssertFalse(box.readout.centerFolded)
        XCTAssertEqual(AudioEnhancementText.dialogue(on: true, readout: box.readout), "On · center +5 dB")
    }

    func testDialogueBoostRaisesTheCenterBeforeAStereoDownmix() throws {
        let url = try Self.filmFixture()
        let plain = try AudioOutputTests.probe(url, preferStereo: true)
        let box = AudioEnhancementBox(dialogue: true)
        let boosted = try AudioOutputTests.probe(url, preferStereo: true, enhancement: box)
        XCTAssertEqual(boosted.channels, 2)
        // In the dialogue stretch only the center is playing: its share of the stereo pair rises by exactly the boost.
        let from = Int(0.5 * 48000), to = Int(2.5 * 48000)
        let rise = AudioDynamicsTests.level(boosted.samples, channels: 2, channel: 0, from: from, to: to) - AudioDynamicsTests.level(plain.samples, channels: 2, channel: 0, from: from, to: to)
        XCTAssertEqual(rise, 5, accuracy: 0.05)
        XCTAssertTrue(box.readout.centerFolded)
        XCTAssertTrue(AudioEnhancementText.dialogue(on: true, readout: box.readout)?.contains("before the stereo downmix") ?? false)
    }

    func testStereoFilesAreLeftAloneByDialogueBoostAndTheStatisticsSayWhy() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("enh-stereo.wav", ["-map", "1:a", "-c:a", "pcm_f32le", "-af", "volume=0.97"])
        let plain = try AudioOutputTests.probe(url)
        let box = AudioEnhancementBox(dialogue: true)
        let boosted = try AudioOutputTests.probe(url, enhancement: box)
        XCTAssertEqual(boosted.samples.map(\.bitPattern), plain.samples.map(\.bitPattern))
        XCTAssertEqual(box.readout.hadCenter, false)
        XCTAssertEqual(AudioEnhancementText.dialogue(on: true, readout: box.readout), "On · no center channel (stereo and mono stay as they are)")
    }

    func testNightModeOnAMonoAndAStereoFile() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let quiet = try Fixtures.make("enh-quiet.wav", ["-map", "1:a", "-c:a", "pcm_f32le", "-af", "volume=0.01"])   // sine at -40 dB
        let plain = try AudioOutputTests.probe(quiet)
        let night = try AudioOutputTests.probe(quiet, enhancement: AudioEnhancementBox(night: true))
        XCTAssertEqual(night.rmsDB - plain.rmsDB, 6, accuracy: 0.6, "quiet sound comes up by the make-up gain")
    }
}

// MARK: - Engines and menus

@MainActor
final class AudioEnhancementEngineTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func dolby(_ file: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(file)
    }

    private func hybrid(_ url: URL, events: Events) throws -> HybridEngine {
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.audioBuffers > 0 }
        return engine
    }

    func testDolbyDigitalGoesToPCMWhileASwitchIsOnAndBackWhenBothAreOff() throws {
        let events = Events()
        let e = try hybrid(dolby("dolby-ac3-51.mkv"), events: events)
        XCTAssertTrue(e.audioDecoder is DolbyPassthroughDecoder, "system decoder to begin with")
        XCTAssertTrue(e.audioPathReport.contains("system decoder"), e.audioPathReport)
        e.play()
        spin(4) { e.currentTime > 0.4 }

        e.setAudioEnhancement(night: true, dialogue: false)
        spin(4) { e.audioDecoder is AudioDecoder && e.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(e.audioDecoder is AudioDecoder, "decoded to PCM so the processing applies")
        XCTAssertTrue(e.audioPathReport.contains("decoded to PCM") && e.audioPathReport.contains("Night Mode or Dialogue Boost is on"), e.audioPathReport)
        let resumed = e.currentTime
        spin(2) { e.currentTime > resumed + 0.5 }
        XCTAssertGreaterThan(e.currentTime, resumed + 0.3, "playback continues, position kept")
        XCTAssertGreaterThanOrEqual(resumed, 0.3, "the restart did not send the position back to 0")
        XCTAssertEqual(e.diagnostics.audioStatus, "rendering")
        let st = e.statistics()
        XCTAssertTrue(st.audioNightMode?.hasPrefix("On · ") ?? false, st.audioNightMode ?? "nil")
        XCTAssertNil(st.audioDialogueBoost)

        e.setAudioEnhancement(night: true, dialogue: true)
        spin(2) { e.statistics().audioDialogueBoost?.contains("center") ?? false }
        XCTAssertEqual(e.statistics().audioDialogueBoost, "On · center +5 dB")
        XCTAssertTrue(e.audioOutputReport.contains("audio enhance: night mode: On"), e.audioOutputReport)

        e.setAudioEnhancement(night: false, dialogue: false)
        spin(4) { e.audioDecoder is DolbyPassthroughDecoder && e.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(e.audioDecoder is DolbyPassthroughDecoder, "back to the system decoder with both off")
        XCTAssertNil(e.statistics().audioNightMode)
        e.shutdown()
    }

    func testNightModeRowShowsALiveGainAndTheDecodeTestLineSaysTheSame() throws {
        let events = Events()
        let url = try AudioDynamicsTests.film()
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.delegate = events
        e.setAudioEnhancement(night: true, dialogue: true)
        e.load()
        spin(5) { e.diagnostics.audioBuffers > 0 }
        e.play()
        spin(3) { e.audioEnhancementReadout.gainDB != nil }
        let row = try XCTUnwrap(e.statistics().audioNightMode)
        XCTAssertTrue(row.hasPrefix("On · gain ") && row.hasSuffix(" dB now"), row)
        XCTAssertEqual(e.statistics().audioDialogueBoost, "On · center +5 dB")
        XCTAssertTrue(e.audioEnhancementReport.contains("night mode: \(row)"), e.audioEnhancementReport)
        e.shutdown()
    }

    func testSwitchingWithoutAudioOrBeforeLoadIsHarmless() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let events = Events()
        let silent = try Fixtures.make("enh-video-only.mkv", ["-map", "0:v", "-c:v", "mpeg4"])
        let e = try HybridEngine(url: silent, options: EngineOptions())
        e.delegate = events
        e.setAudioEnhancement(night: true, dialogue: true)   // before load
        e.load()
        spin(3) { e.diagnostics.videoFrames > 0 }
        e.setAudioEnhancement(night: false, dialogue: true)
        XCTAssertNil(e.statistics().audioNightMode)
        XCTAssertGreaterThan(e.diagnostics.videoFrames, 0)
        e.shutdown()
    }

    func testPreferencesRememberTheSwitchesGlobally() {
        let defaults = MemoryDefaults()
        let a = Preferences(defaults: defaults)
        XCTAssertFalse(a.nightMode)
        XCTAssertFalse(a.dialogueBoost)
        a.nightMode = true
        a.dialogueBoost = true
        let b = Preferences(defaults: defaults)
        XCTAssertTrue(b.nightMode)
        XCTAssertTrue(b.dialogueBoost)
    }

    func testMenuNotesAndLabels() {
        XCTAssertFalse(PlayerModel.layoutHasCenter(channels: 2, layout: "stereo"))
        XCTAssertFalse(PlayerModel.layoutHasCenter(channels: 1, layout: "mono"))
        XCTAssertFalse(PlayerModel.layoutHasCenter(channels: 3, layout: "2.1"))
        XCTAssertFalse(PlayerModel.layoutHasCenter(channels: 4, layout: "quad"))
        XCTAssertTrue(PlayerModel.layoutHasCenter(channels: 6, layout: "5.1(side)"))
        XCTAssertTrue(PlayerModel.layoutHasCenter(channels: 8, layout: "7.1"))
        XCTAssertTrue(PlayerModel.layoutHasCenter(channels: 6, layout: nil))
    }
}

extension AudioDynamicsTests {
    static func film() throws -> URL { try AudioEnhancementDecodeTests.filmFixture() }
}

// MARK: - The native engine's tap

/// The `MTAudioProcessingTap` that carries Night Mode and Dialogue Boost into AVPlayer. An AVAssetReader with the same audio mix
/// runs the very same tap on the system's decoded samples, headless, so the test proves the tap receives samples and changes them.
final class AudioDynamicsTapTests: XCTestCase {
    private func read(_ url: URL, mix box: AudioEnhancementBox?, channels: Int) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        var settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                       AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: channels]
        if channels == 6 {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A
            settings[AVChannelLayoutKey] = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        if let box { output.audioMix = await AudioDynamicsTap.makeMix(for: asset, box: box) }
        let samples = try await ReaderSupport.floatSamples(from: output, reader: reader)
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        return samples
    }

    func testTheTapReceivesSamplesAndNightModeChangesThem() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("tap-quiet.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume=0.01"], seconds: 3)   // 440 Hz at -40 dB
        let plain = try await read(url, mix: nil, channels: 2)
        let box = AudioEnhancementBox(night: true)
        let processed = try await read(url, mix: box, channels: 2)
        XCTAssertGreaterThan(plain.count, 48_000)
        XCTAssertEqual(processed.count, plain.count, "the tap does not change the length")
        let frames = plain.count / 2
        let from = frames - 48_000
        let gain = AudioDynamicsTests.level(processed, channels: 2, channel: 0, from: from, to: frames) - AudioDynamicsTests.level(plain, channels: 2, channel: 0, from: from, to: frames)
        XCTAssertEqual(gain, 6, accuracy: 0.4, "the tap raised quiet sound by the make-up gain")
        let published = try XCTUnwrap(box.readout.gainDB, "the tap reported its gain")
        XCTAssertEqual(published, 6, accuracy: 0.4)
    }

    func testBothSwitchesOffLeavesTheTapASilentPassThrough() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("tap-quiet.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume=0.01"], seconds: 3)
        let plain = try await read(url, mix: nil, channels: 2)
        let tapped = try await read(url, mix: AudioEnhancementBox(), channels: 2)
        XCTAssertEqual(tapped.map(\.bitPattern), plain.map(\.bitPattern))
    }

    func testDialogueBoostThroughTheTapRaisesOnlyTheCenter() async throws {
        let film = try AudioEnhancementDecodeTests.filmFixture()
        let url = try Fixtures.transcode(film, to: "tap-film.m4a", ["-c:a", "aac", "-b:a", "384k"])
        let plain = try await read(url, mix: nil, channels: 6)
        let box = AudioEnhancementBox(dialogue: true)
        let boosted = try await read(url, mix: box, channels: 6)
        XCTAssertEqual(boosted.count, plain.count)
        let from = Int(0.5 * 48000), to = Int(2.5 * 48000)
        let rise = AudioDynamicsTests.level(boosted, channels: 6, channel: 2, from: from, to: to) - AudioDynamicsTests.level(plain, channels: 6, channel: 2, from: from, to: to)
        XCTAssertEqual(rise, 5, accuracy: 0.2, "center +5 dB in the native engine's tap")
        // The front pair in the effects stretch (3.2 to 4.8 s) is untouched apart from the limiter (no change below the knee).
        let a = Int(3.2 * 48000), b = Int(4.8 * 48000)
        XCTAssertEqual(AudioDynamicsTests.level(boosted, channels: 6, channel: 0, from: a, to: b), AudioDynamicsTests.level(plain, channels: 6, channel: 0, from: a, to: b), accuracy: 0.05)
        XCTAssertEqual(box.readout.hadCenter, true)
    }

    func testLabelsFromTheTrackDecideWhichChannelIsTheCenter() {
        XCTAssertEqual(AudioDynamicsTap.channelLabels(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(AudioChannelRoles.coreAudio(labels: AudioDynamicsTap.channelLabels(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A)!), AudioChannelRoles(count: 6, center: 2, lfe: 3))
        XCTAssertNil(AudioChannelRoles.coreAudio(labels: AudioDynamicsTap.channelLabels(layoutTag: kAudioChannelLayoutTag_Stereo)!).center)
    }

    @MainActor
    func testNativeEngineInstallsTheMixOnlyWhileASwitchIsOn() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("tap-quiet.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume=0.01"], seconds: 3)
        let engine = NativeEngine(url: url, info: nil)
        engine.load()
        XCTAssertFalse(engine.hasEnhancementTap, "no mix while both switches are off")
        engine.setAudioEnhancement(night: true, dialogue: false)
        let deadline = Date().addingTimeInterval(5)
        while !engine.hasEnhancementTap, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(engine.hasEnhancementTap, "the tap is on the item once a switch is on")
        engine.setAudioEnhancement(night: false, dialogue: false)
        XCTAssertFalse(engine.hasEnhancementTap, "and gone again with both off")
        XCTAssertTrue(engine.audioEnhancementReport.contains("tap installed: no"))
        engine.shutdown()
    }

    @MainActor
    func testAVPlayerPlaybackRunsTheTapAndReportsItsGain() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("tap-quiet.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k", "-af", "volume=0.01"], seconds: 3)
        let engine = NativeEngine(url: url, info: nil)
        engine.setAudioEnhancement(night: true, dialogue: false)
        engine.load()
        engine.volume = 0
        engine.play()
        let deadline = Date().addingTimeInterval(8)
        while engine.audioEnhancementReadout.gainDB == nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        let gain = engine.audioEnhancementReadout.gainDB
        engine.shutdown()
        XCTAssertNotNil(gain, "AVPlayer ran the tap while playing")
        if let gain { XCTAssertEqual(gain, 6, accuracy: 0.6) }
    }
}
