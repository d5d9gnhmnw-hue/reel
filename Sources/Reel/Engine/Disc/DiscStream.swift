import CDisc
import CFFmpeg
import Foundation

/// A disc title as a byte stream the FFmpeg demuxer can read, plus the disc-specific operations the player needs
/// (time seeks, chapters, timeline). DVD titles are MPEG program streams read through libdvdnav; Blu-ray playlists are
/// BDAV transport streams read through libbluray.
protocol DiscStream: AnyObject {
    var source: DiscSource { get }
    var kind: DiscKind { get }
    var layout: DiscLayout { get }
    /// Every title worth offering (see DiscTitle.isMain).
    var titles: [DiscTitle] { get }

    /// Reads up to `capacity` bytes. Returns the count (> 0), 0 at the end of the title, or a negative value on failure
    /// (`DiscStreamResult.interrupted` when the interrupt token fired while waiting).
    func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int, interrupt: IOInterruptToken) -> Int
    /// Moves to the keyframe at or before `seconds` of the title (0 = its start). False when the disc refuses.
    func seek(toSeconds seconds: Double) -> Bool
    /// The disc shows its last picture for a while, or until someone goes on: no more data comes for now.
    var holdsPicture: Bool { get }
    /// Which angle plays, and how many there are.
    func angles() -> (current: Int, total: Int)
    /// Switches angle (takes effect at the next angle boundary on a DVD). False when the disc refuses.
    func setAngle(_ angle: Int) -> Bool
    /// Back to the start of the title.
    func restart() -> Bool
    /// Seconds to add to a packet timestamp whose data began at `position` bytes into the stream, so that timestamps follow
    /// the title's own timeline (discs restart their clocks at clip and VOB boundaries).
    func timelineOffset(atBytePosition position: Int64) -> Double
    /// Lines for the statistics panel ("reading", "sectors read", read errors skipped).
    func statistics() -> [String]
    /// Releases the libraries' handles; further reads fail.
    func close()
}

extension DiscStream {
    var holdsPicture: Bool { false }
}

enum DiscStreamResult {
    /// What `read` returns when the interrupt token fired (FFmpeg's AVERROR_EXIT).
    static let interrupted = -1_414_092_869
}

/// The state the AVIO callbacks reach through their opaque pointer.
final class DiscAVIOBox {
    let stream: DiscStream
    let interrupt: IOInterruptToken
    /// Bytes handed to FFmpeg so far: the position of the next byte, for the timeline lookup.
    var delivered: Int64 = 0

    init(stream: DiscStream, interrupt: IOInterruptToken) {
        self.stream = stream
        self.interrupt = interrupt
    }
}

private let discAVIORead: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32 = { opaque, buffer, size in
    guard let opaque, let buffer, size > 0 else { return Int32(truncatingIfNeeded: -22) }
    let box = Unmanaged<DiscAVIOBox>.fromOpaque(opaque).takeUnretainedValue()
    let n = box.stream.read(into: buffer, capacity: Int(size), interrupt: box.interrupt)
    if n > 0 { box.delivered += Int64(n); return Int32(n) }
    if n == 0 { return Int32(truncatingIfNeeded: REEL_AVERROR_EOF) }
    return Int32(truncatingIfNeeded: n)
}

enum DiscAVIO {
    /// An AVIOContext reading from `box`. FFmpeg owns the buffer; the caller keeps `box` alive as long as the context lives.
    static func makeContext(box: DiscAVIOBox, bufferSize: Int) -> UnsafeMutablePointer<AVIOContext>? {
        guard let memory = av_malloc(bufferSize) else { return nil }
        let opaque = Unmanaged.passUnretained(box).toOpaque()
        guard let context = avio_alloc_context(memory.assumingMemoryBound(to: UInt8.self), Int32(bufferSize), 0, opaque, discAVIORead, nil, nil) else {
            av_free(memory)
            return nil
        }
        return context
    }

    static func free(_ context: UnsafeMutablePointer<AVIOContext>?) {
        guard let context else { return }
        av_freep(&context.pointee.buffer)
        var c: UnsafeMutablePointer<AVIOContext>? = context
        avio_context_free(&c)
    }

    /// Drops the bytes FFmpeg has buffered from the old position (after a seek on the disc).
    static func discardBuffered(_ context: UnsafeMutablePointer<AVIOContext>) {
        context.pointee.buf_ptr = context.pointee.buf_end
        context.pointee.eof_reached = 0
        context.pointee.error = 0
    }
}

/// A DVD program stream only shows a stream once a packet of it passes, which for a commentary track or a rarely used subtitle may
/// be minutes in; the player needs the whole list before the first picture. libavformat has no call that adds a stream to a
/// demuxer that does its own parsing, so the byte stream starts with one tiny synthetic sector per stream the disc's tables name:
/// an empty (or one-byte) PES packet with the stream's id. The demuxer then creates every stream itself, with the right codec and
/// the right parser. The one-byte packets are dropped by `Demuxer.readPacket`.
enum DiscStreamBuilder {
    static let syntheticPayloadSize = 1

    static func syntheticSectors(for specs: [DiscStreamSpec]) -> [UInt8] {
        // MPEG-2 pack header (SCR 0, mux rate 10.08 Mbit/s, no stuffing).
        let pack: [UInt8] = [0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x89, 0xC3, 0xF8]
        func sector(_ packet: [UInt8]) -> [UInt8] {
            var bytes = pack + packet
            let padding = Int(REEL_DVD_BLOCK) - bytes.count - 6
            bytes += [0x00, 0x00, 0x01, 0xBE, UInt8(padding >> 8), UInt8(padding & 0xFF)] + [UInt8](repeating: 0xFF, count: padding)
            return bytes
        }
        func pes(streamID: UInt8, payload: [UInt8]) -> [UInt8] {
            let body: [UInt8] = [0x80, 0x00, 0x00] + payload
            return [0x00, 0x00, 0x01, streamID, UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
        }
        var out: [UInt8] = []
        for spec in specs {
            switch spec.streamID {
            case 0x1E0...0x1EF: out += sector(pes(streamID: UInt8(spec.streamID & 0xFF), payload: []))
            case 0x1C0...0x1DF: out += sector(pes(streamID: UInt8(spec.streamID & 0xFF), payload: []))
            case 0x20...0x3F: out += sector(pes(streamID: 0xBD, payload: [UInt8(spec.streamID)]))
            case 0x80...0x8F, 0x98...0x9F: out += sector(pes(streamID: 0xBD, payload: [UInt8(spec.streamID), 0, 0, 0, 0]))
            default: continue
            }
        }
        return out
    }

    /// One sector that ends the video sequence (MPEG-2 sequence end code), so the decoder releases the last picture of a held still.
    static func stillFlushSector() -> [UInt8] {
        let pack: [UInt8] = [0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x89, 0xC3, 0xF8]
        let packet: [UInt8] = [0x00, 0x00, 0x01, 0xE0, 0x00, 0x07, 0x80, 0x00, 0x00, 0x00, 0x00, 0x01, 0xB7]
        var bytes = pack + packet
        let padding = Int(REEL_DVD_BLOCK) - bytes.count - 6
        bytes += [0x00, 0x00, 0x01, 0xBE, UInt8(padding >> 8), UInt8(padding & 0xFF)] + [UInt8](repeating: 0xFF, count: padding)
        return bytes
    }

    /// A sector of padding (ignored by the demuxer): the byte stream keeps moving while a still picture is held.
    static func paddingSector() -> [UInt8] {
        let pack: [UInt8] = [0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x89, 0xC3, 0xF8]
        let padding = Int(REEL_DVD_BLOCK) - pack.count - 6
        return pack + [0x00, 0x00, 0x01, 0xBE, UInt8(padding >> 8), UInt8(padding & 0xFF)] + [UInt8](repeating: 0xFF, count: padding)
    }

    /// After probing: the facts the tables give that a stream with no real packet yet cannot show.
    static func patch(_ context: UnsafeMutablePointer<AVFormatContext>, with specs: [DiscStreamSpec], palette: [UInt32]) {
        for i in 0..<Int(context.pointee.nb_streams) {
            guard let st = context.pointee.streams[i] else { continue }
            // A stream the disc's tables do not name is not a track: the null PID (0x1FFF) of a transport stream shows up as one.
            guard let spec = specs.first(where: { $0.streamID == Int(st.pointee.id) }) else {
                if !specs.isEmpty { st.pointee.discard = AVDISCARD_ALL }
                continue
            }
            let par = st.pointee.codecpar!
            switch spec.kind {
            case .audio where par.pointee.codec_type == AVMEDIA_TYPE_AUDIO:
                if par.pointee.sample_rate == 0 { par.pointee.sample_rate = Int32(spec.sampleRate > 0 ? spec.sampleRate : 48000) }
                if par.pointee.ch_layout.nb_channels == 0, spec.channels > 0 {
                    var layout = AVChannelLayout()
                    av_channel_layout_default(&layout, Int32(spec.channels))
                    av_channel_layout_copy(&par.pointee.ch_layout, &layout)
                    av_channel_layout_uninit(&layout)
                }
            case .subtitle where par.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE && spec.codec == "dvd_subtitle":
                par.pointee.width = Int32(max(spec.width, 720))
                par.pointee.height = Int32(max(spec.height, 480))
                if par.pointee.extradata == nil {
                    let data = DVDStructure.subtitleExtradata(palette: palette, width: max(spec.width, 720), height: max(spec.height, 480))
                    if let memory = av_mallocz(data.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)) {
                        data.copyBytes(to: memory.assumingMemoryBound(to: UInt8.self), count: data.count)
                        par.pointee.extradata = memory.assumingMemoryBound(to: UInt8.self)
                        par.pointee.extradata_size = Int32(data.count)
                    }
                }
            case .video where par.pointee.codec_type == AVMEDIA_TYPE_VIDEO:
                if spec.aspectWide, par.pointee.width > 0, par.pointee.height > 0, par.pointee.sample_aspect_ratio.num <= 1 {
                    // The DVD's wide flag is a display aspect; the sequence header usually says so too.
                    break
                }
            default: break
            }
            if let language = spec.language, FFmpeg.dictionaryValue(st.pointee.metadata, "language") == nil {
                av_dict_set(&st.pointee.metadata, "language", threeLetter(language), 0)
            }
            if let title = spec.title { av_dict_set(&st.pointee.metadata, "title", title, 0) }
            var disposition = st.pointee.disposition
            if spec.isDefault { disposition |= AV_DISPOSITION_DEFAULT }
            if spec.isForced { disposition |= AV_DISPOSITION_FORCED }
            st.pointee.disposition = disposition
        }
    }

    /// FFmpeg's language tags are three letters (ISO 639-2).
    static func threeLetter(_ code: String) -> String {
        if code.count == 3 { return code }
        return Locale.LanguageCode(code).identifier(.alpha3) ?? code
    }
}
