import CFFmpeg
import Foundation

/// Raw audio streams (MLP, TrueHD, some DTS and AC-3 files) carry no length: libavformat reports none and the time bar
/// would read 0:00. The length is found by reading the packets of the file (no decoding), within a time limit.
/// The same for films that say none (HybridEngine+Length.swift).
enum MusicDuration {
    /// Wall-clock limit for one scan (a very large file on a slow disk gives up and keeps "unknown").
    static let timeLimit: TimeInterval = 2.5

    /// `streams`: the ones that count (none: the first sound track). Where the packets have no times there must be only one, because their lengths are added up.
    static func scan(_ url: URL, streams: Set<Int> = [], limit: TimeInterval = timeLimit, interrupt: IOInterruptToken? = nil) -> Double? {
        guard url.isFileURL, let reader = try? Demuxer(url: url, interrupt: interrupt) else { return nil }
        let wanted = streams.isEmpty ? Set(reader.info.audioStreams.prefix(1).map(\.index)) : streams
        guard !wanted.isEmpty, wanted.allSatisfy({ $0 < reader.streamCount }) else { return nil }
        reader.setActiveStreams(wanted)
        let started = Date()
        var end: Double?
        var counted = 0.0
        var packets = 0
        while Date().timeIntervalSince(started) < limit {
            let read = reader.readPacket()
            // A drive that went away: what was read up to there is not the length.
            if case .failure(let code) = read, ResilienceWording.isDriveGone(code: code) { return nil }
            guard case .packet(let packet) = read else { break }
            guard wanted.contains(packet.streamIndex) else { continue }
            let base = reader.timeBase(packet.streamIndex)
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
        guard Date().timeIntervalSince(started) < limit, interrupt?.isCancelled != true else { return nil }
        return end.flatMap { $0 > 0 ? $0 : nil }
    }
}
