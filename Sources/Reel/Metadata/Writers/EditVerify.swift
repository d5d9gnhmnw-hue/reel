import CFFmpeg
import CryptoKit
import Foundation

/// Reads the original and the new file side by side with FFmpeg and refuses any difference outside what was edited: every stream's
/// codec facts (size, color, HDR, Dolby Vision, rotation, pixel shape, 3D and 360° marks), its language and marks, and every packet.
enum EditVerify {
    private final class Reader {
        var context: UnsafeMutablePointer<AVFormatContext>?
        var packet = av_packet_alloc()

        init(_ url: URL, interrupt: IOInterruptToken) throws {
            context = avformat_alloc_context()
            context?.pointee.interrupt_callback.callback = reel_interrupt_callback
            context?.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(interrupt.flag)
            var options: OpaquePointer?
            av_dict_set(&options, "protocol_whitelist", "file", 0)
            defer { av_dict_free(&options) }
            guard avformat_open_input(&context, url.path, nil, &options) >= 0, avformat_find_stream_info(context, nil) >= 0 else { throw EditSource.damaged }
        }

        deinit {
            av_packet_free(&packet)
            avformat_close_input(&context)
        }

        var streams: [UnsafeMutablePointer<AVStream>] { (0..<Int(context!.pointee.nb_streams)).compactMap { context!.pointee.streams[$0] } }

        /// The next packet of a compared stream; nil at the end.
        func next(_ map: [Int32: Int], interrupt: IOInterruptToken) throws -> Int? {
            while true {
                av_packet_unref(packet)
                let result = av_read_frame(context, packet)
                if interrupt.isCancelled { throw MetadataEditError("Canceled. The file was not changed.") }
                if result == REEL_AVERROR_EOF { return nil }
                guard result >= 0, packet!.pointee.flags & AV_PKT_FLAG_CORRUPT == 0 else { throw EditSource.damaged }
                if let slot = map[packet!.pointee.stream_index] { return slot }
            }
        }
    }

    private static func isCover(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        if stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 { return true }
        guard stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT,
              FFmpeg.dictionaryValue(stream.pointee.metadata, "mimetype")?.lowercased().hasPrefix("image/") == true else { return false }
        let name = FFmpeg.dictionaryValue(stream.pointee.metadata, "filename")?.lowercased()
        return name.map { n in ["cover", "poster", "folder"].contains { n.hasPrefix($0) } } ?? true
    }

    /// Covers and MP4 chapter lists are checked on their own.
    private static func compared(_ reader: Reader) -> [UnsafeMutablePointer<AVStream>] {
        let chapters = reader.context!.pointee.nb_chapters > 0
        let mp4 = reader.context!.pointee.iformat.map { String(cString: $0.pointee.name).contains("mov") } ?? false
        return reader.streams.filter { stream in
            if isCover(stream) { return false }
            let type = stream.pointee.codecpar.pointee.codec_type
            if mp4, stream.pointee.discard == AVDISCARD_ALL, type != AVMEDIA_TYPE_VIDEO, type != AVMEDIA_TYPE_AUDIO, chapters { return false }
            // A chapter list just removed leaves no track; one just added must not count as a new one.
            if mp4, type == AVMEDIA_TYPE_DATA, FFmpeg.dictionaryValue(stream.pointee.metadata, "handler_name") == "Chapter text" { return false }
            return true
        }
    }

    private static func bytes(_ pointer: UnsafeMutablePointer<UInt8>?, _ count: Int) -> String {
        guard let pointer, count > 0 else { return "none" }
        return SHA256.hash(data: UnsafeRawBufferPointer(start: pointer, count: count)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Every fact of a stream, by name.
    private static func facts(_ stream: UnsafeMutablePointer<AVStream>, ignoring keys: Set<String>, mp4: Bool) -> [(String, String)] {
        let s = stream.pointee, p = s.codecpar.pointee
        func r(_ v: AVRational) -> String { "\(v.num)/\(v.den)" }
        var out: [(String, String)] = [
            ("kind", "\(p.codec_type.rawValue)"), ("codec", "\(p.codec_id.rawValue)"), ("codec tag", "\(p.codec_tag)"), ("codec data", bytes(p.extradata, Int(p.extradata_size))),
            ("format", "\(p.format)"), ("profile", "\(p.profile)"), ("level", "\(p.level)"), ("size", "\(p.width)x\(p.height)"), ("pixel shape", r(p.sample_aspect_ratio)),
            ("track pixel shape", r(s.sample_aspect_ratio)), ("scan", "\(p.field_order.rawValue)"), ("color range", "\(p.color_range.rawValue)"),
            ("color primaries", "\(p.color_primaries.rawValue)"), ("transfer", "\(p.color_trc.rawValue)"), ("color matrix", "\(p.color_space.rawValue)"),
            ("chroma location", "\(p.chroma_location.rawValue)"), ("sample rate", "\(p.sample_rate)"), ("channels", "\(p.ch_layout.nb_channels)"),
            ("channel layout", withUnsafePointer(to: p.ch_layout) { FFmpeg.channelLayoutDescription($0) }), ("block size", "\(p.block_align)"),
            ("sound priming", "\(p.initial_padding)"), ("sound padding", "\(p.trailing_padding)"), ("seek pre-roll", "\(p.seek_preroll)"),
            ("bit depth", "\(p.bits_per_coded_sample)/\(p.bits_per_raw_sample)"), ("marks", "\(s.disposition)"), ("start", "\(s.start_time)"),
            ("frame rate", r(s.avg_frame_rate)),
        ]
        // FFmpeg's estimate from what it happened to read, not a fact in an MP4 (whose track boxes are compared byte for byte).
        if mp4 { out.removeAll { $0.0 == "frame rate" } }
        for i in 0..<Int(p.nb_coded_side_data) {
            guard let side = p.coded_side_data?[i] else { continue }
            let name = av_packet_side_data_name(side.type).map { String(cString: $0) } ?? "side data \(side.type.rawValue)"
            out.append((name, bytes(side.data, side.size)))
        }
        for row in MediaDetails.tags(of: s.metadata) where !keys.contains(row.label.lowercased()) { out.append(("track \(row.label)", row.value)) }
        return out.sorted { $0.0 < $1.0 }
    }

    /// The name of the first fact that differs, nil when the two files hold the same streams and packets. Also refuses an original that
    /// stops long before the length it announces.
    static func difference(original: URL, new: URL, edited keys: Set<String>, duration: Double, interrupt: IOInterruptToken,
                           progress: (Double) -> Void) throws -> String? {
        let a = try Reader(original, interrupt: interrupt)
        guard let b = try? Reader(new, interrupt: interrupt) else { return "it could not be opened" }
        let left = compared(a), right = compared(b)
        guard left.count == right.count else { return "it has \(right.count) tracks instead of \(left.count)" }
        // Ogg keeps the file's tags on the sound track, so the edited ones differ there.
        for (index, pair) in zip(left, right).enumerated() {
            let mp4 = a.context!.pointee.iformat.map { String(cString: $0.pointee.name).contains("mov") } ?? false
            let one = facts(pair.0, ignoring: keys, mp4: mp4), two = facts(pair.1, ignoring: keys, mp4: mp4)
            let names = Set(one.map(\.0)).symmetricDifference(two.map(\.0))
            if let name = names.sorted().first { return "track \(index + 1) lost or gained \(name)" }
            for (x, y) in zip(one, two) where x.1 != y.1 { return "track \(index + 1) changed its \(x.0)" }
        }
        var mapA: [Int32: Int] = [:], mapB: [Int32: Int] = [:]
        for (slot, stream) in left.enumerated() { mapA[stream.pointee.index] = slot }
        for (slot, stream) in right.enumerated() { mapB[stream.pointee.index] = slot }
        var lastEnd = 0.0
        var seen = 0
        do {
            while true {
                guard let slot = try a.next(mapA, interrupt: interrupt) else {
                    guard try b.next(mapB, interrupt: interrupt) == nil else { return "it has more packets" }
                    break
                }
                guard let other = try b.next(mapB, interrupt: interrupt) else { return "packets are missing" }
                let x = a.packet!.pointee, y = b.packet!.pointee
                guard other == slot, x.pts == y.pts, x.dts == y.dts, x.duration == y.duration, x.size == y.size, x.flags == y.flags,
                      x.size == 0 || memcmp(x.data, y.data, Int(x.size)) == 0 else { return "a packet of track \(slot + 1) changed" }
                // Ogg hands the file's tags to the first packet; tags are checked on their own, by name.
                func sideData(_ packet: AVPacket) -> [AVPacketSideData] {
                    (0..<Int(packet.side_data_elems)).map { packet.side_data[$0] }.filter { $0.type != AV_PKT_DATA_STRINGS_METADATA && $0.type != AV_PKT_DATA_METADATA_UPDATE }
                }
                let extraX = sideData(x), extraY = sideData(y)
                guard extraX.count == extraY.count else { return "extra data of a packet in track \(slot + 1) changed" }
                for (m, n) in zip(extraX, extraY) {
                    guard m.type == n.type, m.size == n.size, m.size == 0 || memcmp(m.data, n.data, m.size) == 0 else { return "extra data of a packet in track \(slot + 1) changed" }
                }
                let stamp = x.pts != REEL_AV_NOPTS_VALUE ? x.pts : x.dts
                if stamp != REEL_AV_NOPTS_VALUE {
                    let base = left[slot].pointee.time_base
                    let end = (Double(stamp) + Double(max(x.duration, 0))) * av_q2d(base)   // a damaged file can give any two numbers
                    lastEnd = max(lastEnd, end)
                    seen += 1
                    if seen % 500 == 0, duration > 0 { progress(min(1, max(0, end / duration))) }
                }
            }
        }
        // The file ends long before the length it announces: it was cut short (a download that stopped, a copy that did not finish).
        let total = a.context!.pointee.duration > 0 ? Double(a.context!.pointee.duration) / Double(AV_TIME_BASE) : 0
        if total > 0, lastEnd > 0, total - lastEnd > max(total * 0.05, 1) { throw EditSource.damaged }
        return nil
    }
}
