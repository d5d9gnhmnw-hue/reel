import CFFmpeg
import Foundation

/// Raw audio streams (MLP, TrueHD, some DTS and AC-3 files) carry no length: libavformat reports none and the time bar
/// would read 0:00. The length is found by reading the packets of the file (no decoding), within a time limit.
enum MusicDuration {
    /// Wall-clock limit for one scan (a very large file on a slow disk gives up and keeps "unknown").
    static let timeLimit: TimeInterval = 2.5

    static func scan(_ url: URL, limit: TimeInterval = timeLimit) -> Double? {
        guard url.isFileURL, let reader = try? Demuxer(url: url), let stream = reader.info.audioStreams.first else { return nil }
        reader.setActiveStreams([stream.index])
        let base = reader.timeBase(stream.index)
        let started = Date()
        var end: Double?
        var counted = 0.0
        var packets = 0
        while Date().timeIntervalSince(started) < limit {
            guard case .packet(let packet) = reader.readPacket() else { break }
            guard packet.streamIndex == stream.index else { continue }
            packets += 1
            let stamp = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
            let length = packet.duration > 0 ? FFmpeg.seconds(packet.duration, base) ?? 0 : 0
            if let s = FFmpeg.seconds(stamp, base) {
                end = max(end ?? 0, s - reader.startOffsetSeconds + length)
            } else if length > 0 {
                counted += length
                end = max(end ?? 0, counted)
            }
            if Date().timeIntervalSince(started) >= limit { return nil }   // did not reach the end: do not report a part as the whole
        }
        guard Date().timeIntervalSince(started) < limit else { return nil }
        return end.flatMap { $0 > 0 ? $0 : nil }
    }
}
