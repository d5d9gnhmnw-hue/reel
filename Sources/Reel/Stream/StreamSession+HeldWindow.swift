import Foundation

extension StreamSession {
    /// What the store holds, on the stream's own clock. The made-seconds counter (how far the source was read) runs ahead of this by the segment
    /// still being filled, so a seek rule must use this window, not that counter.
    var heldWindow: (start: Double, end: Double) { store.heldWindow }

    /// Whether `relative` (seconds on the stream's clock) can be reached by one seek message: at least a second after the start of what the playlist
    /// lists and two seconds before its end, so the receiver is never sent to a spot that is about to be dropped or not there yet. A stream that has
    /// made its whole file has nothing more to come, so every listed spot up to its end can be reached.
    func canSeekInside(_ relative: Double) -> Bool {
        let window = store.listedWindow
        let margin = store.isFinished ? 0.0 : 2.0
        return relative >= window.start + 1 && relative <= window.end - margin
    }
}
