import Foundation

/// Counts the times the extended engine's sound ran dry while it was supposed to be playing: the clock moved past the end of the last sound handed
/// to the renderer, though the file has sound there. The renderer then has nothing to play (a gap or a click), which is what an underrun is. Silence
/// that is in the file (a track that starts late, stops early or has a hole in it) is not one: `AudioCoverage` says which stretches have sound.
///
/// It looks at numbers the engine already keeps (the clock and the feeder's last end time) from the engine's 30-per-second clock callback on the main
/// thread. Nothing runs on the audio thread, nothing is allocated per look, and the lock is only ever taken from the main thread and the statistics
/// reader. Pauses, seeks, prebuffering and the end of the sound are not underruns: the caller passes `eligible: false` for those and the current
/// dry spell (if any) is closed.
final class AudioUnderrunCounter: @unchecked Sendable {
    struct Readout: Equatable {
        /// Separate dry spells.
        var underruns = 0
        /// Total seconds the sound was dry (measured on the media clock).
        var seconds = 0.0
        /// Sound has been checked at least once (a file without sound never is).
        var watched = false
    }

    /// The clock may be this far past the end of the queued sound before it counts (clock rounding, one 30 Hz step).
    static let slack = 0.040

    private let lock = NSLock()
    private var counts = Readout()
    /// The current dry spell: where it began (nil between spells), and how much of it has been counted (0: not an underrun so far).
    private var spellStart: Double?
    private var spellCounted = 0.0

    var readout: Readout { lock.lock(); defer { lock.unlock() }; return counts }

    /// One look. `clock`: the media clock; `queuedEnd`: the end time of the last sound handed to the renderer; `eligible`: sound is expected right now
    /// (playing, not seeking, not prebuffering, the sound not at its end, something has been queued); `dry`: how many seconds of the stretch between
    /// two clock times are missing sound the file does hold (nil: all of them).
    func look(clock: Double, queuedEnd: Double, eligible: Bool, dry: ((Double, Double) -> Double)? = nil) {
        guard clock.isFinite, queuedEnd.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        guard eligible else { spellStart = nil; return }
        counts.watched = true
        guard clock > queuedEnd + Self.slack else { spellStart = nil; return }
        if spellStart == nil { spellStart = queuedEnd; spellCounted = 0 }
        let start = spellStart ?? queuedEnd
        let missing = dry?(start, clock) ?? max(0, clock - start)
        guard missing > spellCounted, spellCounted > 0 || missing > Self.slack else { return }
        if spellCounted == 0 { counts.underruns += 1 }
        counts.seconds += missing - spellCounted
        spellCounted = missing
    }

    /// A seek or restart closes the current dry spell; the counts stay for the file.
    func interrupt() { lock.lock(); spellStart = nil; lock.unlock() }
}

/// Which stretches of the file have sound, as far as the reader has got (file times, filled from the packets on the reader thread).
///
/// A stretch the clock has passed with no sound packet in it is silence that is in the file, provided the reader is past it: it read something
/// later (pictures or sound) or the file is over. Where it is not past, sound may simply not have arrived, and that counts as missing.
final class AudioCoverage: @unchecked Sendable {
    /// Packets this close are one stretch of sound.
    static let join = 0.1
    /// The reader is past a moment when it has read this much beyond it (sound is stored a little behind the pictures).
    static let interleave = 0.25
    /// The least that is taken for how far it may lie behind when a run asks whether any sound is still to come (`isSilent`): films in pieces have a second.
    static let mostlyBehind = 2.0

    private let lock = NSLock()
    private var spans: [(start: Double, end: Double)] = []
    private var horizon = -Double.infinity
    private var ended = false
    /// How far the sound lies behind the pictures, learned from this run's packets (a broadcast has it seconds behind).
    private var behind = AudioCoverage.mostlyBehind
    private var newestSound = -Double.infinity

    /// A sound packet; `duration` 0 or less when the file does not say.
    func noteSound(start: Double, duration: Double) {
        let end = start + (duration > 0 ? duration : 0.05)
        lock.lock(); defer { lock.unlock() }
        behind = max(behind, min(ReadProgress.soundMostBehind, horizon - start))
        newestSound = max(newestSound, start)
        horizon = max(horizon, start)
        if let last = spans.last, start <= last.end + Self.join, end >= last.start - Self.join {
            spans[spans.count - 1] = (min(last.start, start), max(last.end, end))
        } else {
            spans.append((start, end))
            if spans.count > 2_000 { spans.removeFirst(spans.count - 2_000) }
        }
    }

    /// Any other packet's time: only says how far the reader has got.
    func noteRead(_ time: Double) { lock.lock(); horizon = max(horizon, time); lock.unlock() }

    func finish() { lock.lock(); ended = true; lock.unlock() }

    /// For certain no sound between `from` and `to`: a run that begins there need not wait for any. (Not `missing`: sound that is only stored late has to be waited
    /// for, or the film stands again a moment after it began.)
    func isSilent(from: Double, to: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (ended || newestSound >= to || horizon - behind >= to) && !spans.contains { $0.end > from && $0.start < to }
    }

    /// Seconds between `from` and `to` for which the file has sound, or may have (the reader is not past them).
    func missing(from: Double, to: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        let known = ended ? to : min(to, max(from, horizon - Self.interleave))
        var total = to - max(from, known)
        for span in spans { total += max(0, min(span.end, known) - max(span.start, from)) }
        return max(0, total)
    }
}
