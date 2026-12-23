import Foundation
import os

// Audio effects: a manual Compressor, a Stereo Widener, Headphone Crossfeed and Karaoke (center cut). They are stages of the same audio
// chain as the equalizer (AudioStage.swift) and obey the same rules on the audio thread: no allocation and no waiting, and an effect that
// is off costs nothing (the buffer is not touched; an effect that was just switched off fades out over a few milliseconds first, so
// nothing clicks). All the memory is made when the stage is made for a stream format.
//
// Order inside the chain: stereo mode → equalizer → Karaoke → Stereo Widener → Crossfeed → normalization → Compressor → dialogue
// boost → Night Mode → volume boost → limiter. Left/right pairs come from the layout (AudioChannelRoles.pairs), so a 5.1 or 7.1
// source is handled pair by pair and its low-frequency channel is left alone; a mono source has no pair and these effects pass it
// through unchanged (the Compressor works on any layout).

// MARK: - What the viewer chose

/// The manual compressor's settings. The ranges are enforced by `sanitized` (also for values read back from a hand-edited file).
struct CompressorSettings: Codable, Equatable, Sendable {
    static let thresholdRange = -60.0...0.0
    static let ratioRange = 1.0...20.0
    static let attackRange = 0.1...200.0
    static let releaseRange = 10.0...2000.0
    static let makeupRange = 0.0...24.0

    var enabled = false
    var thresholdDB = -20.0
    var ratio = 3.0
    var attackMS = 15.0
    var releaseMS = 250.0
    var makeupDB = 3.0

    init(enabled: Bool = false, thresholdDB: Double = -20, ratio: Double = 3, attackMS: Double = 15, releaseMS: Double = 250, makeupDB: Double = 3) {
        self.enabled = enabled
        self.thresholdDB = thresholdDB
        self.ratio = ratio
        self.attackMS = attackMS
        self.releaseMS = releaseMS
        self.makeupDB = makeupDB
        self = sanitized
    }

    /// Every value inside its range; a value that is not a number falls back to the default for that field.
    var sanitized: CompressorSettings {
        func fix(_ v: Double, _ r: ClosedRange<Double>, _ fallback: Double) -> Double { v.isNaN ? fallback : min(max(v, r.lowerBound), r.upperBound) }
        var c = self
        c.thresholdDB = fix(thresholdDB, Self.thresholdRange, -20)
        c.ratio = fix(ratio, Self.ratioRange, 3)
        c.attackMS = fix(attackMS, Self.attackRange, 15)
        c.releaseMS = fix(releaseMS, Self.releaseRange, 250)
        c.makeupDB = fix(makeupDB, Self.makeupRange, 3)
        return c
    }

    func switched(_ on: Bool) -> CompressorSettings { var c = self; c.enabled = on; return c }
}

/// Ready-made compressor settings, in the order of the menu.
enum CompressorPreset: String, CaseIterable, Sendable {
    case gentle, dialogue, strong, tight

    var title: String {
        switch self {
        case .gentle: "Gentle"
        case .dialogue: "Dialogue"
        case .strong: "Strong"
        case .tight: "Tight"
        }
    }

    /// One plain sentence for the Settings footer and the menu help.
    var explanation: String {
        switch self {
        case .gentle: "Evens out small swings, 2 to 1"
        case .dialogue: "Brings quiet speech up against loud effects, 3 to 1"
        case .strong: "Heavy leveling for late-night or noisy rooms, 4 to 1"
        case .tight: "Fast and firm against sudden peaks, 8 to 1"
        }
    }

    var settings: CompressorSettings {
        switch self {
        case .gentle: CompressorSettings(enabled: true, thresholdDB: -18, ratio: 2, attackMS: 25, releaseMS: 300, makeupDB: 2)
        case .dialogue: CompressorSettings(enabled: true, thresholdDB: -24, ratio: 3, attackMS: 10, releaseMS: 200, makeupDB: 6)
        case .strong: CompressorSettings(enabled: true, thresholdDB: -30, ratio: 4, attackMS: 5, releaseMS: 150, makeupDB: 9)
        case .tight: CompressorSettings(enabled: true, thresholdDB: -14, ratio: 8, attackMS: 1, releaseMS: 100, makeupDB: 4)
        }
    }

    /// The preset these settings equal (the on/off state is not part of the match), nil for a custom setting.
    static func matching(_ c: CompressorSettings) -> CompressorPreset? {
        allCases.first { $0.settings.switched(false) == c.switched(false) }
    }
}

/// Stereo Widener strength: the side signal (what differs between left and right) is multiplied, the middle is left alone.
enum StereoWidth: String, CaseIterable, Codable, Sendable {
    case off, subtle, wide, extraWide

    var title: String {
        switch self {
        case .off: "Off"
        case .subtle: "Subtle"
        case .wide: "Wide"
        case .extraWide: "Extra Wide"
        }
    }

    /// Side gain (1 = unchanged).
    var factor: Float {
        switch self {
        case .off: 1
        case .subtle: 1.3
        case .wide: 1.7
        case .extraWide: 2.2
        }
    }
}

/// Headphone Crossfeed strength: each ear also gets the other channel, darker (low-passed), a little later and quieter, like speakers in a room.
enum CrossfeedLevel: String, CaseIterable, Codable, Sendable {
    case off, light, natural, strong

    var title: String {
        switch self {
        case .off: "Off"
        case .light: "Light"
        case .natural: "Natural"
        case .strong: "Strong"
        }
    }

    /// How far below the direct sound the low frequencies of the other channel arrive, dB.
    var feedDB: Float {
        switch self {
        case .off: -100
        case .light: -10
        case .natural: -6.5
        case .strong: -4.5
        }
    }
}

/// Karaoke (center cut) strength: how much of what sits dead center (usually the singer) is taken out. Bass below 150 Hz is kept.
enum KaraokeAmount: String, CaseIterable, Codable, Sendable {
    case off, soft, full

    var title: String {
        switch self {
        case .off: "Off"
        case .soft: "Soft"
        case .full: "Full"
        }
    }

    var amount: Float {
        switch self {
        case .off: 0
        case .soft: 0.6
        case .full: 1
        }
    }
}

/// All four effects. Everything is off by default; this is what is kept in the defaults and shared by every window.
struct AudioEffectsSettings: Codable, Equatable, Sendable {
    var compressor = CompressorSettings()
    var widener = StereoWidth.off
    var crossfeed = CrossfeedLevel.off
    var karaoke = KaraokeAmount.off

    init(compressor: CompressorSettings = CompressorSettings(), widener: StereoWidth = .off, crossfeed: CrossfeedLevel = .off, karaoke: KaraokeAmount = .off) {
        self.compressor = compressor.sanitized
        self.widener = widener
        self.crossfeed = crossfeed
        self.karaoke = karaoke
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        compressor = ((try? c.decode(CompressorSettings.self, forKey: .compressor)) ?? CompressorSettings()).sanitized
        widener = (try? c.decode(StereoWidth.self, forKey: .widener)) ?? .off
        crossfeed = (try? c.decode(CrossfeedLevel.self, forKey: .crossfeed)) ?? .off
        karaoke = (try? c.decode(KaraokeAmount.self, forKey: .karaoke)) ?? .off
    }

    private enum Keys: String, CodingKey { case compressor, widener, crossfeed, karaoke }

    /// Whether anything is switched on.
    var anyOn: Bool { compressor.enabled || widener != .off || crossfeed != .off || karaoke != .off }
}

extension AudioSettings {
    /// Audio ▸ Effects ▸ Reset Effects: everything off, the compressor back to its starting values.
    func resetEffects() { effects = AudioEffectsSettings() }
}

// MARK: - Shared controls

/// The effects' settings as plain numbers for the audio thread, exactly like `AudioStageControls`: the main thread sets them under a lock,
/// the audio thread only tries the lock and keeps what it had when it is busy.
final class AudioEffectsControls: @unchecked Sendable {
    struct State: Equatable, Sendable {
        var compressorOn = false
        var threshold: Float = -20
        var ratio: Float = 3
        var attackMS: Float = 15
        var releaseMS: Float = 250
        var makeup: Float = 3
        var width: Float = 1
        var feedOn = false
        var feedDB: Float = -6.5
        var karaoke: Float = 0

        var anyOn: Bool { compressorOn || width != 1 || feedOn || karaoke != 0 }
    }

    /// What the effects are doing now, for the statistics row.
    struct Live: Equatable {
        /// Gain reduction of the latest buffer's end in dB (0 or positive); nil while the compressor is off.
        var reductionDB: Float?
        var running = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let live = OSAllocatedUnfairLock(initialState: Live())

    var snapshot: State { state.withLock { $0 } }
    var isActive: Bool { state.withLock { $0.anyOn } }
    var liveReadout: Live { live.withLock { $0 } }

    /// Main thread. Returns true when something changed (the caller then replaces the sound already queued).
    @discardableResult
    func apply(_ settings: AudioEffectsSettings, passThrough: Bool) -> Bool {
        let s = Self.state(for: settings, passThrough: passThrough)
        return state.withLock { current in
            guard current != s else { return false }
            current = s
            return true
        }
    }

    static func state(for settings: AudioEffectsSettings, passThrough: Bool) -> State {
        var s = State()
        if !passThrough {
            let c = settings.compressor.sanitized
            s.compressorOn = c.enabled && c.ratio > 1
            s.threshold = Float(c.thresholdDB); s.ratio = Float(c.ratio); s.attackMS = Float(c.attackMS)
            s.releaseMS = Float(c.releaseMS); s.makeup = Float(c.makeupDB)
            s.width = settings.widener.factor
            s.feedOn = settings.crossfeed != .off
            s.feedDB = settings.crossfeed.feedDB
            s.karaoke = settings.karaoke.amount
        }
        return s
    }

    /// Audio thread: the current state, or nil when the main thread holds the lock this instant.
    @inline(__always) func trySnapshot() -> State? { state.withLockIfAvailable { $0 } }
    func publishLive(_ value: Live) { _ = live.withLockIfAvailable { $0 = value } }
}

// MARK: - The processor

/// One stream format's effects: filter memory and smoothing state, all allocated up front.
final class AudioEffectsProcessor {
    private let sampleRate: Double
    private let roles: AudioChannelRoles
    private let controls: AudioEffectsControls
    private var params = AudioEffectsControls.State()

    // Ramps (per sample steps for a 10 ms fade)
    private let rampStep: Float

    // Karaoke
    private var karaokeNow: Float = 0
    private var kLow0 = Biquad2()
    private var kLow1 = Biquad2()
    private let kCoefficients: (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)

    // Widener
    private var widthNow: Float = 1

    // Crossfeed
    private var feedMix: Float = 0
    /// Karaoke's and Crossfeed's filter memory holds sound until they are fully off; then it is cleared once, so switching one back on starts from silence.
    private var karaokeDirty = false
    private var feedDirty = false
    private var feedGain: Float = 0.47
    private let pairCount: Int
    private let delayLength: Int
    private static let delayCapacity = 128
    private let delayLines: UnsafeMutablePointer<Float>   // pairCount * 2 lines
    private let lowPass: UnsafeMutablePointer<Float>      // pairCount * 2 one-pole states
    private var delayPosition = 0
    private let lowPassCoefficient: Float

    // Compressor
    private var compressorMix: Float = 0
    private var reduction: Float = 0
    /// Peak envelope: follows a peak at once and lets go over 2 ms, so a steady tone reads as its peak and not as its ripple.
    private var envelope: Float = 0
    private let envelopeDecay: Float
    private var attackCoefficient: Float = 0
    private var releaseCoefficient: Float = 0
    private var coefficientKey = SIMD2<Float>(-1, -1)

    private(set) var isRunning = false

    /// Whether any effect has something to do right now (switched on, or still fading out).
    var needsWork: Bool { params.anyOn || isRunning }

    init(sampleRate: Double, roles: AudioChannelRoles, controls: AudioEffectsControls) {
        self.sampleRate = max(sampleRate, 1000)
        self.roles = roles
        self.controls = controls
        rampStep = Float(1 / max(0.01 * self.sampleRate, 1))
        pairCount = roles.pairs.count
        delayLength = min(max(Int((0.0003 * self.sampleRate).rounded()), 1), Self.delayCapacity - 1)
        delayLines = .allocate(capacity: max(pairCount * 2 * Self.delayCapacity, 1))
        delayLines.initialize(repeating: 0, count: max(pairCount * 2 * Self.delayCapacity, 1))
        lowPass = .allocate(capacity: max(pairCount * 2, 1))
        lowPass.initialize(repeating: 0, count: max(pairCount * 2, 1))
        lowPassCoefficient = Float(exp(-2 * Double.pi * 700 / self.sampleRate))
        envelopeDecay = Float(exp(-1 / max(0.002 * self.sampleRate, 1)))
        kCoefficients = Biquad2.lowPass(frequency: 150, sampleRate: self.sampleRate)
    }

    deinit {
        delayLines.deallocate()
        lowPass.deallocate()
    }

    /// A seek or a gap: filter memory and the detector start over.
    func reset() {
        delayLines.update(repeating: 0, count: max(pairCount * 2 * Self.delayCapacity, 1))
        lowPass.update(repeating: 0, count: max(pairCount * 2, 1))
        kLow0 = Biquad2(); kLow1 = Biquad2()
        reduction = 0
        envelope = 0
    }

    /// Takes the newest settings (audio thread, once per buffer).
    func refresh() {
        guard let fresh = controls.trySnapshot() else { return }
        params = fresh
        if coefficientKey != SIMD2(fresh.attackMS, fresh.releaseMS) {
            coefficientKey = SIMD2(fresh.attackMS, fresh.releaseMS)
            attackCoefficient = Float(exp(-1 / max(Double(fresh.attackMS) * 0.001 * sampleRate, 1)))
            releaseCoefficient = Float(exp(-1 / max(Double(fresh.releaseMS) * 0.001 * sampleRate, 1)))
        }
        // Switched off, the level stays as it was while the crossfeed fades out (the off setting's level is -100 dB, which would make the fade a click).
        if fresh.feedOn { feedGain = Float(pow(10, Double(fresh.feedDB) / 20)) }
    }

    // MARK: Spatial effects (Karaoke, Widener, Crossfeed)

    /// `samples[c]` is the first sample of channel c, `frameStride` the distance between frames.
    func processSpatial(_ samples: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frames: Int, frameStride: Int) {
        let karaokeWanted = params.karaoke, widthWanted = params.width
        let feedWanted: Float = params.feedOn ? 1 : 0
        if karaokeNow == 0, karaokeWanted == 0, karaokeDirty { kLow0 = Biquad2(); kLow1 = Biquad2(); karaokeDirty = false }
        if feedMix == 0, feedWanted == 0, feedDirty {
            delayLines.update(repeating: 0, count: max(pairCount * 2 * Self.delayCapacity, 1))
            lowPass.update(repeating: 0, count: max(pairCount * 2, 1))
            feedDirty = false
        }
        let idle = karaokeNow == 0 && karaokeWanted == 0 && widthNow == 1 && widthWanted == 1 && feedMix == 0 && feedWanted == 0
        guard !idle, pairCount > 0 else {
            // Nothing to do (or no pair to work on): a mono source keeps its sound as it is.
            karaokeNow = karaokeWanted; widthNow = widthWanted; feedMix = feedWanted
            return
        }
        let front = roles.pairs[0]
        let step = rampStep
        for f in 0..<frames {
            let at = f * frameStride
            karaokeNow = Self.approach(karaokeNow, karaokeWanted, step)
            widthNow = Self.approach(widthNow, widthWanted, step * 2)
            feedMix = Self.approach(feedMix, feedWanted, step)
            // Karaoke: only the front pair (the singer sits in the front) and the center channel.
            if karaokeNow > 0 {
                karaokeDirty = true
                let l = Self.sane(samples[front.left][at]), r = Self.sane(samples[front.right][at])
                let mid = (l + r) * 0.5, side = (l - r) * 0.5
                let low = Float(kLow1.run(kLow0.run(Double(mid), kCoefficients), kCoefficients))
                let kept = low + (1 - karaokeNow) * (mid - low)
                samples[front.left][at] = kept + side
                samples[front.right][at] = kept - side
                if let c = roles.center { samples[c][at] *= 1 - karaokeNow }
            }
            // Widener: the side signal of every pair.
            if widthNow != 1 {
                for pair in roles.pairs {
                    let l = Self.sane(samples[pair.left][at]), r = Self.sane(samples[pair.right][at])
                    let mid = (l + r) * 0.5, side = (l - r) * 0.5 * widthNow
                    samples[pair.left][at] = mid + side
                    samples[pair.right][at] = mid - side
                }
            }
            // Crossfeed: each ear gets the other channel through a low-pass and a short delay.
            if feedMix > 0 {
                feedDirty = true
                let norm = 1 / (1 + feedGain)
                let write = delayPosition
                let read = (delayPosition + Self.delayCapacity - delayLength) % Self.delayCapacity
                for (p, pair) in roles.pairs.enumerated() {
                    let l = Self.sane(samples[pair.left][at]), r = Self.sane(samples[pair.right][at])
                    let a = lowPass + p * 2, ring = delayLines + p * 2 * Self.delayCapacity
                    // One-pole low-pass of each channel, then the delayed copy goes to the opposite ear.
                    a[0] = l * (1 - lowPassCoefficient) + a[0] * lowPassCoefficient
                    a[1] = r * (1 - lowPassCoefficient) + a[1] * lowPassCoefficient
                    ring[write] = a[0]
                    ring[Self.delayCapacity + write] = a[1]
                    let lFeed = ring[Self.delayCapacity + read], rFeed = ring[read]
                    let wetL = (l + feedGain * lFeed) * norm, wetR = (r + feedGain * rFeed) * norm
                    samples[pair.left][at] = l + (wetL - l) * feedMix
                    samples[pair.right][at] = r + (wetR - r) * feedMix
                }
                delayPosition = (delayPosition + 1) % Self.delayCapacity
            }
        }
    }

    // MARK: Compressor

    /// Feed-forward compressor with one gain for all channels (so the stereo image stays put), a 6 dB soft knee, and a detector that
    /// ignores the low-frequency channel. Switching it on or off fades the effect in or out over 10 ms.
    func processCompressor(_ samples: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frames: Int, frameStride: Int) {
        let wanted: Float = params.compressorOn ? 1 : 0
        if compressorMix == 0 && wanted == 0 { reduction = 0; envelope = 0; return }
        let count = roles.count
        let lfe = roles.lfe ?? -1
        let threshold = params.threshold, slope = 1 - 1 / max(params.ratio, 1), makeup = params.makeup
        let knee: Float = 6
        for f in 0..<frames {
            let at = f * frameStride
            compressorMix = Self.approach(compressorMix, wanted, rampStep)
            var peak: Float = 0
            for c in 0..<count where c != lfe { let a = abs(samples[c][at]); if a.isFinite { peak = max(peak, a) } }
            envelope = peak >= envelope ? peak : peak + envelopeDecay * (envelope - peak)
            let level: Float = envelope > 1e-9 ? 20 * log10f(envelope) : -180
            let over = level - threshold
            let target: Float
            if 2 * over < -knee { target = 0 }
            else if 2 * abs(over) <= knee { let x = over + knee / 2; target = slope * x * x / (2 * knee) }
            else { target = slope * over }
            let coefficient = target > reduction ? attackCoefficient : releaseCoefficient
            reduction = target + coefficient * (reduction - target)
            let gainDB = compressorMix * (makeup - reduction)
            let gain = expf(gainDB * 0.11512925)
            for c in 0..<count { samples[c][at] *= gain }
        }
        if compressorMix == 0 { reduction = 0 }
    }

    /// Updates the "is anything still running" flag and the readout; call once per buffer after both processing steps.
    func finishBuffer() {
        isRunning = karaokeNow != 0 || widthNow != 1 || feedMix != 0 || compressorMix != 0
        controls.publishLive(AudioEffectsControls.Live(reductionDB: params.compressorOn ? reduction : nil, running: params.anyOn || isRunning))
    }

    /// A sample that is not a number or not finite would stay in a filter's memory for good; it counts as silence here.
    @inline(__always) private static func sane(_ x: Float) -> Float { x.isFinite ? x : 0 }

    @inline(__always) private static func approach(_ value: Float, _ target: Float, _ step: Float) -> Float {
        if value == target { return value }
        return abs(target - value) <= step ? target : value + (target > value ? step : -step)
    }
}

/// A second-order low-pass in transposed direct form II (Double state), used by Karaoke to keep the bass.
struct Biquad2 {
    var z1 = 0.0, z2 = 0.0

    static func lowPass(frequency: Double, sampleRate: Double) -> (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        let w0 = 2 * Double.pi * min(frequency, sampleRate * 0.45) / sampleRate
        let alpha = sin(w0) / (2 * 0.7071067811865476), c = cos(w0)
        let a0 = 1 + alpha
        return ((1 - c) / 2 / a0, (1 - c) / a0, (1 - c) / 2 / a0, -2 * c / a0, (1 - alpha) / a0)
    }

    @inline(__always) mutating func run(_ x: Double, _ k: (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)) -> Double {
        let y = k.b0 * x + z1
        z1 = k.b1 * x - k.a1 * y + z2
        z2 = k.b2 * x - k.a2 * y
        return y
    }
}
