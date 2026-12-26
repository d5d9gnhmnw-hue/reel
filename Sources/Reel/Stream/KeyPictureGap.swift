import CFFmpeg
import Foundation

/// How far apart a video's key pictures are. A stream can only start a piece at a key picture, so a copy of a video with one key picture every
/// 40 s makes pieces of 40 s: a receiver waits that long for the first one and cannot move inside it. Such a video is converted instead (the
/// encoder makes a key picture every 2 s). Only the packets' own flags are read; nothing is decoded.
enum KeyPictureGap {
    struct Result: Equatable, Sendable {
        /// The longest wait between two key pictures in what was read (seconds), counting the start of the file as one.
        var longestGap: Double
        var keyPictures: Int
        /// Seconds of the file that were read.
        var scannedSeconds: Double
    }

    /// Longer than this and a copy is not offered: five of the stream's two-second pieces.
    static let tolerableGap = 8.0
    static let scanSeconds = 120.0
    static let scanPackets = 40_000

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Result] = [:]

    /// (Each title of a disc, "#title=3", has its own.)
    private static func key(_ url: URL, _ videoIndex: Int? = nil) -> String {
        url.path + "#\(url.fragment ?? "")|" + String(videoIndex ?? -1) + "|" + String((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0)
    }

    /// What an earlier `measure` found for this file (nil if it was not measured yet): safe to call as often as a view likes.
    static func cached(_ url: URL?, videoIndex: Int? = nil) -> Result? {
        guard let url, url.isFileURL else { return nil }
        lock.lock(); defer { lock.unlock() }
        return cache[key(url, videoIndex)]
    }

    /// The same two, for the picture track the player and the plan use (`primaryVideo`), not the one FFmpeg would call best: a file with a cover picture
    /// or a second video track can have a different one, and the wait between key pictures must be that of the track that is sent.
    static func cached(_ url: URL?, info: MediaInfo?) -> Result? { cached(url, videoIndex: info?.primaryVideo?.index) }
    static func measure(url: URL, info: MediaInfo?) -> Result? { measure(url: url, videoIndex: info?.primaryVideo?.index) }

    /// Reads up to two minutes of packets (a few milliseconds for a local file). Nil for something that cannot be read.
    static func measure(url: URL, videoIndex: Int? = nil) -> Result? {
        guard url.isFileURL else { return nil }
        if let hit = cached(url, videoIndex: videoIndex) { return hit }
        guard let demuxer = try? Demuxer(url: url, sharesNetworkSession: false) else { return nil }
        let index = videoIndex ?? Int(av_find_best_stream(demuxer.context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        // The number comes from what the player learned when it opened the file; a file replaced since can have fewer tracks.
        guard index >= 0, index < demuxer.streamCount else { return nil }
        demuxer.setActiveStreams([index])
        let base = demuxer.timeBase(index)
        let origin = demuxer.startOffsetSeconds
        var lastKey: Double?
        var longest = 0.0, keys = 0, packets = 0
        var latest = 0.0
        loop: while packets < scanPackets {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == index else { continue }
                packets += 1
                let ts = p.pointer.pointee.pts != REEL_AV_NOPTS_VALUE ? p.pointer.pointee.pts : p.pointer.pointee.dts
                guard ts != REEL_AV_NOPTS_VALUE, let seconds = FFmpeg.seconds(ts, base) else { continue }
                let t = max(0, seconds - origin)
                latest = max(latest, t)
                if p.pointer.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                    keys += 1
                    longest = max(longest, t - (lastKey ?? 0))
                    lastKey = t
                }
                if latest >= scanSeconds { break loop }
            default: break loop
            }
        }
        guard packets > 0 else { return nil }
        // The stretch after the last key picture counts too (a file that has just one).
        longest = max(longest, latest - (lastKey ?? 0))
        let result = Result(longestGap: longest, keyPictures: keys, scannedSeconds: latest)
        lock.lock(); cache[key(url, videoIndex)] = result; if cache.count > 64 { cache.removeAll() }; lock.unlock()
        return result
    }

    /// The sentence for the sheet and the report.
    static func sentence(_ r: Result) -> String {
        String(format: "the video has a key picture only every %.0f s", r.longestGap)
    }
}
