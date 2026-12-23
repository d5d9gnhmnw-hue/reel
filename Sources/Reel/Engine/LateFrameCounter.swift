import Foundation

/// Counts video frames that reached the renderer after their presentation time had already passed.
/// Thread-safe: the feeder queue records, the main thread reads. Counts belong to a file and
/// survive seeks; `reset()` only restarts the grace period.
final class LateFrameCounter: @unchecked Sendable {
    /// Media-clock seconds of steady playback to wait before counting, so the first frames of a
    /// session (prebuffering, the frame shown at a seek target, a clock still ramping) never count.
    static let gracePeriod = 0.25

    /// Pure decision. `runningSince` is the clock time at which playback was first seen running
    /// in this session (nil = not running yet). Returns whether the frame counts as late.
    static func isLate(presentation: Double, duration: Double, clock: Double, rate: Float, runningSince: Double?) -> Bool {
        guard rate > 0, let runningSince, clock - runningSince >= gracePeriod else { return false }
        guard presentation.isFinite, clock.isFinite else { return false }
        let half = max(duration.isFinite ? duration : 0, 0) / 2
        return clock - presentation > half
    }

    private let lock = NSLock()
    private var _late = 0
    private var _considered = 0
    private var runningSince: Double?

    var late: Int { lock.lock(); defer { lock.unlock() }; return _late }
    /// Frames that were checked (counting was active).
    var considered: Int { lock.lock(); defer { lock.unlock() }; return _considered }

    /// Call at every video enqueue with the clock's current time and rate.
    func note(presentation: Double, duration: Double, clock: Double, rate: Float) {
        lock.lock(); defer { lock.unlock() }
        if rate <= 0 || !clock.isFinite { runningSince = nil; return }
        if runningSince == nil { runningSince = clock }
        let counting = clock - (runningSince ?? clock) >= Self.gracePeriod
        if counting { _considered += 1 }
        if Self.isLate(presentation: presentation, duration: duration, clock: clock, rate: rate, runningSince: runningSince) {
            _late += 1
        }
    }

    /// A seek or restart: start the grace period over; keep the counts.
    func reset() {
        lock.lock(); runningSince = nil; lock.unlock()
    }
}
