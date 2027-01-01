import Foundation

/// Night Mode and Dialogue Boost: the signal processing, in plain Swift (no AVFoundation, no FFmpeg), so it can be measured with
/// synthetic signals. Both engines use it: the extended engine runs it on the decoded PCM, the native engine inside an
/// MTAudioProcessingTap.
///
/// Order of work for every frame: Dialogue Boost raises the center channel, Night Mode compresses all channels together with one
/// gain, then a limiter keeps everything below full scale. With both switches off (and no ramp in progress) the samples are not
/// touched at all, so the output is bit-identical to the input.

/// Which interleaved channel plays which role in one frame.
struct AudioChannelRoles: Equatable {
    var count: Int
    /// The center channel of a layout with at least three channels (a mono signal has no center to raise).
    var center: Int?
    /// The low-frequency channel: it is boosted and compressed with the rest but never steers the compressor.
    var lfe: Int?
    /// Left/right pairs of the layout and the surround channels (for Stereo Mode and loudness weights; see AudioStage.swift).
    var pairs: [ChannelPair] = []
    var surrounds: [Int] = []

    static func stereo(_ count: Int = 2) -> AudioChannelRoles {
        AudioChannelRoles(count: count, center: nil, lfe: nil, pairs: count >= 2 ? [ChannelPair(left: 0, right: 1)] : [])
    }

    /// Roles for FFmpeg's channel order (the bits of the channel mask, lowest first): FL FR FC LFE BL BR FLC FRC BC SL SR ….
    static func ffmpeg(mask: UInt64, channels: Int) -> AudioChannelRoles {
        guard channels >= 3, mask != 0 else { return .stereo(channels) }
        func index(of bit: UInt64) -> Int? {
            guard mask & (1 << bit) != 0 else { return nil }
            return (mask & ((1 << bit) - 1)).nonzeroBitCount
        }
        return AudioChannelRoles(count: channels, center: index(of: 2), lfe: index(of: 3))
    }

    /// Roles from CoreAudio channel labels in channel order (kAudioChannelLabel_Center = 3, LFEScreen = 4).
    static func coreAudio(labels: [Int]) -> AudioChannelRoles {
        guard labels.count >= 3 else { return .stereo(labels.count) }
        return AudioChannelRoles(count: labels.count, center: labels.firstIndex(of: 3), lfe: labels.firstIndex(of: 4))
    }
}

/// The two switches, shared between the thread that changes them (the main thread) and the thread that processes audio, and the
/// numbers the processing reports back for the statistics panel.
final class AudioEnhancementBox: @unchecked Sendable {
    struct Readout: Equatable {
        /// Net gain Night Mode applied around the end of the latest buffer, in dB (make-up gain included); nil before any audio.
        var gainDB: Double?
        /// What Dialogue Boost found: true = a center channel was raised, false = none to raise, nil = no audio seen yet.
        var hadCenter: Bool?
        /// The center reaches the output through a downmix (raised before it) instead of as its own channel.
        var centerFolded = false
        /// The volume boost actually applied to the latest buffer, in dB (0 when there is none); nil before any audio was processed.
        var boostDB: Double?
    }

    private let lock = NSLock()
    private var _night = false
    private var _dialogue = false
    private var _boost = 1.0
    private var _readout = Readout()
    /// Equalizer, stereo mode, normalization and the pass-through state (AudioStage.swift).
    let stage = AudioStageControls()

    init(night: Bool = false, dialogue: Bool = false) { _night = night; _dialogue = dialogue }

    var nightMode: Bool {
        get { lock.withLock { _night } }
        set { lock.withLock { _night = newValue } }
    }
    var dialogueBoost: Bool {
        get { lock.withLock { _dialogue } }
        set { lock.withLock { _dialogue = newValue } }
    }
    /// Volume above 100 %: the linear gain (1...2) applied after Night Mode, before the limiter. 1 = none.
    var volumeBoost: Double {
        get { lock.withLock { _boost } }
        set { lock.withLock { _boost = newValue.isFinite ? min(max(newValue, 1), AudioDynamicsDefaults.maxVolumeBoost) : 1 } }
    }
    /// Anything that needs the decoded samples: a switch is on, or the volume is above 100 %.
    var isActive: Bool { !stage.passThrough && (lock.withLock { _night || _dialogue || _boost > 1 } || stage.isActive) }
    /// Night Mode or Dialogue Boost is on (the two the viewer chose as sound processing, as opposed to the volume boost).
    var enhancementsOn: Bool { !stage.passThrough && lock.withLock { _night || _dialogue } }
    var readout: Readout { lock.withLock { _readout } }

    /// The gains of the latest buffers with the time (on the playback clock, before any audio delay) each begins at, so the statistics can
    /// show the gain of what is being heard instead of what was decoded up to a couple of seconds ahead.
    private var history: [(time: Double, gain: Double?)] = []
    private static let historyLimit = 400

    /// `time` is where the buffer starts on the clock; nil for a source that is read at the moment of playing (the native engine's tap).
    func publish(gainDB: Double?, at time: Double? = nil) {
        lock.withLock {
            _readout.gainDB = gainDB
            guard let time, time.isFinite else { return }
            // A seek or restart puts the clock back: what was decoded for the old position no longer says anything.
            if let last = history.last, time < last.time - 0.25 { history.removeAll(keepingCapacity: true) }
            history.append((time, gainDB))
            if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        }
    }

    /// The readout for what plays at `time` (clock time minus the audio delay): the newest buffer that begins at or before it.
    func readout(at time: Double) -> Readout {
        lock.withLock {
            var result = _readout
            if let entry = history.last(where: { $0.time <= time }) ?? history.first { result.gainDB = entry.gain }
            return result
        }
    }

    func publish(boostDB: Double?) { lock.withLock { _readout.boostDB = boostDB } }
    func publish(center: Bool, folded: Bool) { lock.withLock { _readout.hadCenter = center; _readout.centerFolded = folded } }
    /// A seek or restart: what was decoded for the old position says nothing about the new one.
    func forgetHistory() { lock.withLock { history.removeAll(keepingCapacity: true) } }
    func resetReadout() { lock.withLock { _readout = Readout(); history.removeAll() } }
}

/// Fixed film defaults. Levels are in dB relative to full scale of a sine's peak (a full-scale sine reads 0 dB).
enum AudioDynamicsDefaults {
    static let thresholdDB = -24.0
    static let ratio = 3.0
    static let kneeDB = 6.0
    /// Gain added after compression, so quiet passages come up and loud ones end up only a few dB lower.
    static let makeupDB = 6.0
    static let attackMS = 10.0
    static let releaseMS = 300.0
    /// Time constant of the level detector (mean square of the loudest channel).
    static let detectorMS = 20.0
    /// A peak this far above the detector's level counts as the level, so a sudden loud effect is caught before the detector's
    /// average has risen (the limiter after it does the rest).
    static let peakAssistDB = 15.0
    static let peakReleaseMS = 120.0
    /// The detector reads each sample as at most this far above full scale (+6 dB).
    static let detectorCeiling = 2.0
    /// Dialogue Boost: the center channel is raised by this much.
    static let dialogueBoostDB = 5.0
    /// A switch changes over this long, so nothing clicks.
    static let rampMS = 5.0
    /// The volume slider goes to 200 %: this is the largest linear gain the volume boost applies.
    static let maxVolumeBoost = 2.0
    static let boostLinear = pow(10.0, dialogueBoostDB / 20)
}

final class AudioDynamics {
    let sampleRate: Double
    let roles: AudioChannelRoles
    /// What the viewer asked for; the audible state follows within `rampMS`.
    var nightMode = false
    var dialogueBoost = false
    /// The volume boost as a linear gain (1 = none, at most `maxVolumeBoost`); the audible gain follows within `rampMS` per unit.
    var volumeBoost = 1.0 {
        didSet { if !volumeBoost.isFinite { volumeBoost = 1 } else { volumeBoost = min(max(volumeBoost, 1), AudioDynamicsDefaults.maxVolumeBoost) } }
    }

    private let thresholdDB: Double
    private let ratio: Double
    private let kneeDB: Double
    private let makeupDB: Double
    private let attackCoefficient: Double
    private let releaseCoefficient: Double
    private let detectorCoefficient: Double
    private let peakReleaseCoefficient: Double
    private let boostLinear: Double
    private let rampStep: Double

    /// 0...1: how much of Night Mode / Dialogue Boost is applied right now (moves by `rampStep` per frame).
    /// Run the limiter even when nothing else is processing (the stage before this one may have raised the level).
    var alwaysLimit = false

    private var nightMix = 0.0
    private var dialogueMix = 0.0
    /// The linear boost gain being applied right now (moves toward `volumeBoost` by `rampStep` per frame).
    private var boostGain = 1.0
    private var rider: PeakRider
    private var meanSquare = 0.0
    private var peak = 0.0
    private var reduction = 0.0
    /// Net gain (make-up included) of the last processed frame, before the on/off mix.
    private(set) var lastNetGainDB = 0.0
    /// Net gain actually applied at the end of the last call.
    private(set) var appliedGainDB = 0.0
    private let table: UnsafeMutablePointer<UnsafeMutablePointer<Float>>

    init(sampleRate: Double, roles: AudioChannelRoles, thresholdDB: Double = AudioDynamicsDefaults.thresholdDB,
         ratio: Double = AudioDynamicsDefaults.ratio, kneeDB: Double = AudioDynamicsDefaults.kneeDB,
         makeupDB: Double = AudioDynamicsDefaults.makeupDB, attackMS: Double = AudioDynamicsDefaults.attackMS,
         releaseMS: Double = AudioDynamicsDefaults.releaseMS, boostDB: Double = AudioDynamicsDefaults.dialogueBoostDB,
         rampMS: Double = AudioDynamicsDefaults.rampMS) {
        let rate = max(sampleRate, 1000)
        self.sampleRate = rate
        self.roles = roles
        self.thresholdDB = thresholdDB
        self.ratio = max(ratio, 1)
        self.kneeDB = max(kneeDB, 0)
        self.makeupDB = makeupDB
        func coefficient(_ ms: Double) -> Double { exp(-1 / (max(ms, 0.01) / 1000 * rate)) }
        attackCoefficient = coefficient(attackMS)
        releaseCoefficient = coefficient(releaseMS)
        detectorCoefficient = coefficient(AudioDynamicsDefaults.detectorMS)
        peakReleaseCoefficient = coefficient(AudioDynamicsDefaults.peakReleaseMS)
        boostLinear = pow(10, boostDB / 20)
        rampStep = 1 / max(rampMS / 1000 * rate, 1)
        rider = PeakRider(sampleRate: rate)
        table = .allocate(capacity: max(roles.count, 1))
    }

    deinit { table.deallocate() }

    /// True while the samples would be changed (a switch is on, or the last change is still ramping out).
    var isProcessing: Bool { nightMode || nightMix > 0 || (roles.center != nil && (dialogueBoost || dialogueMix > 0)) || volumeBoost != 1 || boostGain != 1 || rider.isWorking }

    /// The net gain of everything applied right now, in dB: Night Mode (make-up included) plus the volume boost.
    var totalGainDB: Double { appliedGainDB + appliedBoostDB }
    /// The volume boost applied at the end of the last call, in dB.
    var appliedBoostDB: Double { 20 * log10(boostGain) }

    /// Forgets what the detector has seen, so the next sample is judged on its own (a seek or a gap in the stream: the level of what
    /// was playing before says nothing about what plays now). Switch ramps are left alone.
    func resetState() {
        meanSquare = 0
        peak = 0
        reduction = 0
        lastNetGainDB = 0
        rider.reset()
    }

    // MARK: Static curve

    /// The output level (dB) the compressor gives a steady input level (dB), before make-up gain: the soft-knee curve.
    static func staticOutput(level: Double, threshold: Double = AudioDynamicsDefaults.thresholdDB, ratio: Double = AudioDynamicsDefaults.ratio,
                             knee: Double = AudioDynamicsDefaults.kneeDB) -> Double {
        let over = level - threshold
        if knee > 0, 2 * over > -knee, 2 * over < knee {
            return level + (1 / ratio - 1) * (over + knee / 2) * (over + knee / 2) / (2 * knee)
        }
        return over <= 0 ? level : threshold + over / ratio
    }

    // MARK: Processing

    /// Interleaved frames: `channels` floats per frame.
    func process(interleaved samples: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0, roles.count > 0, isProcessing || alwaysLimit else { return }
        for c in 0..<roles.count { table[c] = samples + c }
        run(frames: frames, frameStride: roles.count)
    }

    /// One buffer per channel (what an MTAudioProcessingTap hands over).
    func process(planar buffers: [UnsafeMutablePointer<Float>], frames: Int) {
        guard frames > 0, buffers.count == roles.count, isProcessing || alwaysLimit else { return }
        for c in 0..<roles.count { table[c] = buffers[c] }
        run(frames: frames, frameStride: 1)
    }

    /// The same for a table of channel pointers the caller already built (no allocation; for the real-time thread).
    func process(channels pointers: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int, frameStride: Int = 1) {
        guard frames > 0, roles.count > 0, isProcessing || alwaysLimit else { return }
        for c in 0..<roles.count { table[c] = pointers[c] }
        run(frames: frames, frameStride: frameStride)
    }

    private func run(frames: Int, frameStride: Int) {
        let count = roles.count
        let nightOn = nightMode, dialogueOn = dialogueBoost
        // A switch turned on from fully off starts with an empty detector instead of what it saw long ago.
        if nightOn, nightMix == 0 { meanSquare = 0; peak = 0; reduction = 0 }
        let center = roles.center, lfe = roles.lfe
        let boost = boostLinear - 1
        let boostTarget = volumeBoost
        if isProcessing { for f in 0..<frames {
            boostGain = Self.move(boostGain, toward: boostTarget, by: rampStep)
            nightMix = Self.move(nightMix, toward: nightOn ? 1 : 0, by: rampStep)
            dialogueMix = Self.move(dialogueMix, toward: dialogueOn ? 1 : 0, by: rampStep)
            let base = f * frameStride

            if dialogueMix > 0, let center {
                table[center][base] *= Float(1 + boost * dialogueMix)
            }

            if nightMix > 0 || nightOn {
                // Linked detector: the loudest channel (the LFE channel is left out, so a rumble does not push the dialogue down).
                var loudest = 0.0
                for c in 0..<count where c != lfe {
                    // Legitimate audio never passes a few times full scale; a corrupt sample must not push the detector (and with it the
                    // gain) down for seconds.
                    let x = max(-AudioDynamicsDefaults.detectorCeiling, min(AudioDynamicsDefaults.detectorCeiling, Double(table[c][base])))
                    loudest = max(loudest, x * x)
                }
                if !loudest.isFinite { loudest = 0 }   // a NaN sample is not clamped away by min/max
                meanSquare = detectorCoefficient * meanSquare + (1 - detectorCoefficient) * loudest
                let instantPeak = loudest.squareRoot()
                peak = instantPeak > peak ? instantPeak : peakReleaseCoefficient * peak + (1 - peakReleaseCoefficient) * instantPeak
                let rmsLevel = 10 * log10(max(meanSquare, 1e-12)) + 3.0103
                let peakLevel = 20 * log10(max(peak, 1e-6)) - AudioDynamicsDefaults.peakAssistDB
                let level = max(rmsLevel, peakLevel)
                let wanted = level - Self.staticOutput(level: level, threshold: thresholdDB, ratio: ratio, knee: kneeDB)
                let coefficient = wanted > reduction ? attackCoefficient : releaseCoefficient
                reduction = coefficient * reduction + (1 - coefficient) * wanted
                lastNetGainDB = makeupDB - reduction
                let gain = Float(exp((lastNetGainDB * nightMix) * 0.11512925464970229))
                for c in 0..<count { table[c][base] *= gain }
            }

            if boostGain != 1 {
                let extra = Float(boostGain)
                for c in 0..<count { table[c][base] *= extra }
            }
        } }
        appliedGainDB = lastNetGainDB * nightMix

        // The limiter after the processing: nothing leaves above full scale.
        for f in 0..<frames {
            let base = f * frameStride
            var loudest: Float = 0
            for c in 0..<count where c != lfe { let a = abs(table[c][base]); if a > loudest, a.isFinite { loudest = a } }
            let gain = rider.gain(min(loudest, 8))
            for c in 0..<count {
                if gain != 1, c != lfe { table[c][base] *= gain }   // (a rumble never turns the speech down: it is only bent)
                limit(table[c] + base)
            }
        }
    }

    @inline(__always) private func limit(_ p: UnsafeMutablePointer<Float>) {
        let x = p.pointee
        let a = abs(x)
        if a <= SoftLimiter.knee { return }
        if !a.isFinite { p.pointee = 0; return }
        let room = 1 - SoftLimiter.knee
        let y = SoftLimiter.knee + room * tanhf((a - SoftLimiter.knee) / room)
        p.pointee = x < 0 ? -y : y
    }

    @inline(__always) private static func move(_ value: Double, toward target: Double, by step: Double) -> Double {
        if value < target { return min(value + step, target) }
        if value > target { return max(value - step, target) }
        return value
    }
}

/// How the two switches are described to the viewer, in the statistics panel and `--decode-test`.
enum AudioEnhancementText {
    static func minus(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded < 0 ? String(format: "−%.1f dB", -rounded) : String(format: "+%.1f dB", rounded)
    }

    /// "On · gain −7.2 dB now", nil while the switch is off.
    static func night(on: Bool, readout: AudioEnhancementBox.Readout, paused: Bool = false) -> String? {
        guard on else { return nil }
        guard let gain = readout.gainDB else { return paused ? "On · the gain shows while playing" : "On · waiting for audio" }
        return "On · gain \(minus(gain)) now"
    }

    /// "On · center +5 dB", "On · no center channel (stereo and mono stay as they are)", nil while the switch is off.
    static func dialogue(on: Bool, readout: AudioEnhancementBox.Readout, paused: Bool = false) -> String? {
        guard on else { return nil }
        guard let had = readout.hadCenter else { return paused ? "On · what it finds shows while playing" : "On · waiting for audio" }
        let db = String(format: "+%g dB", AudioDynamicsDefaults.dialogueBoostDB)
        if !had { return "On · no center channel (stereo and mono stay as they are)" }
        return readout.centerFolded ? "On · center \(db), raised before the stereo downmix" : "On · center \(db)"
    }
}

extension AudioEnhancementText {
    /// "+6.0 dB (volume 200%)" for the Volume boost row; nil while the volume is 100 % or less.
    static func volumeBoost(requested: Double, readout: AudioEnhancementBox.Readout, paused: Bool = false) -> String? {
        guard requested > 1.0005 else { return nil }
        let percent = Int((requested * 100).rounded())
        guard let applied = readout.boostDB else { return paused ? "volume \(percent)% · the gain shows while playing" : "volume \(percent)% · waiting for audio" }
        return "\(minus(applied)) (volume \(percent)%)"
    }
}
