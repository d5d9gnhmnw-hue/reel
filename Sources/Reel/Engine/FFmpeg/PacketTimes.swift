import CFFmpeg

/// Times of a damaged file or a bad link. One wrong byte can make any number of a packet's time, and a sum with one near the largest number there is would end the
/// app. Every reader of packets calls one of these right after the read, before anything is worked out from the times.
extension Demuxer {
    /// 100 billion seconds in ticks of `timeBase`. Nothing has such a time (a live stream that counts from 1970 is at 1.8 billion), and it still fits in
    /// microseconds. In very fine steps it is `most`, so that sums fit.
    private static func limit(_ timeBase: AVRational, most: Int64) -> Int64 {
        guard timeBase.num > 0, timeBase.den > 0 else { return most }
        return Int64(min(1e11 * Double(timeBase.den) / Double(timeBase.num), Double(most)))
    }

    /// An impossible time becomes "no time", and an impossible length the longest there is. `ogg`: a page of a damaged or badly made Ogg file is held to less.
    /// true: the packet had one.
    @discardableResult
    static func dropImpossibleTimes(_ p: UnsafeMutablePointer<AVPacket>, _ timeBase: AVRational, ogg: Bool = false) -> Bool {
        let had = (p.pointee.pts != REEL_AV_NOPTS_VALUE, p.pointee.dts != REEL_AV_NOPTS_VALUE)
        let latest = limit(timeBase, most: ogg ? 1 << 55 : 1 << 61)
        if p.pointee.pts.magnitude > latest.magnitude { p.pointee.pts = REEL_AV_NOPTS_VALUE }
        if p.pointee.dts.magnitude > latest.magnitude { p.pointee.dts = REEL_AV_NOPTS_VALUE }
        limitLength(p, timeBase)
        if ogg { p.pointee.duration = min(max(0, p.pointee.duration), 1 << 40) }
        return had.0 && p.pointee.pts == REEL_AV_NOPTS_VALUE || had.1 && p.pointee.dts == REEL_AV_NOPTS_VALUE
    }

    /// The same for Convert, which puts a wild time in order as it writes and refuses a picture that has none: it is only brought within reach of sums.
    static func limitTimes(_ p: UnsafeMutablePointer<AVPacket>, _ timeBase: AVRational) {
        let latest: Int64 = 1 << 61
        if p.pointee.pts != REEL_AV_NOPTS_VALUE { p.pointee.pts = min(max(-latest, p.pointee.pts), latest) }
        if p.pointee.dts != REEL_AV_NOPTS_VALUE { p.pointee.dts = min(max(-latest, p.pointee.dts), latest) }
        limitLength(p, timeBase)
    }

    /// Four of them still fit (`PresentationTimes` asks for that). A length below zero means something (a subtitle whose end is not known) and stays.
    private static func limitLength(_ p: UnsafeMutablePointer<AVPacket>, _ timeBase: AVRational) {
        let longest = limit(timeBase, most: 1 << 60)
        p.pointee.duration = min(max(-longest, p.pointee.duration), longest)
    }
}

/// Decode times of copied pictures that are stored in another order than they are shown (`delay` of them are kept back), after a time was dropped. FFmpeg works
/// them out from the latest times it saw, and one far ahead stays among those for good: from then on each picture says it is decoded when it is shown, which
/// goes back and forth, and no writer takes that. Until Reel dropped a time (`dropped`), nothing is changed; after it only a decode time that is the shown one.
struct DecodeTimes {
    private var latest: [Int64] = [], last = Int64.min, isLost = false

    /// false: a picture that lost its time, which cannot be placed among the others. Without a drop such a picture is the writer's to refuse: many healthy
    /// broadcast files have a time for every second picture only, and a copy without the others falls apart.
    mutating func order(_ p: UnsafeMutablePointer<AVPacket>, delay: Int32, dropped: Bool) -> Bool {
        guard delay > 0 else { return true }
        if dropped { isLost = true }
        let shown = p.pointee.pts
        if shown == REEL_AV_NOPTS_VALUE, p.pointee.dts == REEL_AV_NOPTS_VALUE { return !dropped }
        if shown != REEL_AV_NOPTS_VALUE {
            latest = Array((latest + [shown]).sorted().suffix(Int(delay) + 1))
            // The first pictures after a jump have no decode time yet: there the writer counts back from the shown ones, which fits FFmpeg's next.
            if isLost, p.pointee.dts == shown || p.pointee.dts == REEL_AV_NOPTS_VALUE && latest.count > Int(delay) { p.pointee.dts = min(shown, max(latest[0], last + 1)) }
        }
        if p.pointee.dts != REEL_AV_NOPTS_VALUE { last = p.pointee.dts }
        return true
    }
}
