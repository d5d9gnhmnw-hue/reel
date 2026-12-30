import Foundation

/// Where converted sound has holes (packets of a broadcast that never came, buffers a capture device lost). Converted sound is counted by its
/// samples, so without silence in a hole everything after it comes early, to the end of the stream.
///
/// Early and late cancel each other, and what is left is slowly forgotten: a device whose clock runs a little fast or slow, times rounded to
/// milliseconds and uneven ones are left alone (no silence, no click). Nothing is ever taken away.
struct SoundHoles {
    /// Missing time from this much on is filled; a single step this large is believed only when the next piece goes on from it.
    static let jump = 0.1
    /// How much of the missing time is forgotten in each second of sound: more than a device's clock drifts.
    static let forgotten = 0.0005
    /// A longer "hole" is a clock that moved, not sound that was lost.
    static let longest = 600.0
    /// How far the sound of a file may be read ahead of its picture. One wrong time in a broadcast stands for several pieces of sound that go on
    /// from each other; that the picture is nowhere near tells them from a hole.
    static let ahead = 1.0

    /// Where the next piece begins if nothing is missing.
    private var due: Double?
    private var missing = 0.0
    private var doubted: (step: Double, end: Double, length: Double)?

    /// The next piece, in order. `hold`: its time is far from where it was expected, so keep it and ask `settle` when the one after it is there.
    mutating func place(time: Double?, length: Double) -> (silence: Double, hold: Bool) {
        guard let time, let expected = due else { due = (time ?? due).map { $0 + length }; return (0, false) }
        let step = time - expected
        if abs(step) >= Self.jump {
            doubted = (step, time + length, length)
            return (0, true)
        }
        due = time + length
        missing += step
        let forget = Self.forgotten * length
        missing -= max(-forget, min(forget, missing))
        return (take(), false)
    }

    /// Whether the held piece's time was right: the silence to put in front of it. `next`: the time of the piece after it; `picture`: the newest
    /// picture read, in a film.
    mutating func settle(next: Double?, picture: Double? = nil) -> Double {
        guard let held = doubted, let expected = due else { return 0 }
        doubted = nil
        let clockMoved = abs(held.step) > Self.longest
        guard let next, abs(next - held.end) < Self.jump, clockMoved || held.step > 0 && held.end <= (picture ?? .infinity) + Self.ahead else {
            // A wild time, or one from before: the piece counts by its samples, as if it had none.
            due = expected + held.length
            return 0
        }
        due = held.end
        if !clockMoved { missing += held.step }
        return take()
    }

    private mutating func take() -> Double {
        guard missing >= Self.jump else { return 0 }
        defer { missing = 0 }
        return missing
    }
}
