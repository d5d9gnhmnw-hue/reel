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

    /// Whether the two fields of a picture show two moments: a few pictures at four places of the film, most of a second of decoding at most.
    /// The rows of one field are laid into the picture before and into the one after. Where the fields are two moments, one of the two is nearer.
    static func fieldsLieApart(url: URL, streamIndex: Int, interrupt: IOInterruptToken? = nil) -> Bool {
        guard let demuxer = try? Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: false) else { return false }
        demuxer.setActiveStreams([streamIndex])
        guard let par = demuxer.stream(streamIndex).pointee.codecpar, let codec = avcodec_find_decoder(par.pointee.codec_id), let ctx = avcodec_alloc_context3(codec) else { return false }
        var context: UnsafeMutablePointer<AVCodecContext>? = ctx
        defer { avcodec_free_context(&context) }
        guard avcodec_parameters_to_context(ctx, par) >= 0 else { return false }
        ctx.pointee.thread_count = 4
        guard avcodec_open2(ctx, codec, nil) >= 0, let frame = Frame() else { return false }
        let length = demuxer.info.duration
        var apart = 0, whole = 0
        for place in length > 8 ? [0, 0.25, 0.5, 0.75] : [0] {
            if place > 0 { guard (try? demuxer.seek(to: length * place)) != nil else { break }; avcodec_flush_buffers(ctx) }
            var last: [FieldRows] = [], packets = 0, ended = false
            while last.count < 8, !ended {
                if packets < 120, case .packet(let packet) = demuxer.readPacket() {
                    guard packet.streamIndex == streamIndex else { continue }
                    packets += 1
                    _ = avcodec_send_packet(ctx, packet.pointer)
                } else { ended = true; _ = avcodec_send_packet(ctx, nil) }
                while last.count < 8, avcodec_receive_frame(ctx, frame.pointer) >= 0 { if let rows = FieldRows(frame.pointer) { last.append(rows) }; frame.unref() }
            }
            for i in last.indices.dropFirst().dropLast() {
                switch last[i].lieApart(before: last[i - 1], after: last[i + 1]) { case true?: apart += 1; case false?: whole += 1; case nil: break }
            }
            avcodec_flush_buffers(ctx)
            if apart >= 4, apart > whole { return true }
            if apart == 0, whole >= 10 { return false }   // two places with movement say the same
        }
        return apart >= 2 && apart > whole
    }

    /// Every fourth point of a picture's brightness, all rows.
    private struct FieldRows {
        let width: Int, height: Int
        var at: [Int32]

        init?(_ f: UnsafeMutablePointer<AVFrame>) {
            guard let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: f.pointee.format)), let plane = f.pointee.data.0 else { return nil }
            let wide = desc.pointee.comp.0.depth > 8, step = Int(desc.pointee.comp.0.step), stride = Int(f.pointee.linesize.0)
            guard f.pointee.width >= 16, f.pointee.height >= 16, stride > 0, step == (wide ? 2 : 1) else { return nil }
            width = Int(f.pointee.width) / 4; height = Int(f.pointee.height)
            at = [Int32](repeating: 0, count: width * height)
            at.withUnsafeMutableBufferPointer { to in
                for y in 0..<height {
                    let row = UnsafeRawPointer(plane + y * stride)
                    for x in 0..<width { to[y * width + x] = wide ? Int32(row.load(fromByteOffset: x * 8, as: UInt16.self)) : Int32(row.load(fromByteOffset: x * 4, as: UInt8.self)) }
                }
            }
        }

        /// nil: nothing moves here, or not enough to tell.
        func lieApart(before: FieldRows, after: FieldRows) -> Bool? {
            guard before.at.count == at.count, after.at.count == at.count else { return nil }
            var one = 0, other = 0, own = 0
            at.withUnsafeBufferPointer { c in before.at.withUnsafeBufferPointer { p in after.at.withUnsafeBufferPointer { n in
                for y in 1..<(height - 1) {
                    var b = 0, a = 0
                    for i in (y * width)..<((y + 1) * width) {
                        let around = c[i - width] + c[i + width]
                        b += Int(abs(around - 2 * p[i])); a += Int(abs(around - 2 * n[i])); own += Int(abs(around - 2 * c[i]))
                    }
                    if y & 1 == 0 { one += b; other += a } else { one += a; other += b }
                }
            } } }
            if Double(max(one, other)) > 1.04 * Double(min(one, other)) { return true }
            return Double(min(one, other)) > 1.5 * Double(own) ? false : nil
        }
    }
}
