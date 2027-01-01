import CFFmpeg
import Foundation

/// A screen recording sends a picture only when something changes. What is on screen where a cut begins was sent before the cut, and what is on screen
/// where it ends stands there until then; filters that cut by time know neither. This hands them both on as pictures of their own, which then go the same
/// way as every other picture. A film with ten pictures a second or more is not touched, whatever rate it states: its pictures lie within a tenth of a
/// second of both ends.
/// All times are in the source stream's own time base.
final class StandingPicture {
    /// How long the last picture may last in what is made: a slide show states a picture every twenty seconds.
    static let longest = 0.1
    typealias Feed = (UnsafeMutablePointer<AVFrame>) throws -> Void

    /// Where the cut begins and ends; nil: at the film's own start or end.
    private let start: Int64?
    private let end: Int64?
    /// How long the last picture lasts in what is made, and the tenth of a second a picture may stay away from an end before another takes its place.
    /// (Not the stated rate: a phone's 30 uneven pictures a second can state 120.)
    private let period: Int64
    private let moment: Int64
    /// The length of a picture at the stated rate.
    private let stated: Int64
    /// What a time rounded to whole milliseconds may be off.
    private let slack: Int64
    /// Begin with the picture that is on screen at the start even when the next one comes within a tenth of a second (a GIF: the first picture is
    /// the one that was asked for).
    private let exactStart: Bool
    private let before = Frame()
    private var hasBefore = false
    private let last = Frame()
    private var hasLast = false
    private var closed = false

    init(start: Int64?, end: Int64?, timeBase: AVRational, rate: AVRational, exactStart: Bool = false) {
        self.exactStart = exactStart
        self.start = start
        self.end = end
        func ticks(_ seconds: Double) -> Int64 { Int64((seconds / max(1e-12, FFmpeg.rationalDouble(timeBase))).rounded()) }
        let made = FFmpeg.rationalDouble(rate)
        stated = max(1, ticks(made > 0 ? 1 / made : 1.0 / 30))
        moment = max(1, ticks(Self.longest))
        period = min(stated, moment)
        slack = max(1, ticks(0.0015))
    }

    /// Every picture of the source, in the order they are shown.
    func take(_ f: UnsafeMutablePointer<AVFrame>, _ feed: Feed) throws {
        let pts = f.pointee.pts
        guard pts != REEL_AV_NOPTS_VALUE else { try feed(f); return }
        if let start, pts < start { hasBefore = keep(f, in: before); return }
        try open(next: pts, feed)
        if let end, pts >= end { try close(at: end, feed) }
        // Kept before it goes on: the filters take a picture's data with them.
        if end.map({ pts < $0 }) ?? true { hasLast = keep(f, in: last) }
        try feed(f)
    }

    /// The source is finished (or read far past the cut). `readTo`: where the last thing read from it ends; a file that was cut short has nothing behind
    /// that, whatever length it states.
    func finish(readTo: Int64? = nil, _ feed: Feed) throws {
        if let start, let readTo, readTo <= start { return }
        try open(next: nil, feed)
        if let end { try close(at: min(end, readTo ?? end), feed) }
        else if hasLast, let f = last?.pointer { try close(at: f.pointee.pts + (f.pointee.duration > 0 ? f.pointee.duration : stated), feed) }
    }

    /// The picture on screen at the start of the cut, when the next one is not there at once.
    private func open(next: Int64?, _ feed: Feed) throws {
        guard hasBefore, let start, let before else { return }
        hasBefore = false
        defer { before.unref() }
        guard next.map({ $0 - start > (exactStart ? slack : moment + slack) }) ?? true else { return }
        let f = before.pointer
        if f.pointee.duration > 0 { f.pointee.duration = max(1, f.pointee.pts + f.pointee.duration - start) }
        f.pointee.pts = start
        hasLast = keep(f, in: last)
        try feed(f)
    }

    /// The picture on screen at the end once more, one picture before it: without it the last one is given the length of an ordinary picture.
    private func close(at end: Int64, _ feed: Feed) throws {
        guard !closed, hasLast, let last else { return }
        closed = true
        let f = last.pointer
        guard end - f.pointee.pts > moment + slack else { return }
        f.pointee.pts = end - period
        f.pointee.duration = period
        try feed(f)
    }

    private func keep(_ f: UnsafeMutablePointer<AVFrame>, in frame: Frame?) -> Bool {
        guard let frame else { return false }
        frame.unref()
        return av_frame_ref(frame.pointer, f) >= 0
    }
}
