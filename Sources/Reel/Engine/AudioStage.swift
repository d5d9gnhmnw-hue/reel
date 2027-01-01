import Accelerate
import Foundation
import os

// The audio stage: everything Reel does to decoded sound before it leaves for the speakers, in one place both engines use
// (the extended engine on its decoded PCM, the native engine inside an MTAudioProcessingTap).
//
// Order of work for every buffer:
//   1. stereo mode          (mono, left only, right only, swap; centers and the low-frequency channel untouched)
//   2. equalizer + preamp   (ten peaking filters; the low-frequency channel is not filtered)
//   3. normalization gain   (one slowly moving gain toward the target loudness)
//   4. dialogue boost       (the center channel)           \
//   5. night mode compressor                                 > AudioDynamics, unchanged
//   6. volume boost (above 100 %)                          /
//   7. limiter              (nothing leaves above full scale)
// Audio Effects (AudioEffects.swift) sit inside this order: stereo widener, crossfeed and karaoke right after the equalizer (they act on the
// left/right pairs they find, so they see the stereo a downmix made), and the manual compressor after normalization, before the limiter.
// A downmix (Audio ▸ Downmix) happens earlier still, in the decoder's resampler, so effects always act on the folded sound when one is chosen.
// With everything off the samples are not touched at all (bit-identical).

// MARK: - Channel roles

/// A left/right pair of channels (front, surround, back, ...), by position in the frame.
struct ChannelPair: Equatable {
    var left: Int
    var right: Int
}

extension AudioChannelRoles {
    /// Left/right pairs from FFmpeg's channel mask bits: FL/FR, BL/BR, FLC/FRC, SL/SR.
    static func pairs(mask: UInt64) -> [ChannelPair] {
        func index(of bit: UInt64) -> Int? {
            guard mask & (1 << bit) != 0 else { return nil }
            return (mask & ((1 << bit) - 1)).nonzeroBitCount
        }
        return [(0, 1), (4, 5), (6, 7), (9, 10)].compactMap { l, r in
            guard let li = index(of: UInt64(l)), let ri = index(of: UInt64(r)) else { return nil }
            return ChannelPair(left: li, right: ri)
        }
    }

    /// CoreAudio labels: Left 1 / Right 2, Left Surround 5 / Right Surround 6, Left Center 7 / Right Center 8,
    /// Left Surround Direct 10 / Right 11, Top Front Left 13 / Right 15, Top Back Left 16 / Right 18, Rear Surround Left 33 / Right 34 (the back pair of 7.1).
    static func pairs(labels: [Int]) -> [ChannelPair] {
        [(1, 2), (5, 6), (7, 8), (10, 11), (13, 15), (16, 18), (33, 34)].compactMap { l, r in
            guard let li = labels.firstIndex(of: l), let ri = labels.firstIndex(of: r) else { return nil }
            return ChannelPair(left: li, right: ri)
        }
    }

    /// Channels that count 1.41 (+1.5 dB) in a loudness measurement: surrounds and the back (ITU-R BS.1770 weights).
    static func surrounds(mask: UInt64, channels: Int) -> [Int] {
        [4, 5, 8, 9, 10].compactMap { bit in
            guard mask & (1 << UInt64(bit)) != 0 else { return nil }
            return (mask & ((1 << UInt64(bit)) - 1)).nonzeroBitCount
        }
    }

    static func surrounds(labels: [Int]) -> [Int] {
        labels.enumerated().compactMap { [5, 6, 9, 10, 11, 33, 34].contains($0.element) ? $0.offset : nil }
    }

    /// Roles with pairs and surrounds filled in, for FFmpeg's channel order.
    static func full(mask: UInt64, channels: Int) -> AudioChannelRoles {
        var roles = AudioChannelRoles.ffmpeg(mask: mask, channels: channels)
        if channels >= 3, mask != 0 {
            roles.pairs = pairs(mask: mask)
            roles.surrounds = surrounds(mask: mask, channels: channels)
        } else if channels >= 2 {
            roles.pairs = [ChannelPair(left: 0, right: 1)]
        }
        return roles
    }

    /// Roles with pairs and surrounds filled in, for CoreAudio labels in channel order.
    static func full(labels: [Int]) -> AudioChannelRoles {
        var roles = AudioChannelRoles.coreAudio(labels: labels)
        if labels.count >= 3 {
            roles.pairs = pairs(labels: labels)
            roles.surrounds = surrounds(labels: labels)
        } else if labels.count == 2 {
            roles.pairs = [ChannelPair(left: 0, right: 1)]
        }
        return roles
    }

    /// A layout nobody described (MPEG order): L R, L R C, ... 5.0 = L R C Ls Rs, 5.1 = L R C LFE Ls Rs, 7.1 adds Lb Rb.
    static func mpegOrder(count: Int) -> AudioChannelRoles {
        var roles = AudioChannelRoles(count: count, center: count >= 5 ? 2 : nil, lfe: count >= 6 ? 3 : nil)
        if count >= 2 { roles.pairs = [ChannelPair(left: 0, right: 1)] }
        if count == 5 { roles.pairs.append(ChannelPair(left: 3, right: 4)); roles.surrounds = [3, 4] }
        if count >= 6 { roles.pairs.append(ChannelPair(left: 4, right: 5)); roles.surrounds = [4, 5] }
        if count >= 8 { roles.pairs.append(ChannelPair(left: 6, right: 7)); roles.surrounds = [4, 5, 6, 7] }
        return roles
    }
}

// MARK: - Stereo mode

/// Audio ▸ Stereo Mode. For stereo sources the four modes are the textbook ones. For surround sources each mode acts on every left/right
/// pair of the layout (front, side, back and the like) and leaves the center, the back center and the low-frequency channel as they
/// are: Mono makes each pair carry the average of its two sides, Left Only and Right Only repeat one side on both, Swap exchanges the two.
enum StereoMode: String, CaseIterable, Codable, Sendable {
    case stereo, mono, left, right, swap

    var title: String {
        switch self {
        case .stereo: "Stereo"
        case .mono: "Mono"
        case .left: "Left Only"
        case .right: "Right Only"
        case .swap: "Swap Left and Right"
        }
    }

    /// What one pair of samples becomes.
    @inline(__always) func apply(_ l: Float, _ r: Float) -> (Float, Float) {
        switch self {
        case .stereo: return (l, r)
        case .mono: let m = (l + r) * 0.5; return (m, m)
        case .left: return (l, l)
        case .right: return (r, r)
        case .swap: return (r, l)
        }
    }
}

// MARK: - Equalizer

/// The curve the equalizer draws: ten gains in dB and the preamp.
struct EqualizerCurve: Equatable, Codable, Sendable {
    static let bandCount = 10
    /// Octave-spaced centers; the labels read 31, 62, 125, 250, 500, 1k, 2k, 4k, 8k, 16k.
    static let frequencies: [Double] = [31.25, 62.5, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let labels = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    static let gainRange = -12.0...12.0
    static let preampRange = -12.0...12.0
    /// One octave wide bands.
    static let q = 1.4142135623730951

    var enabled = false
    var preampDB = 0.0
    var gains: [Double] = Array(repeating: 0, count: bandCount)

    static let flat = EqualizerCurve()

    init(enabled: Bool = false, preampDB: Double = 0, gains: [Double] = Array(repeating: 0, count: bandCount)) {
        self.enabled = enabled
        self.preampDB = Self.clamp(preampDB, Self.preampRange)
        var g = gains
        if g.count < Self.bandCount { g += Array(repeating: 0, count: Self.bandCount - g.count) }
        self.gains = g.prefix(Self.bandCount).map { Self.clamp($0, Self.gainRange) }
    }

    static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : 0
    }

    var isFlat: Bool { preampDB == 0 && gains.allSatisfy { $0 == 0 } }
    /// Whether the stage has anything to do for this curve.
    var isActive: Bool { enabled && !isFlat }

    /// Same curve with a new on/off state.
    func switched(_ on: Bool) -> EqualizerCurve { var c = self; c.enabled = on; return c }

    /// The magnitude response in dB of the cascade at `frequency` for `sampleRate` (the reference the tests compare the real filter to).
    func response(at frequency: Double, sampleRate: Double) -> Double {
        var total = preampDB
        for band in 0..<Self.bandCount {
            guard let c = Biquad.peaking(frequency: Self.frequencies[band], gainDB: gains[band], q: Self.q, sampleRate: sampleRate) else { continue }
            total += c.magnitudeDB(at: frequency, sampleRate: sampleRate)
        }
        return total
    }
}

/// One second-order section, normalized so a0 = 1 (RBJ audio EQ cookbook).
struct Biquad: Equatable {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    static let identity = Biquad()

    /// A peaking filter; nil when the center is too close to the Nyquist frequency for the formula to hold (the band is left out).
    static func peaking(frequency: Double, gainDB: Double, q: Double, sampleRate: Double) -> Biquad? {
        guard frequency < sampleRate * 0.47, sampleRate > 0 else { return nil }
        if gainDB == 0 { return .identity }
        let a = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosw = cos(w0)
        let a0 = 1 + alpha / a
        return Biquad(b0: (1 + alpha * a) / a0, b1: (-2 * cosw) / a0, b2: (1 - alpha * a) / a0, a1: (-2 * cosw) / a0, a2: (1 - alpha / a) / a0)
    }

    func magnitudeDB(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2)
        let dr = 1 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
        return 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
    }
}

/// Presets: the twelve built in, in the order of the pop-up menu.
enum EqualizerPreset: String, CaseIterable, Sendable {
    case flat, bassBoost, bassReducer, trebleBoost, vocal, loudness, smallSpeakers, headphones, classical, rock, electronic, lateNight

    var title: String {
        switch self {
        case .flat: "Flat"
        case .bassBoost: "Bass Boost"
        case .bassReducer: "Bass Reducer"
        case .trebleBoost: "Treble Boost"
        case .vocal: "Vocal"
        case .loudness: "Loudness"
        case .smallSpeakers: "Small Speakers"
        case .headphones: "Headphones"
        case .classical: "Classical"
        case .rock: "Rock"
        case .electronic: "Electronic"
        case .lateNight: "Late Night"
        }
    }

    /// Gains for 31 Hz … 16 kHz and the preamp (a boost keeps headroom with a lower preamp; the limiter catches the rest).
    var curve: EqualizerCurve {
        let g: [Double]
        var pre = 0.0
        switch self {
        case .flat: g = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .bassBoost: g = [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]; pre = -4
        case .bassReducer: g = [-6, -5, -4, -2, 0, 0, 0, 0, 0, 0]
        case .trebleBoost: g = [0, 0, 0, 0, 0, 1, 3, 5, 6, 6]; pre = -5
        case .vocal: g = [-3, -3, -2, 0, 2, 4, 4, 3, 1, 0]; pre = -3
        case .loudness: g = [5, 4, 2, 0, -1, -1, 0, 2, 4, 5]; pre = -5
        case .smallSpeakers: g = [5, 5, 4, 3, 2, 0, 0, 0, 0, 0]; pre = -4
        case .headphones: g = [3, 4, 2, 0, -1, 0, 1, 3, 4, 4]; pre = -4
        case .classical: g = [0, 0, 0, 0, 0, 0, -2, -2, -2, -4]
        case .rock: g = [4, 3, 2, 0, -1, -1, 1, 3, 4, 4]; pre = -4
        case .electronic: g = [5, 4, 1, 0, -2, 2, 1, 1, 4, 5]; pre = -4
        case .lateNight: g = [-2, -1, 0, 0, 1, 2, 2, 1, 0, -2]; pre = -1
        }
        return EqualizerCurve(enabled: true, preampDB: pre, gains: g)
    }

    /// The preset a curve matches exactly (its on/off state is not part of the match), nil for a custom curve.
    static func matching(_ curve: EqualizerCurve) -> EqualizerPreset? {
        allCases.first { $0.curve.switched(false) == curve.switched(false) }
    }
}

/// An equalizer curve the viewer saved under a name.
struct SavedEqualizerPreset: Codable, Equatable, Identifiable, Sendable {
    var name: String
    var curve: EqualizerCurve
    var id: String { name }
}

// MARK: - Shared controls

/// The audio stage's settings, shared between the thread that changes them (main) and the audio thread that reads them for each
/// buffer. The audio thread only ever TRIES the lock and keeps what it had when the lock is busy, so it never waits and never
/// allocates (the state is plain numbers: no arrays, no strings).
final class AudioStageControls: @unchecked Sendable {
    struct State: Equatable, Sendable {
        var stereoMode = StereoMode.stereo
        var eqEnabled = false
        var preampDB: Float = 0
        /// Band gains in dB in lanes 0..<10.
        var gains = SIMD16<Float>(repeating: 0)
        /// Normalization: the gain in dB toward which the stage moves (nil: no value yet or the switch is off).
        var normalizeOn = false
        var normalizeHasGain = false
        var normalizeGainDB: Float = 0
        /// Pass-through in force for the playing track: every stage stays out of the way.
        var passThrough = false
        /// Counts changes that need the already queued sound to be replaced (the extended engine decodes ahead).
        var revision = 0

        var eqActive: Bool { eqEnabled && (preampDB != 0 || gains != SIMD16<Float>(repeating: 0)) }
        /// Whether the stage must see the samples at all.
        var needsProcessing: Bool { !passThrough && (stereoMode != .stereo || eqActive || normalizeOn) }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Loudness blocks measured on the audio thread for the normalization controller (drained from the main thread).
    let loudnessBlocks = LoudnessBlockRing()
    /// Compressor, Stereo Widener, Crossfeed and Karaoke: their own settings and readout (AudioEffects.swift).
    let effects = AudioEffectsControls()
    /// What is playing at the output now, for the statistics row (written by the audio thread when it can, read by the main thread).
    private let live = OSAllocatedUnfairLock(initialState: Live())
    /// The output device the players should use (nil = system default). Set by the main thread, read when a renderer is made.
    private let device = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// The extended engine's debounce for restarting its audio after a change (main thread only).
    var pendingRestart: DispatchWorkItem?

    struct Live: Equatable {
        var normalizeAppliedDB: Float?
        var eqRunning = false
        var stereoMode = StereoMode.stereo
    }

    // Main thread

    /// The normalization gain the sound has reached, so that a stage made again for the same track (a seek, an equalizer change)
    /// goes on from it instead of from 0 dB.
    struct Reached { var gainDB: Double; var started: Bool; var first: Bool }
    private let reached = OSAllocatedUnfairLock<Reached?>(initialState: nil)
    var reachedNormalization: Reached? { reached.withLock { $0 } }
    func noteReached(_ value: Reached) { _ = reached.withLockIfAvailable { $0 = value } }
    /// Another track has its own level: it starts from 0 dB.
    func forgetReachedNormalization() { reached.withLock { $0 = nil } }

    /// Tests: runs `body` while this thread holds the lock, so it can show the audio thread's try failing without waiting.
    func holdForTesting(_ body: () -> Void) { state.withLock { _ in body() } }

    var snapshot: State { state.withLock { $0 } }
    var isActive: Bool { state.withLock { $0.needsProcessing } || effects.isActive }
    var passThrough: Bool { state.withLock { $0.passThrough } }
    var stereoMode: StereoMode { state.withLock { $0.stereoMode } }
    var outputDeviceUID: String? {
        get { device.withLock { $0 } }
        set { device.withLock { $0 = newValue } }
    }

    /// Returns true when the change affects the sound (the caller then replaces what is already queued).
    @discardableResult
    func apply(stereoMode: StereoMode, equalizer: EqualizerCurve, normalize: Bool, passThrough: Bool) -> Bool {
        state.withLock { s in
            var changed = false
            func set<T: Equatable>(_ keyPath: WritableKeyPath<State, T>, _ value: T) { if s[keyPath: keyPath] != value { s[keyPath: keyPath] = value; changed = true } }
            set(\.stereoMode, stereoMode)
            set(\.eqEnabled, equalizer.enabled)
            set(\.preampDB, Float(equalizer.preampDB))
            var lanes = SIMD16<Float>(repeating: 0)
            for i in 0..<EqualizerCurve.bandCount { lanes[i] = Float(equalizer.gains[i]) }
            set(\.gains, lanes)
            set(\.normalizeOn, normalize)
            set(\.passThrough, passThrough)
            if !normalize, s.normalizeHasGain { s.normalizeHasGain = false; changed = true }
            if changed { s.revision += 1 }
            return changed
        }
    }

    /// The gain the normalization moves toward (dB), or nil to drop back to no gain.
    func setNormalization(gainDB: Double?) {
        state.withLock { s in
            if let gainDB, gainDB.isFinite { s.normalizeHasGain = true; s.normalizeGainDB = Float(gainDB) } else { s.normalizeHasGain = false }
        }
    }

    var liveReadout: Live { live.withLock { $0 } }

    // Audio thread

    /// The current state, or nil when the main thread holds the lock this instant (the caller then keeps what it had).
    @inline(__always) func trySnapshot() -> State? { state.withLockIfAvailable { $0 } }

    func publishLive(_ value: Live) { _ = live.withLockIfAvailable { $0 = value } }
}

/// Loudness blocks (one per 100 ms hop, each over the last 400 ms) from the audio thread to the main thread: a fixed ring with no
/// allocation. The writer only tries the lock; a block dropped because the main thread was reading is not missed (the measurement
/// has ten of them a second).
final class LoudnessBlockRing: @unchecked Sendable {
    static let capacity = 1024
    private let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let lock = OSAllocatedUnfairLock(initialState: Cursor())
    private struct Cursor { var written = 0; var read = 0; var generation = 0 }

    init() { storage.initialize(repeating: 0, count: Self.capacity) }
    deinit { storage.deallocate() }

    /// Audio thread. `reset` marks a seek or a gap: blocks before it are not mixed up with blocks after it by the reader.
    @inline(__always) func push(_ loudness: Float) {
        _ = lock.withLockIfAvailable { c in
            storage[c.written % Self.capacity] = loudness
            c.written += 1
            if c.written - c.read > Self.capacity { c.read = c.written - Self.capacity }
        }
    }

    /// Main thread: every block written since the last call.
    func drain() -> [Float] {
        lock.withLock { c in
            var out: [Float] = []
            out.reserveCapacity(c.written - c.read)
            while c.read < c.written { out.append(storage[c.read % Self.capacity]); c.read += 1 }
            return out
        }
    }
}

// MARK: - The processor

/// The processing object a decoder or a tap owns for one stream format.
final class AudioStage {
    let sampleRate: Double
    let roles: AudioChannelRoles
    let controls: AudioStageControls
    let dynamics: AudioDynamics

    private var state = AudioStageControls.State()
    private let table: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let equalizer: StageEqualizer
    private let meter: LoudnessMeter
    /// Compressor, Stereo Widener, Crossfeed and Karaoke (AudioEffects.swift).
    private let effects: AudioEffectsProcessor
    private var normalizeGainDB = 0.0
    private var normalizeStarted = false
    private var wasBypassed = true
    /// No sound has come through yet: there is nothing the equalizer could glide from.
    private var isNew = true
    private let stereoRampStep: Double
    /// dB per second the normalization gain may move: fast the first time (the file just got its value), slow after.
    static let firstSlewDBPerSecond = 6.0
    static let slewDBPerSecond = 0.5

    init(sampleRate: Double, roles: AudioChannelRoles, controls: AudioStageControls, dynamics: AudioDynamics? = nil) {
        self.sampleRate = max(sampleRate, 1000)
        self.roles = roles
        self.controls = controls
        self.dynamics = dynamics ?? AudioDynamics(sampleRate: sampleRate, roles: roles)
        table = .allocate(capacity: max(roles.count, 1))
        equalizer = StageEqualizer(sampleRate: self.sampleRate, channels: max(roles.count, 1), lfe: roles.lfe)
        meter = LoudnessMeter(sampleRate: self.sampleRate, roles: roles, sink: controls.loudnessBlocks)
        effects = AudioEffectsProcessor(sampleRate: self.sampleRate, roles: roles, controls: controls.effects)
        stereoRampStep = 1 / max(0.005 * self.sampleRate, 1)
        if let reached = controls.reachedNormalization {
            normalizeGainDB = reached.gainDB
            normalizeStarted = reached.started
            firstApplication = reached.first
        }
    }

    deinit { table.deallocate() }

    /// A seek or a gap: what the filters and the meter remember says nothing about what plays now.
    func resetState() {
        dynamics.resetState()
        equalizer.reset()
        effects.reset()
        meter.reset()
    }

    /// A seek: the filters and the meter start over (the dynamics' own detector is reset by its owners as before).
    func resetFilters() {
        equalizer.reset()
        effects.reset()
        meter.reset()
    }

    /// Whether the stage changes anything now (a stage, or the dynamics' own switches, or a ramp still running out).
    var isBypassed: Bool { !state.needsProcessing && !dynamics.isProcessing && blend >= 1 && !equalizer.isRunning && !effects.needsWork && !normalizeStarted }

    // Entry points

    func process(interleaved samples: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0, roles.count > 0 else { return }
        for c in 0..<roles.count { table[c] = samples + c }
        run(frames: frames, frameStride: roles.count)
    }

    func process(channels pointers: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        guard frames > 0, roles.count > 0 else { return }
        for c in 0..<roles.count { table[c] = pointers[c] }
        run(frames: frames, frameStride: 1)
    }

    func process(planar buffers: [UnsafeMutablePointer<Float>], frames: Int) {
        guard buffers.count == roles.count else { return }
        process(channels: buffers, frames: frames)
    }

    /// The gain Normalize Volume applies right now, dB (nil while the switch is off).
    var appliedNormalizationDB: Double? { state.normalizeOn || normalizeStarted ? normalizeGainDB : nil }

    private func run(frames: Int, frameStride: Int) {
        if let fresh = controls.trySnapshot() { state = fresh }
        let count = roles.count
        let stageOn = state.needsProcessing
        // The dynamics' own switches are copied by the caller before this call; with nothing at all to do the buffer is left alone.
        let dynamicsOn = dynamics.isProcessing
        effects.refresh()
        if isNew { isNew = false; if stageOn { equalizer.begin(at: state) } }
        if !stageOn, !dynamicsOn, blend >= 1, !equalizer.isRunning, !effects.needsWork, !normalizeStarted {
            wasBypassed = true
            return
        }
        if wasBypassed { equalizer.reset(); effects.reset(); meter.reset(); wasBypassed = false }
        // One sample that is not a number would silence an equalizer channel for good.
        if !state.passThrough {
            for c in 0..<count {
                let channel = table[c]
                for f in 0..<frames {
                    let x = channel[f * frameStride]
                    if !(abs(x) <= 8) { channel[f * frameStride] = x.isFinite ? (x > 0 ? 8 : -8) : 0 }
                }
            }
        }
        // Loudness is measured on what comes in (the file's own level), before the viewer's own stage changes it.
        if state.normalizeOn, !state.passThrough { meter.process(table: table, frameStride: frameStride, frames: frames) }

        if !state.passThrough {
            applyStereoMode(frames: frames, frameStride: frameStride)
            equalizer.process(table: table, frameStride: frameStride, frames: frames, curve: state)
            effects.processSpatial(table, frames: frames, frameStride: frameStride)
            applyNormalization(frames: frames, frameStride: frameStride)
            effects.processCompressor(table, frames: frames, frameStride: frameStride)
            effects.finishBuffer()
        }
        dynamics.alwaysLimit = state.eqActive || equalizer.isRunning || effects.needsWork || normalizeGainDB > 0
        dynamics.process(channels: UnsafePointer(table), frames: frames, frameStride: frameStride)
        _ = count
        controls.publishLive(AudioStageControls.Live(normalizeAppliedDB: state.normalizeOn ? Float(normalizeGainDB) : nil, eqRunning: state.eqActive, stereoMode: state.stereoMode))
    }

    // Stage 1

    private func applyStereoMode(frames: Int, frameStride: Int) {
        if state.stereoMode != modeTo {
            // A change crossfades over 5 ms: the result moves from the old mode's to the new one's.
            modeFrom = modeTo
            modeTo = state.stereoMode
            blend = 0
        }
        if blend >= 1 && modeTo == .stereo { return }
        let from = modeFrom, to = modeTo
        let start = blend
        for pair in roles.pairs {
            let l = table[pair.left], r = table[pair.right]
            for f in 0..<frames {
                let i = f * frameStride
                let lv = l[i], rv = r[i]
                let t = min(start + stereoRampStep * Double(f), 1)
                if t >= 1 {
                    let (a, b) = to.apply(lv, rv)
                    l[i] = a; r[i] = b
                } else {
                    let (a0, b0) = from.apply(lv, rv), (a1, b1) = to.apply(lv, rv)
                    let w = Float(t)
                    l[i] = a0 + (a1 - a0) * w; r[i] = b0 + (b1 - b0) * w
                }
            }
        }
        blend = min(start + stereoRampStep * Double(frames), 1)
    }
    private var modeFrom = StereoMode.stereo
    private var modeTo = StereoMode.stereo
    private var blend = 1.0

    // Stage 3

    private func applyNormalization(frames: Int, frameStride: Int) {
        guard state.normalizeOn, state.normalizeHasGain else {
            // No value: the gain returns to 0 dB at the slow rate. Switched off: as quickly as it came. Once there the stage lets go.
            if !state.normalizeOn { firstApplication = true }
            if normalizeStarted { moveNormalization(toward: 0, frames: frames, frameStride: frameStride); if normalizeGainDB == 0 { normalizeStarted = false } }
            return
        }
        let target = Double(state.normalizeGainDB)
        if !normalizeStarted {
            // The first value of a file is applied from the start of the next buffer within a second, not as a jump.
            normalizeStarted = true
            firstApplication = true
        }
        moveNormalization(toward: target, frames: frames, frameStride: frameStride)
    }
    private var firstApplication = false

    private func moveNormalization(toward target: Double, frames: Int, frameStride: Int) {
        let slew = firstApplication ? Self.firstSlewDBPerSecond : Self.slewDBPerSecond
        let segment = 256
        var done = 0
        while done < frames {
            let n = min(segment, frames - done)
            let maxStep = slew * Double(n) / sampleRate
            let delta = target - normalizeGainDB
            normalizeGainDB += max(-maxStep, min(maxStep, delta))
            if abs(target - normalizeGainDB) < 1e-9 { normalizeGainDB = target; firstApplication = false }
            if normalizeGainDB != 0 {
                var gain = Float(pow(10, normalizeGainDB / 20))
                for c in 0..<roles.count {
                    let p = table[c] + done * frameStride
                    vDSP_vsmul(p, vDSP_Stride(frameStride), &gain, p, vDSP_Stride(frameStride), vDSP_Length(n))
                }
            }
            done += n
        }
        controls.noteReached(.init(gainDB: normalizeGainDB, started: normalizeGainDB != 0 || target != 0, first: firstApplication))
    }
}

// MARK: - Equalizer processing

/// Ten cascaded biquads per channel (vDSP), coefficients recomputed for the stream's sample rate and glided toward a new curve so a
/// slider move never zippers. The low-frequency channel is not filtered.
final class StageEqualizer {
    private let sampleRate: Double
    private let channels: Int
    private let lfe: Int?
    private var setup: vDSP_biquad_Setup?
    private let delays: UnsafeMutablePointer<Float>
    private let delayStride = 2 * EqualizerCurve.bandCount + 2
    private var coefficients = [Double](repeating: 0, count: 5 * EqualizerCurve.bandCount)
    /// Where the gains are right now (dB), gliding toward the target.
    private var current = [Float](repeating: 0, count: EqualizerCurve.bandCount)
    private var currentPreamp: Float = 0
    private(set) var isRunning = false
    /// dB per second a band or the preamp may move.
    static let glideDBPerSecond: Float = 60

    init(sampleRate: Double, channels: Int, lfe: Int?) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.lfe = lfe
        delays = .allocate(capacity: channels * delayStride)
        delays.initialize(repeating: 0, count: channels * delayStride)
        for band in 0..<EqualizerCurve.bandCount { store(.identity, band) }
        setup = coefficients.withUnsafeBufferPointer { vDSP_biquad_CreateSetup($0.baseAddress!, vDSP_Length(EqualizerCurve.bandCount)) }
    }

    deinit {
        if let setup { vDSP_biquad_DestroySetup(setup) }
        delays.deallocate()
    }

    func reset() { delays.update(repeating: 0, count: channels * delayStride) }

    private func store(_ b: Biquad, _ band: Int) {
        let o = band * 5
        coefficients[o] = b.b0; coefficients[o + 1] = b.b1; coefficients[o + 2] = b.b2; coefficients[o + 3] = b.a1; coefficients[o + 4] = b.a2
    }

    private func update(band: Int) {
        let section = Biquad.peaking(frequency: EqualizerCurve.frequencies[band], gainDB: Double(current[band]), q: EqualizerCurve.q, sampleRate: sampleRate) ?? .identity
        store(section, band)
        guard let setup else { return }
        coefficients.withUnsafeBufferPointer { vDSP_biquad_SetCoefficientsDouble(setup, $0.baseAddress! + band * 5, vDSP_Length(band), 1) }
    }

    /// The first sound of a song or of a run has the curve already.
    func begin(at curve: AudioStageControls.State) {
        guard curve.eqActive else { return }
        for band in 0..<EqualizerCurve.bandCount where current[band] != curve.gains[band] { current[band] = curve.gains[band]; update(band: band) }
        currentPreamp = curve.preampDB
    }

    func process(table: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frameStride: Int, frames: Int, curve: AudioStageControls.State) {
        let enabled = curve.eqActive
        var target = SIMD16<Float>(repeating: 0)
        var targetPreamp: Float = 0
        if enabled { target = curve.gains; targetPreamp = curve.preampDB }
        let settled = (0..<EqualizerCurve.bandCount).allSatisfy { current[$0] == target[$0] } && currentPreamp == targetPreamp
        let flat = (0..<EqualizerCurve.bandCount).allSatisfy { current[$0] == 0 } && currentPreamp == 0
        if settled && flat { isRunning = false; return }
        if !isRunning { reset() }
        isRunning = true
        guard let setup else { return }
        let segment = 128
        var done = 0
        while done < frames {
            let n = min(segment, frames - done)
            let maxStep = Self.glideDBPerSecond * Float(Double(n) / sampleRate)
            for band in 0..<EqualizerCurve.bandCount where current[band] != target[band] {
                let d = target[band] - current[band]
                current[band] = abs(d) <= maxStep ? target[band] : current[band] + (d > 0 ? maxStep : -maxStep)
                update(band: band)
            }
            let dp = targetPreamp - currentPreamp
            currentPreamp = abs(dp) <= maxStep ? targetPreamp : currentPreamp + (dp > 0 ? maxStep : -maxStep)
            var pre = Float(pow(10, Double(currentPreamp) / 20))
            for c in 0..<channels {
                let p = table[c] + done * frameStride
                let stride = vDSP_Stride(frameStride)
                if pre != 1 { vDSP_vsmul(p, stride, &pre, p, stride, vDSP_Length(n)) }
                if c == lfe { continue }
                vDSP_biquad(setup, delays + c * delayStride, p, stride, p, stride, vDSP_Length(n))
            }
            done += n
        }
        if (0..<EqualizerCurve.bandCount).allSatisfy({ current[$0] == 0 }) && currentPreamp == 0 { isRunning = false }
    }
}

// MARK: - Dynamics hooks

extension AudioEnhancementBox {
    /// Copies the box's switches into `dynamics`, runs `stage` on the samples and publishes the readouts: what both engines' audio
    /// paths do for one buffer.
    func sync(_ stage: AudioStage) {
        stage.dynamics.nightMode = nightMode
        stage.dynamics.dialogueBoost = dialogueBoost
        stage.dynamics.volumeBoost = volumeBoost
    }
}
