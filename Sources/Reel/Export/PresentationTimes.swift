import CFFmpeg
import Foundation

/// Works out the presentation times of copied pictures that have only a decode time (old AVI, DVD program streams), the way FFmpeg's
/// AVFMT_FLAG_GENPTS does, but never waits past a jump of the clock: FFmpeg holds the last picture before a restarted clock until a
/// later decode time passes it, which gave it the next part's time, or kept the whole rest of a title in memory.
/// Packets come out in the order they were read. Only pictures that are copied are given times; re-encoded ones have the decoder's own.
final class PresentationTimes {
    /// A copied picture track, or nil for any other stream.
    typealias Video = (timeBase: AVRational, reordersNAL: Bool)

    private struct Track {
        var lastDTS: Int64?
        var waiting: [Packet] = []
        /// H.264 or HEVC whose first key picture says no time: FFmpeg's rule would put every picture out of order (it cannot tell which
        /// ones are B-pictures), so nothing is filled in and the writer refuses the file.
        var cannotTime = false
        var sawKey = false
    }

    private let video: (Int) -> Video?
    private var tracks: [Int: Track] = [:]
    private var queue: [Packet] = []
    private var waiting: Set<ObjectIdentifier> = []
    private var end: Int32?
    /// A track of this source cannot be timed (see `Track.cannotTime`).
    private(set) var cannotTime = false
    /// The most packets kept back; past it the oldest waiting picture is given a time from what is known.
    static let limit = 600

    init(video: @escaping (Int) -> Video?) { self.video = video }

    /// The next packet with its result code. `read` hands out the source's packets; an error or the end comes out after everything kept.
    func next(_ read: () -> (Packet, Int32)?) -> (Packet, Int32)? {
        while true {
            if let head = queue.first, !waiting.contains(ObjectIdentifier(head)) { queue.removeFirst(); return (head, 0) }
            if let code = end {
                if !queue.isEmpty { finishAll(); continue }
                end = nil
                guard let packet = Packet() else { return nil }
                return (packet, code)
            }
            guard let (packet, code) = read() else { return nil }
            if code < 0 { end = code; continue }
            add(packet)
            if queue.count > Self.limit, let head = queue.first { finish(head.streamIndex) }
        }
    }

    /// A new connection or a seek: what was known about the clock no longer holds.
    func restartClock() {
        finishAll()
        for i in tracks.keys { tracks[i]?.lastDTS = nil }
    }

    private func add(_ packet: Packet) {
        let index = packet.streamIndex
        queue.append(packet)
        guard let kind = video(index) else { return }
        var track = tracks[index] ?? Track()
        defer { tracks[index] = track }
        if packet.isKeyframe, !track.sawKey {
            track.sawKey = true
            if kind.reordersNAL, packet.pts == REEL_AV_NOPTS_VALUE { track.cannotTime = true; cannotTime = true; release(&track) }
        }
        let dts = packet.dts
        guard !track.cannotTime, dts != REEL_AV_NOPTS_VALUE else { return }
        if let last = track.lastDTS {
            // A second (or four pictures, for a slide show) either way is another clock: what waits ends with the old one.
            let second = Int64(max(1, kind.timeBase.den)) / Int64(max(1, kind.timeBase.num))
            if dts < last || dts - last > max(second, 4 * max(0, packet.duration)) { finish(&track) }
        }
        // FFmpeg's rule: a picture is shown when the next one that is not a B-picture (shown when decoded) is decoded.
        if packet.pts != dts {
            track.waiting.removeAll { held in
                guard held.dts < dts else { return false }
                held.pointer.pointee.pts = dts
                waiting.remove(ObjectIdentifier(held))
                return true
            }
        }
        track.lastDTS = dts
        if packet.pts == REEL_AV_NOPTS_VALUE {
            track.waiting.append(packet)
            waiting.insert(ObjectIdentifier(packet))
        }
    }

    /// No later picture will say: each waiting one is shown after the last picture of its clock.
    private func finish(_ track: inout Track) {
        for held in track.waiting {
            held.pointer.pointee.pts = max(held.dts, track.lastDTS ?? held.dts) + max(0, held.duration)
        }
        release(&track)
    }

    private func release(_ track: inout Track) {
        for held in track.waiting { waiting.remove(ObjectIdentifier(held)) }
        track.waiting.removeAll()
    }

    private func finish(_ index: Int) {
        guard var track = tracks[index] else { return }
        finish(&track)
        tracks[index] = track
    }

    private func finishAll() { for i in Array(tracks.keys) { finish(i) } }

    /// What `video` answers for a stream of an opened source.
    static func video(_ stream: UnsafeMutablePointer<AVStream>?) -> Video? {
        guard let stream, stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { return nil }
        let par = stream.pointee.codecpar.pointee
        guard par.codec_type == AVMEDIA_TYPE_VIDEO else { return nil }
        return (stream.pointee.time_base, par.video_delay > 0 && [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC].contains(par.codec_id))
    }
}
