import CFFmpeg
import CoreGraphics
import Foundation

/// Decodes subtitle packets into cues: text (SRT, ASS, WebVTT, mov_text…) as
/// plain strings, bitmaps (PGS, VobSub, DVB) as CGImages.
final class SubtitleDecoder {
    private let context: UnsafeMutablePointer<AVCodecContext>?
    private let timeBase: AVRational
    private let startOffsetSeconds: Double
    var captionTimeBase: AVRational { timeBase }
    var captionStartOffset: Double { startOffsetSeconds }
    let codecName: String
    /// SRT and WebVTT text packets (as muxed in MKV) go through libavcodec's tag reader, which deletes anything after a `<` that
    /// is not a tag; their text is protected first (see `SubtitleFile.escapingNonTags`).
    private let escapesAngleBrackets: Bool
    private let isWebVTT: Bool
    /// The styles of an ASS or SSA file (other formats' decoders make up a style of their own, which says nothing).
    private var stylePlaces: [String: SubtitlePlace] = [:]
    private(set) var canvasSize: CGSize?
    /// A caption stream (EIA-608 in a MOV track or a caption file) is decoded by the real-time caption decoder, see CaptionDecoder.
    private let captionDecoder: CaptionDecoder?
    /// DVB Teletext (no library: see Teletext.swift).
    private let teletextDecoder: TeletextDecoder?
    /// Cues are ended by what comes after them (bitmap subtitles, teletext pages).
    var endsAreLaterEvents: Bool { teletextDecoder != nil || captionDecoder != nil || isBitmap }
    private let isBitmap: Bool
    /// How long a text cue stays up when its file gives it no length.
    static let unknownTextDuration = 2.0

    init(parameters: UnsafeMutablePointer<AVCodecParameters>, timeBase: AVRational, startOffsetSeconds: Double) throws {
        _ = FFmpeg.configure
        codecName = FFmpeg.codecName(parameters.pointee.codec_id)
        isBitmap = (avcodec_descriptor_get(parameters.pointee.codec_id)?.pointee.props ?? 0) & AV_CODEC_PROP_BITMAP_SUB != 0
        isWebVTT = parameters.pointee.codec_id == AV_CODEC_ID_WEBVTT
        escapesAngleBrackets = isWebVTT || parameters.pointee.codec_id == AV_CODEC_ID_SUBRIP
        captionDecoder = parameters.pointee.codec_id == AV_CODEC_ID_EIA_608 ? try CaptionDecoder(field: 0) : nil
        if parameters.pointee.codec_id == AV_CODEC_ID_DVB_TELETEXT {
            let descriptor = parameters.pointee.extradata.map { Array(UnsafeBufferPointer(start: $0, count: Int(max(0, parameters.pointee.extradata_size)))) } ?? []
            teletextDecoder = TeletextDecoder(page: TeletextPageSelection.firstSubtitlePage(inDescriptor: descriptor))
            context = nil
            self.timeBase = timeBase
            self.startOffsetSeconds = startOffsetSeconds
            canvasSize = nil
            return
        }
        teletextDecoder = nil
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw FFmpegError(-1, "No decoder for \(codecName) subtitles")
        }
        guard let ctx = avcodec_alloc_context3(codec) else { throw FFmpegError(-1, "Could not allocate the subtitle decoder") }
        self.timeBase = timeBase
        self.startOffsetSeconds = startOffsetSeconds
        do {
            try FFmpeg.check(avcodec_parameters_to_context(ctx, parameters), "Could not configure the subtitle decoder")
            ctx.pointee.pkt_timebase = timeBase
            try FFmpeg.check(avcodec_open2(ctx, codec, nil), "Could not open the \(codecName) subtitle decoder")
        } catch {
            var failed: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&failed)
            throw error
        }
        context = ctx
        if parameters.pointee.codec_id == AV_CODEC_ID_ASS || parameters.pointee.codec_id == AV_CODEC_ID_SSA, let header = ctx.pointee.subtitle_header {
            stylePlaces = SubtitlePlace.ofStyles(inHeader: String(decoding: UnsafeBufferPointer(start: header, count: Int(max(0, ctx.pointee.subtitle_header_size))), as: UTF8.self))
        }
        let w = parameters.pointee.width, h = parameters.pointee.height
        // DVB subtitles carry no size in the stream header; without a display definition segment the display is standard definition 720×576
        // (the overlay's own fallback is 720×480, which put every DVB picture a fifth too high).
        if w > 0 && h > 0 { canvasSize = CGSize(width: Double(w), height: Double(h)) }
        else { canvasSize = codecName == "dvb_subtitle" ? CGSize(width: 720, height: 576) : nil }
    }

    deinit {
        var ctx: UnsafeMutablePointer<AVCodecContext>? = context
        if ctx != nil { avcodec_free_context(&ctx) }
    }

    func flush() {
        if let context { avcodec_flush_buffers(context) }
        captionDecoder?.flush()
        teletextDecoder?.flush()
    }

    func decode(_ packet: Packet) -> [SubtitleCue] {
        if let captionDecoder { return decodeCaptions(packet, with: captionDecoder) }
        guard let context else { return decodeTeletext(packet) }
        var subtitle = AVSubtitle()
        var got: Int32 = 0
        let protected = escapesAngleBrackets ? protectingAngleBrackets(packet) : nil
        let r = avcodec_decode_subtitle2(context, &subtitle, &got, (protected ?? packet).pointer)
        guard r >= 0, got != 0 else { return [] }
        defer { avsubtitle_free(&subtitle) }

        let packetTime = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
        var base = FFmpeg.seconds(packetTime, timeBase).map { $0 - startOffsetSeconds }
        if base == nil, subtitle.pts != REEL_AV_NOPTS_VALUE {
            base = Double(subtitle.pts) / Double(AV_TIME_BASE) - startOffsetSeconds
        }
        guard let base else { return [] }
        let start = base + Double(subtitle.start_display_time) / 1000
        var end: Double = .infinity
        if subtitle.end_display_time > subtitle.start_display_time, subtitle.end_display_time != UInt32.max {
            end = base + Double(subtitle.end_display_time) / 1000
        } else if packet.duration > 0, let d = FFmpeg.seconds(packet.duration, timeBase) {
            end = start + d
        }

        guard subtitle.num_rects > 0 else { return [.clear(at: start)] }
        var texts: [String] = []
        var placed = 0
        var place: SubtitlePlace?
        var bitmaps: [SubtitleCue.Bitmap] = []
        for i in 0..<Int(subtitle.num_rects) {
            guard let rectPointer = subtitle.rects[i] else { continue }
            let rect = rectPointer.pointee
            switch rect.type {
            case SUBTITLE_ASS:
                if let ass = rect.ass {
                    let raw = String(cString: ass)
                    let line = SubtitleText.read(assLine: raw)
                    texts.append(line.text)
                    if line.isPlaced { placed += 1 }
                    // (A sign with a position of its own stays where all placed lines go.)
                    else if place == nil, !line.text.isEmpty { place = SubtitlePlace.ofTags(in: raw) ?? stylePlaces[SubtitlePlace.styleName(ofASSLine: raw)] }
                }
            case SUBTITLE_TEXT:
                if let text = rect.text { texts.append(SubtitleText.stripMarkup(String(cString: text))) }
            case SUBTITLE_BITMAP:
                if let image = Self.image(from: rect) {
                    bitmaps.append(.init(image: image, rect: CGRect(x: Double(rect.x), y: Double(rect.y), width: Double(rect.w), height: Double(rect.h))))
                }
            default:
                break
            }
        }
        // Blu-ray and HD broadcast pictures say their size as they are decoded, when the stream's header did not.
        if !bitmaps.isEmpty, context.pointee.width > 0, context.pointee.height > 0 {
            canvasSize = CGSize(width: Double(context.pointee.width), height: Double(context.pointee.height))
        }
        let text = texts.filter { !$0.isEmpty }.joined(separator: "\n")
        if text.isEmpty && bitmaps.isEmpty { return [.clear(at: start)] }
        // Only a bitmap cue is closed by a later event. A text cue with no usable length (zero, negative or missing: nothing
        // will ever clear it) would stay on screen to the end of the file, piling up under every later cue.
        if bitmaps.isEmpty, end == .infinity || end <= start { end = start + Self.unknownTextDuration }
        var cue = SubtitleCue(start: start, end: end, text: text.isEmpty ? nil : text, bitmaps: bitmaps, canvasSize: canvasSize, isPlaced: placed > 0 && placed == texts.count)
        if bitmaps.isEmpty { cue.place = place ?? (placed == 0 ? placeOutsideTheText(of: packet) : .bottom) }
        return [cue]
    }

    /// What FFmpeg's readers take off the line before it is an event: the old {\a6} of an SRT, and the settings of a WebVTT cue.
    private func placeOutsideTheText(of packet: Packet) -> SubtitlePlace {
        if isWebVTT {
            var size = 0
            guard let data = av_packet_get_side_data(packet.pointer, AV_PKT_DATA_WEBVTT_SETTINGS, &size), size > 0 else { return .bottom }
            return SubtitlePlace.ofWebVTT(settings: String(decoding: UnsafeBufferPointer(start: data, count: size), as: UTF8.self))
        }
        let size = Int(packet.pointer.pointee.size)
        guard codecName == "subrip" || codecName == "srt", size > 0, size < SubtitleFile.maximumTextBytes, let data = packet.pointer.pointee.data else { return .bottom }
        return SubtitlePlace.ofTags(in: String(decoding: UnsafeBufferPointer(start: data, count: size), as: UTF8.self)) ?? .bottom
    }

    private func decodeTeletext(_ packet: Packet) -> [SubtitleCue] {
        guard let teletextDecoder, let data = packet.pointer.pointee.data, packet.pointer.pointee.size > 0 else { return [] }
        let packetTime = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
        guard let time = FFmpeg.seconds(packetTime, timeBase).map({ $0 - startOffsetSeconds }) else { return [] }
        return teletextDecoder.decode(packet: UnsafeBufferPointer(start: data, count: Int(packet.pointer.pointee.size)), at: time)
    }

    /// A copy of a text packet with every `<` that is not a tag written as an entity, or nil when the packet is binary (MP4's WebVTT
    /// boxes), not UTF-8, or has nothing to change.
    private func protectingAngleBrackets(_ packet: Packet) -> Packet? {
        let size = Int(packet.pointer.pointee.size)
        guard size > 0, size < SubtitleFile.maximumTextBytes, let data = packet.pointer.pointee.data else { return nil }
        let bytes = UnsafeBufferPointer(start: data, count: size)
        guard bytes.contains(UInt8(ascii: "<")), !bytes.contains(0),
              let text = String(validatingUTF8: Array(bytes).map { CChar(bitPattern: $0) } + [0]),
              let escaped = SubtitleFile.escapingNonTags(in: text, webVTT: isWebVTT),
              let copy = Packet() else { return nil }
        let out = Array(escaped.utf8)
        guard av_new_packet(copy.pointer, Int32(out.count)) >= 0 else { return nil }
        out.withUnsafeBufferPointer { _ = memcpy(copy.pointer.pointee.data, $0.baseAddress, out.count) }
        guard av_packet_copy_props(copy.pointer, packet.pointer) >= 0 else { return nil }
        return copy
    }

    /// Paletted (PAL8) rectangle → RGBA image. Palette entries are 0xAARRGGBB.
    private static func image(from rect: AVSubtitleRect) -> CGImage? {
        guard rect.w > 0, rect.h > 0, let indices = rect.data.0, let palette = rect.data.1 else { return nil }
        let w = Int(rect.w), h = Int(rect.h), stride = Int(rect.linesize.0)
        // Bitmap subtitles top out at UHD; anything larger is corrupt or hostile and not worth the memory.
        guard stride >= w, w <= 8192, h <= 8192, w * h <= 32 * 1024 * 1024 else { return nil }
        let colors = palette.withMemoryRebound(to: UInt32.self, capacity: 256) { Array(UnsafeBufferPointer(start: $0, count: 256)) }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let c = colors[Int(indices[y * stride + x])]
                let o = (y * w + x) * 4
                rgba[o] = UInt8((c >> 16) & 0xff)
                rgba[o + 1] = UInt8((c >> 8) & 0xff)
                rgba[o + 2] = UInt8(c & 0xff)
                rgba[o + 3] = UInt8((c >> 24) & 0xff)
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

struct UnreadableSubtitleError: LocalizedError {
    let file: URL
    var errorDescription: String? { "Reel cannot read \(file.pathExtension.uppercased()) subtitles (\(file.lastPathComponent))" }
}

/// External subtitle files (.srt, .ass, .ssa, .vtt, .sub…) read through libavformat.
enum SubtitleFile {
    static let extensions: Set<String> = Set(["srt", "ass", "ssa", "vtt", "sub", "sbv", "smi", "lrc", "stl", "sup", "idx"]).union(CaptionFile.extensions)

    /// Subtitle formats Reel knows by name and cannot read. A file of one is still taken for a subtitle file, never for a video, and the
    /// viewer is told. They are not offered in panels or picked up beside a video.
    static let unreadableExtensions: Set<String> = ["ttml", "dfxp"]

    /// Text formats whose files are plain text in some legacy encoding more often than not.
    private static let textExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sbv", "smi", "lrc", "txt"]

    /// FFmpeg drops every cue that is not valid UTF-8 ("maybe missing -sub_charenc"), which loses all the accented
    /// lines of a Latin-1/Windows-1252 .srt and shows every other legacy encoding as garbage. A text file that is not UTF-8
    /// is read in the encoding the detector (or the viewer, via `forced`) names and rewritten as UTF-8 in a temporary copy.
    /// Plain UTF-8 files (with or without a byte-order mark) are left alone unless `forced` asks for another encoding.
    static func utf8Copy(ofLegacyTextFile url: URL, languages: [String] = [], forced: SubtitleTextEncoding? = nil) -> (copy: URL, decoded: DecodedText)? {
        guard let decoded = decodedText(of: url, languages: languages, forced: forced) else { return nil }
        if forced == nil, decoded.encoding == .utf8, !decoded.wasDetected { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sub-\(UUID().uuidString).\(url.pathExtension)")
        do { try Data(decoded.text.utf8).write(to: copy) } catch { return nil }
        return (copy, decoded)
    }

    /// What a text subtitle file says and which encoding it is written in; nil for binary formats, folders, streams and files too large to be subtitles.
    static func decodedText(of url: URL, languages: [String] = [], forced: SubtitleTextEncoding? = nil) -> DecodedText? {
        guard url.isFileURL, !Demuxer.isUnreadableSpecialFile(url), textExtensions.contains(url.pathExtension.lowercased()),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < maximumTextBytes else { return nil }
        // Binary data (a bitmap track named .sub, an MPEG program stream) is not text in any encoding; UTF-16 and UTF-32 are the exceptions.
        if forced == nil, data.contains(0), !data.starts(with: [0xFF, 0xFE]), !data.starts(with: [0xFE, 0xFF]), SubtitleEncodingDetector.utf16WithoutMark(data) == nil { return nil }
        return SubtitleEncodingDetector.decode(data, languages: languages + languageHints(for: url), forced: forced)
    }

    /// The language the file name says it is in ("Movie.ru.srt" → ru), before the viewer's own languages.
    static func languageHints(for url: URL) -> [String] {
        let parts = url.deletingPathExtension().lastPathComponent.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0 == " " }).map(String.init)
        guard parts.count >= 2, var tag = parts.last else { return [] }
        // "zh-Hant" splits into two parts: the script or region belongs to the language before it.
        if ["hant", "hans", "tw", "cn", "hk"].contains(tag.lowercased()), parts.count >= 3 { tag = parts[parts.count - 2] + "-" + tag }
        guard tag.count >= 2, tag.count <= 8, let code = LanguageCodes.normalize(tag),
              !SubtitleEncodingDetector.likelyEncodings(forLanguage: code).isEmpty || TrackMatching.languages.contains(where: { $0.code == code }) else { return [] }
        return [tag]
    }

    /// Length of the well-formed UTF-8 sequence that starts at `i` (a lead byte of two or more), or nil when it is not one.
    private static func utf8SequenceLength(_ bytes: [UInt8], at i: Int) -> Int? {
        func cont(_ k: Int, _ range: ClosedRange<UInt8> = 0x80...0xBF) -> Bool { i + k < bytes.count && range.contains(bytes[i + k]) }
        switch bytes[i] {
        case 0xC2...0xDF: return cont(1) ? 2 : nil
        case 0xE0: return cont(1, 0xA0...0xBF) && cont(2) ? 3 : nil
        case 0xE1...0xEC, 0xEE, 0xEF: return cont(1) && cont(2) ? 3 : nil
        case 0xED: return cont(1, 0x80...0x9F) && cont(2) ? 3 : nil
        case 0xF0: return cont(1, 0x90...0xBF) && cont(2) && cont(3) ? 4 : nil
        case 0xF1...0xF3: return cont(1) && cont(2) && cont(3) ? 4 : nil
        case 0xF4: return cont(1, 0x80...0x8F) && cont(2) && cont(3) ? 4 : nil
        default: return nil
        }
    }

    /// Text of a file that is not valid UTF-8. A file that is UTF-8 with a few stray bytes (a bad paste or a cut-off
    /// character) keeps its good lines: each stray byte is read as Windows-1252 on its own. Anything else is taken as
    /// Windows-1252 (or Latin-1) throughout, the usual encoding of such files.
    static func legacyText(_ data: Data) -> String? { mendedUTF8(data, requireMostlyUTF8: false) }

    /// The mended text of a file that is mostly UTF-8 with a few stray bytes; nil when it is some other encoding altogether (SubtitleEncoding.swift decides which).
    static func legacyTextIfMostlyUTF8(_ data: Data) -> String? { mendedUTF8(data, requireMostlyUTF8: true) }

    private static func mendedUTF8(_ data: Data, requireMostlyUTF8: Bool) -> String? {
        var valid = 0, stray = 0
        var out = [UInt8](), strays = [(offset: Int, byte: UInt8)]()
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b < 0x80 { out.append(b); i += 1; continue }
            if let length = Self.utf8SequenceLength(bytes, at: i) {
                out.append(contentsOf: bytes[i..<(i + length)]); valid += 1; i += length; continue
            }
            stray += 1
            strays.append((out.count, b))
            out.append(b)
            i += 1
        }
        if valid > stray, valid > 0 {
            // Mostly UTF-8: re-decode each stray byte as its Windows-1252 character.
            var result = Data()
            var last = 0
            for (offset, byte) in strays {
                result.append(contentsOf: out[last..<offset])
                let single = String(data: Data([byte]), encoding: .windowsCP1252) ?? String(data: Data([byte]), encoding: .isoLatin1) ?? "\u{FFFD}"
                result.append(Data(single.utf8))
                last = offset + 1
            }
            result.append(contentsOf: out[last...])
            return String(data: result, encoding: .utf8)
        }
        if requireMostlyUTF8 { return nil }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    /// A `<` that starts markup SRT and WebVTT really have: the plain tags (<i>, <b>, <u>, <s>, <br> and the HTML few older
    /// files use), the tags with attributes (<font color=…>, <c.yellow>, <v Name>, <lang en>) and WebVTT's timestamps. Anything
    /// else after a `<` is text.
    private static let notARealTag = try! NSRegularExpression(pattern:
        #"<(?!/?(?:b|i|u|s|em|strong|strike|br|p|center|sup|sub|big|small|tt|rp|rt|ruby)\s*/?>|/?(?:font|c|v|lang|span|a|div|ruby|rt)(?:[\s.][^<>\r\n]*)?>|\d{1,2}:\d{2}(?::\d{2})?\.\d{3}>)"#,
        options: [.caseInsensitive])

    /// FFmpeg's SRT and WebVTT readers treat every `<` as the start of a tag: "a < b and c > d" loses the middle, "I <3 you"
    /// loses everything after the `<` (a WebVTT cue of only "<3" disappears altogether), and a speaker label like "<Name>:"
    /// is deleted. A `<` that does not start a real tag is written as an entity in a temporary copy, so it reaches the screen
    /// as the character it is (`stripMarkup` turns the entity back). Nil when the file has nothing to change or is not
    /// plain UTF-8/ASCII text (a file in another encoding is converted first; UTF-16 is left alone).
    static func markupEscapedCopy(of url: URL) -> URL? {
        let ext = url.pathExtension.lowercased()
        guard url.isFileURL, ext == "srt" || ext == "vtt", !Demuxer.isUnreadableSpecialFile(url),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < maximumTextBytes,
              !data.starts(with: [0xFF, 0xFE]), !data.starts(with: [0xFE, 0xFF]), !data.contains(0) else { return nil }
        let hasBOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        guard data.contains(UInt8(ascii: "<")), let text = String(data: hasBOM ? data.dropFirst(3) : data, encoding: .utf8) else { return nil }
        // WebVTT decodes entities itself (and would then leave a bare `<`), so its escape is one level deeper.
        guard let result = escapingNonTags(in: text, webVTT: ext == "vtt") else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sub-\(UUID().uuidString).\(ext)")
        var out = Data(hasBOM ? [0xEF, 0xBB, 0xBF] : [])
        out.append(Data(result.utf8))
        do { try out.write(to: copy) } catch { return nil }
        return copy
    }

    /// `text` with every `<` that does not start a real tag written as an entity (WebVTT decodes entities itself, so its escape
    /// is one level deeper); nil when there is nothing to change.
    static func escapingNonTags(in text: String, webVTT: Bool) -> String? {
        let entity = webVTT ? "&amp;lt;" : "&lt;"
        let range = NSRange(text.startIndex..., in: text)
        guard notARealTag.firstMatch(in: text, range: range) != nil else { return nil }
        return notARealTag.stringByReplacingMatches(in: text, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: entity))
    }

    /// A temporary copy of a file that FFmpeg would not read as it stands (SubtitleRepairs), and which of its tracks is the one asked for; nil for all
    /// others. `url` is UTF-8 by now, or plain enough to be read as it is.
    private static func repairedCopy(of url: URL, stream number: Int) -> (copy: URL, stream: Int)? {
        let ext = url.pathExtension.lowercased()
        guard url.isFileURL, ["srt", "sub", "txt", "smi"].contains(ext), let text = plainText(of: url) else { return nil }
        let result: (text: String, ext: String)?
        switch ext {
        case "srt": result = SubtitleRepairs.subRip(text).map { ($0, "srt") }
        case "smi":
            let languages = SubtitleRepairs.samiLanguages(text)
            result = languages.indices.contains(number) ? (SubtitleRepairs.sami(text, only: languages[number], of: languages), "smi") : nil
        default: result = SubtitleRepairs.mpl2AsSubRip(text).map { ($0, "srt") }
        }
        guard let result else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sub-\(UUID().uuidString).\(result.ext)")
        do { try Data(result.text.utf8).write(to: copy) } catch { return nil }
        return (copy, 0)
    }

    /// What a small file says, when it is UTF-8 or UTF-16 with its mark (every other encoding was rewritten before).
    private static func plainText(of url: URL) -> String? {
        guard !Demuxer.isUnreadableSpecialFile(url), let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < maximumTextBytes else { return nil }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        return String(data: data, encoding: .utf8)
    }

    /// Whether a ".txt" file is MPL2 subtitles, by its first line. Any other text file is none of Reel's business.
    static func isMPL2Text(_ url: URL) -> Bool {
        guard url.isFileURL, !Demuxer.isUnreadableSpecialFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        return SubtitleRepairs.isMPL2(String(decoding: head.filter { $0 != 0 && $0 < 0x80 }, as: UTF8.self))
    }

    /// Real text subtitle files are a few hundred kilobytes. Anything past this is not one: reading a 100 MB "Movie.srt"
    /// that sits beside a video takes seconds and about a gigabyte of memory, and nobody asked for it.
    static let maximumTextBytes = 16 * 1024 * 1024

    static func load(_ original: URL) throws -> [SubtitleCue] {
        try loadDetailed(original).cues
    }

    /// The cues and, for a text file, how it was decoded (nil for binary formats). `languages` ranks the legacy encodings (the viewer's
    /// subtitle language first); `forced` is the encoding the viewer chose in Subtitles ▸ Text Encoding.
    static func loadDetailed(_ original: URL, languages: [String] = [], forced: SubtitleTextEncoding? = nil, stream number: Int = 0, frameRate: Double? = nil) throws -> (cues: [SubtitleCue], decoded: DecodedText?) {
        if unreadableExtensions.contains(original.pathExtension.lowercased()) { throw UnreadableSubtitleError(file: original) }
        if CaptionFile.isCaptionFile(original) { return (try CaptionFile.load(original), nil) }
        if original.isFileURL, textExtensions.contains(original.pathExtension.lowercased()),
           let size = (try? original.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maximumTextBytes {
            throw FFmpegError(-1, "\(original.lastPathComponent) is too large to be a subtitle file")
        }
        let converted = utf8Copy(ofLegacyTextFile: original, languages: languages, forced: forced)
        let repaired = repairedCopy(of: converted?.copy ?? original, stream: number)
        let escaped = markupEscapedCopy(of: repaired?.copy ?? converted?.copy ?? original)
        defer {
            if let repaired { try? FileManager.default.removeItem(at: repaired.copy) }
            if let converted { try? FileManager.default.removeItem(at: converted.copy) }
            if let escaped { try? FileManager.default.removeItem(at: escaped) }
        }
        let url = escaped ?? repaired?.copy ?? converted?.copy ?? original
        let demuxer = try Demuxer(url: url)
        let number = repaired?.stream ?? number
        guard demuxer.info.subtitleStreams.indices.contains(number) else {
            throw FFmpegError(-1, "\(original.lastPathComponent) has no subtitle track")
        }
        let stream = demuxer.info.subtitleStreams[number]
        let decoder = try SubtitleDecoder(parameters: demuxer.codecParameters(stream.index),
                                          timeBase: demuxer.timeBase(stream.index), startOffsetSeconds: 0)
        demuxer.setActiveStreams([stream.index])
        let track = SubtitleTrack()
        var packets = 0
        loop: while packets < 1_000_000 {
            switch demuxer.readPacket() {
            case .packet(let packet):
                packets += 1
                if packet.streamIndex == stream.index { track.add(decoder.decode(packet)) }
            case .endOfStream, .failure:
                break loop
            }
        }
        // The encoding it was read in: what was detected, or UTF-8 for a text file that needed no conversion.
        let decoded = converted?.decoded ?? (textExtensions.contains(original.pathExtension.lowercased()) && original.isFileURL
                                             ? decodedText(of: original, languages: languages) : nil)
        var cues = track.all
        // MicroDVD counts frames. Without a rate of its own the file was read at 23.976, so it is moved to the rate of the video it goes with.
        if decoder.codecName == "microdvd", let frameRate, frameRate >= 10, frameRate <= 240,
           !statesFrameRate(decoded?.text ?? decodedText(of: original, languages: languages, forced: forced)?.text) {
            let factor = 2997.0 / 125 / frameRate
            cues = cues.map { var cue = $0; cue.start *= factor; cue.end *= factor; return cue }
        }
        return (cues, decoded)
    }

    /// Whether a MicroDVD text starts with the line that names its frame rate ("{1}{1}25.000").
    private static func statesFrameRate(_ text: String?) -> Bool {
        guard let head = text?.prefix(400) else { return false }
        return head.range(of: "(^|\n)\\{[01]\\}\\{[0-9]*\\}[ \t]*([4-9]|[1-9][0-9])([.][0-9]+)?([^0-9]|$)", options: .regularExpression) != nil
    }

    /// Set around a read for a window that plays with the system player: a film that begins with an empty stretch is counted from the start of the file there.
    @TaskLocal static var systemClock = false

    /// Every text cue of one subtitle stream of a video, read on a demuxer of its own (the playing session is not touched). Bitmap streams give
    /// nothing. `interrupt` stops a slow read.
    static func loadEmbedded(of url: URL, streamIndex: Int, interrupt: IOInterruptToken? = nil, isSecondLook: Bool = false,
                             onlyFromZero: Bool = false) throws -> [SubtitleCue] {
        var demuxer = try Demuxer(url: url, interrupt: interrupt)
        // (For the system player's clock: it does not begin at the first picture of a film that begins later, as Reel's does.)
        let clockStart = demuxer.startOffsetSeconds
        // In an MP4 or MOV the system player counts FFmpeg's own times.
        let isMovie = demuxer.context.pointee.iformat?.pointee.name.map({ strstr($0, "mp4") != nil }) == true
        let shift = (onlyFromZero || systemClock) && isMovie ? 0 : clockStart
        // A part cut out of an MP4: read with the edit list left aside, and each line placed by it.
        let edits = url.isFileURL ? editsOfText(in: demuxer, url: url, streamIndex: streamIndex) : nil
        if edits != nil {
            demuxer = try Demuxer(url: url, interrupt: interrupt, ignoresEditList: true)
        } else if onlyFromZero, !isMovie, abs(clockStart) > 0.01 {
            return []
        }
        demuxer.joinTimeline(readingThrough: true)
        guard let stream = demuxer.info.subtitleStreams.first(where: { $0.index == streamIndex }) else {
            throw FFmpegError(-1, "\(url.lastPathComponent) has no subtitle track \(streamIndex)")
        }
        guard !stream.isBitmapSubtitle else { throw FFmpegError(-1, "This subtitle track is made of pictures and has no text") }
        let decoder = try SubtitleDecoder(parameters: demuxer.codecParameters(stream.index), timeBase: demuxer.timeBase(stream.index),
                                          startOffsetSeconds: edits == nil ? shift : 0)
        demuxer.setActiveStreams([stream.index])
        // The list reader of a stream in pieces starts a track that is switched on where the look at the film had come to. Jumped back to before
        // everything (a place no line can lie before), it reads the track from its first one. (A broadcast cannot jump; it says so and reads on.)
        if demuxer.pieces != nil, demuxer.context.pointee.iformat?.pointee.name.map({ strcmp($0, "hls") == 0 }) == true {
            _ = av_seek_frame(demuxer.context, Int32(stream.index), -1_000_000_000_000, 0)
        }
        let track = SubtitleTrack()
        var packets = 0, failures = 0, lostDrive = false, missed = false
        func read() -> [SubtitleCue] {
            let lines = track.all.filter { !($0.text ?? "").isEmpty }
            guard let edits else { return lines }
            return lines.flatMap { line in
                edits.places(start: line.start, end: line.end).map { place in
                    var line = SubtitleCue(start: place.start - shift, end: place.end - shift, text: line.text, canvasSize: line.canvasSize, runs: line.runs, isPlaced: line.isPlaced, place: line.place)
                    line.end = max(line.start, line.end)
                    return line
                }
            }.sorted { $0.start < $1.start }
        }
        // What could not be read to its end is never handed out as the track: the lines there are go with the error.
        func cutShort(reachesEnd: Bool = false) -> Error {
            let lines = read()
            return lines.isEmpty ? PlainFailure(ResilienceWording.driveGone) : PartialSubtitleTrack(cues: lines, reachesEnd: reachesEnd)
        }
        loop: while packets < 2_000_000 {
            if interrupt?.isCancelled == true { throw CancellationError() }
            let next = demuxer.readPacket()
            // A server that is gone is not the end of the track: the lines read so far must not pass for all of them.
            if !url.isFileURL, interrupt?.isCancelled != true, case .failure(let code) = next, ResilienceWording.isDriveGone(code: code) {
                throw PlainFailure("The connection was lost before the whole subtitle track was read.")
            }
            switch next {
            case .packet(let packet):
                packets += 1
                failures = 0; lostDrive = false
                if packet.streamIndex == stream.index { track.add(decoder.decode(packet)) }
            case .failure(REEL_AVERROR_EAGAIN):
                Thread.sleep(forTimeInterval: 0.005)
            case .failure(let code):
                // By the player's own rule: a failed read is passed over; a drive that is gone is not the end of the track.
                failures += 1
                if ResilienceWording.isDriveGone(code: code) { lostDrive = true; missed = true }
                if failures <= 20 { demuxer.readAgainAfterFailure(); continue loop }
                if lostDrive {
                    if isSecondLook { throw cutShort() }
                    // Read once more from the top. A drive that was only away for a moment gives the whole track now; a place that can never be read fails
                    // again, and then the lines up to there are shown.
                    do { return try loadEmbedded(of: url, streamIndex: streamIndex, interrupt: interrupt, isSecondLook: true, onlyFromZero: onlyFromZero) }
                    catch let error where error is PartialSubtitleTrack || error is CancellationError { throw error }
                    catch { throw PlainFailure(ResilienceWording.driveGone) }
                }
                break loop
            case .endOfStream:
                break loop
            }
        }
        // A read that was ended early looks like the end of the file: what it had by then is not the track.
        if interrupt?.isCancelled == true { throw CancellationError() }
        // A read that failed on the way left a hole: once more from the top. A place that can never be read has one then too.
        // The same for a track that comes in pieces of its own: one that is missing for good is a hole, but without its last pieces it is not the whole track.
        let lacksPieces = (demuxer.pieces?.holes ?? 0) > 0
        if isSecondLook, demuxer.pieces?.missesTheLastText == true { throw PlainFailure("The connection was lost before the whole subtitle track was read.") }
        if missed || lacksPieces || demuxer.passedOverRead, !isSecondLook { return try loadEmbedded(of: url, streamIndex: streamIndex, interrupt: interrupt, isSecondLook: true, onlyFromZero: onlyFromZero) }
        // The same place could not be read the second time either, and the reader went on behind it.
        if isSecondLook, missed || demuxer.passedOverRead { throw cutShort(reachesEnd: failures == 0) }
        return read()
    }

    /// The lines of a text track of a part cut out of an MP4 or MOV, where FFmpeg has them at wrong times; nil for every other track.
    static func linesOfACutFilm(_ url: URL, streamIndex: Int, interrupt: IOInterruptToken) throws -> [SubtitleCue]? {
        guard url.isFileURL, let demuxer = try? Demuxer(url: url, interrupt: interrupt), let stream = demuxer.info.subtitleStreams.first(where: { $0.index == streamIndex }), !stream.isBitmapSubtitle,
              editsOfText(in: demuxer, url: url, streamIndex: streamIndex) != nil else { return nil }
        return try loadEmbedded(of: url, streamIndex: streamIndex, interrupt: interrupt)
    }

    /// Whether Reel knows where in the film the lines of this track of an MP4 or MOV lie: its edit list can be followed.
    static func canPlaceLines(_ url: URL, streamIndex: Int, interrupt: IOInterruptToken) -> Bool {
        guard let demuxer = try? Demuxer(url: url, interrupt: interrupt), streamIndex >= 0, streamIndex < demuxer.streamCount else { return false }
        return MovieEdits.read(url, trackID: Int(demuxer.stream(streamIndex).pointee.id)) != nil
    }

    /// The edit list of a text track of an MP4 or MOV when it does more than start at the start; nil otherwise.
    private static func editsOfText(in demuxer: Demuxer, url: URL, streamIndex: Int) -> MovieEdits? {
        guard streamIndex >= 0, streamIndex < demuxer.streamCount, demuxer.context.pointee.iformat?.pointee.name.map({ strstr($0, "mp4") != nil }) == true,
              let edits = MovieEdits.read(url, trackID: Int(demuxer.stream(streamIndex).pointee.id)), !edits.isPlain else { return nil }
        return edits
    }

    /// For lining a track up with the sound: a line that can never be read does not matter there. A track that breaks off is still an error.
    static func loadEmbeddedForSync(of url: URL, streamIndex: Int, interrupt: IOInterruptToken? = nil) throws -> [SubtitleCue] {
        do { return try loadEmbedded(of: url, streamIndex: streamIndex, interrupt: interrupt) }
        catch let part as PartialSubtitleTrack where part.reachesEnd { return part.cues }
    }

    /// Sibling files named like the video ("Movie.srt", "Movie.en.srt").
    static func siblings(of video: URL) -> [URL] {
        let folder = video.deletingLastPathComponent()
        let base = video.deletingPathExtension().lastPathComponent.lowercased()
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        return entries.filter { entry in
            let ext = entry.pathExtension.lowercased()
            guard extensions.contains(ext) || ext == "txt" else { return false }
            // "Movie.srt", "Movie.en.srt", "Movie_en.srt", but not "Movie 2.srt" or "Moviefest.srt", which belong to other videos.
            let name = entry.deletingPathExtension().lastPathComponent.lowercased()
            guard name.hasPrefix(base) else { return false }
            let rest = name.dropFirst(base.count)
            // (A text file is looked into only when its name is the film's.)
            return (rest.isEmpty || rest.hasPrefix(".") || rest.hasPrefix("_")) && (ext != "txt" || isMPL2Text(entry))
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
