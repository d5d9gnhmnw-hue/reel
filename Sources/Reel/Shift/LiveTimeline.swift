import Foundation

/// The part of a source's timeline that exists and may still be changing: a live stream with a rewind buffer, or a file that is still being written.
struct LiveTimeline: Equatable {
    enum Kind: Equatable { case timeShift, growingFile }
    var kind: Kind
    /// The earliest place that can be reached (the buffer's start), and the newest (the live edge, or the file's end so far), in seconds.
    var start: Double
    var end: Double
    /// The source has finished (the stream ended, the file stopped growing).
    var isFinished = false
    /// A list brings whole pieces: the edge jumps on by this many seconds at a time (0 for a stream that comes evenly).
    var piece = 0.0

    /// How far `position` is behind the newest picture.
    func behind(_ position: Double) -> Double { max(0, end - position) }
    /// Within this many seconds of the edge counts as "live".
    static let liveTolerance = 4.0
    func isAtEdge(_ position: Double) -> Bool { behind(position) <= Self.liveTolerance + piece }
}

extension Demuxer {
    /// The timeline of a buffered live stream or a growing file; nil for everything else.
    var liveTimeline: LiveTimeline? {
        if let shift {
            let r = shift.store.readout()
            return LiveTimeline(kind: .timeShift, start: r.startTime, end: max(r.endTime, r.startTime), isFinished: shift.store.ended, piece: shift.usualWait.rounded(.up))
        }
        return growth?.timeline
    }
}
