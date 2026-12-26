import CFFmpeg
import Foundation

/// Finds out whether a video's pictures are really interlaced, so Convert can deinterlace by itself (the "Automatic" choice). The container's
/// field-order tag is only a hint, and it can be wrong either way (see Fixtures/progressive-tagged-interlaced.mkv), so the first pictures are
/// decoded and the decoder's own per-picture flags decide. A file whose header says "progressive" is not opened at all.
enum InterlaceDetector {
    struct Verdict: Equatable, Sendable {
        var interlaced: Bool
        var framesChecked: Int
        var interlacedFrames: Int
        /// "interlaced (31 of 32 pictures flagged)", "progressive (header says so)": one plain line for the sheet and the reports.
        var text: String
    }

    /// How many pictures are looked at, and the share that must be flagged.
    static let framesToCheck = 24
    static let requiredShare = 0.5

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Verdict] = [:]

    /// Cached per file and modification time: the sheet asks again on every change of a choice.
    static func detect(info: MediaInfo) -> Verdict? {
        guard let video = info.primaryVideo else { return nil }
        return detect(video: video, url: info.url)
    }

    /// The stream is part of it: the programs of one broadcast capture are judged each by itself. So is the title of a disc ("#title=3").
    private static func cacheKey(_ url: URL, _ stream: Int) -> String {
        url.path + "#\(url.fragment ?? "")|\(stream)|" + String((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0)
    }

    /// What `detect` found before, without decoding anything (nil: not looked at yet). Safe on the main thread.
    static func cachedVerdict(video: StreamInfo, url: URL) -> Verdict? {
        if video.fieldOrderHint == "progressive" { return Verdict(interlaced: false, framesChecked: 0, interlacedFrames: 0, text: "progressive (the file says so)") }
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cache[cacheKey(url, video.index)]
    }

    static func detect(video: StreamInfo, url: URL) -> Verdict? {
        if video.fieldOrderHint == "progressive" { return Verdict(interlaced: false, framesChecked: 0, interlacedFrames: 0, text: "progressive (the file says so)") }
        let key = cacheKey(url, video.index)
        cacheLock.lock()
        if let hit = cache[key] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        guard let verdict = detect(url: url, streamIndex: video.index) else { return nil }
        cacheLock.lock(); if cache.count >= 64 { cache.removeAll() }; cache[key] = verdict; cacheLock.unlock()
        return verdict
    }

    static func detect(url: URL, streamIndex: Int? = nil) -> Verdict? {
        guard url.isFileURL, let demuxer = try? Demuxer(url: url, sharesNetworkSession: false) else { return nil }
        let ic = demuxer.context
        let index = streamIndex ?? Int(av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        guard index >= 0 else { return nil }
        demuxer.setActiveStreams([index])
        let stream = demuxer.stream(index)
        guard let par = stream.pointee.codecpar, let codec = avcodec_find_decoder(par.pointee.codec_id), let ctx = avcodec_alloc_context3(codec) else { return nil }
        var context: UnsafeMutablePointer<AVCodecContext>? = ctx
        defer { avcodec_free_context(&context) }
        guard avcodec_parameters_to_context(ctx, par) >= 0 else { return nil }
        ctx.pointee.thread_count = 1
        guard avcodec_open2(ctx, codec, nil) >= 0, let frame = Frame() else { return nil }
        var checked = 0, flagged = 0
        func drain() {
            while checked < framesToCheck, avcodec_receive_frame(ctx, frame.pointer) >= 0 {
                checked += 1
                if reel_frame_interlaced(frame.pointer) != 0 { flagged += 1 }
                frame.unref()
            }
        }
        var packets = 0
        loop: while checked < framesToCheck, packets < 400 {
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == index else { continue }
                packets += 1
                let r = avcodec_send_packet(ctx, packet.pointer)
                if r < 0, r != REEL_AVERROR_EAGAIN, r != REEL_AVERROR_INVALIDDATA { break loop }
                drain()
            default: break loop
            }
        }
        if checked < framesToCheck, avcodec_send_packet(ctx, nil) >= 0 { drain() }
        guard checked > 0 else { return nil }
        let interlaced = Double(flagged) / Double(checked) >= requiredShare
        let text = interlaced ? "interlaced (\(flagged) of \(checked) pictures flagged)" : "progressive (\(flagged) of \(checked) pictures flagged)"
        return Verdict(interlaced: interlaced, framesChecked: checked, interlacedFrames: flagged, text: text)
    }
}
