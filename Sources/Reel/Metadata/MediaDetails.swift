import AppKit
import CFFmpeg
import Foundation

/// What the Media Info window shows beyond the basic probe: the container's tags (title, artist, album …), the cover art, and the extra
/// facts of every stream (codec level, color range, sample format, per-stream tags …). Read with FFmpeg off the main thread.
struct MediaDetails: Equatable {
    struct Row: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label + "\u{1}" + value }
    }

    struct Track: Equatable {
        let index: Int
        /// Facts the basic probe does not list.
        var rows: [Row] = []
        /// The stream's own tags (handler name, encoder, per-stream statistics).
        var tags: [Row] = []
    }

    /// Every container tag, sorted by name (keys as the file spells them).
    var containerTags: [Row] = []
    var tracks: [Track] = []
    /// Closed-caption channels carried inside the picture data, named as the Subtitles menu names them ("Closed Captions (CC1)").
    /// Filled only when asked for (`load(_:captions:)`): finding them reads the first seconds of the video.
    var captionTitles: [String] = []
    /// What the container says about 360° projection and 3D (lane R's detector, container only, no decoding): the same words the Projection menu uses.
    /// Filled together with `captionTitles`, for Media Info; empty for a flat 2D picture.
    var projectionRows: [Row] = []
    var coverArt: Data?
    var coverDescription: String?
    /// The container's own facts: format, muxing application, start time.
    var containerRows: [Row] = []
    /// What a song carries that Media Info lists beside its tags: ReplayGain, a CUE sheet and lyrics, each saying where it comes from
    /// or "None". Empty for anything that is not a sound file.
    var musicRows: [Row] = []

    func track(_ index: Int) -> Track? { tracks.first { $0.index == index } }

    /// The tag with this name, whatever the case it was written in.
    func tag(_ name: String) -> String? {
        if let found = containerTags.first(where: { $0.label.caseInsensitiveCompare(name) == .orderedSame })?.value { return found }
        // RIFF INFO (WAV, AVI) calls the album "product".
        if name.caseInsensitiveCompare("album") == .orderedSame { return containerTags.first { $0.label.caseInsensitiveCompare("product") == .orderedSame }?.value }
        return nil
    }

    // MARK: Reading

    /// Blocking: call from a background task. Nil when FFmpeg cannot open the file.
    static func load(_ url: URL, interrupt: IOInterruptToken? = nil, captions: Bool = false) -> MediaDetails? {
        guard url.isFileURL, DiscDetector.detect(url) == nil, let demuxer = try? Demuxer(url: url, interrupt: interrupt) else { return nil }
        var details = read(demuxer.context)
        details.musicRows = musicRows(for: url, tags: details.containerTags)
        if captions, let found = CaptionDetector.carrier(of: demuxer) {
            var presence = CaptionDetector.scan(demuxer: demuxer, stream: found.index, carrier: found.carrier)
            if demuxer.url.isFileURL { presence.serviceLanguages = CaptionDescriptors.serviceLanguages(url: demuxer.url) }
            details.captionTitles += presence.channels.map { $0.menuTitle(language: $0.serviceNumber.flatMap { presence.serviceLanguages[$0] }) }
        }
        if captions {
            let f = demuxer.context.pointee
            var size = (0, 0)
            for i in 0..<Int(f.nb_streams) {
                guard let s = f.streams[i], s.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO, s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { continue }
                size = (Int(s.pointee.codecpar.pointee.width), Int(s.pointee.codecpar.pointee.height)); break
            }
            if size.0 > 0, size.1 > 0 { details.projectionRows = MediaInfoReport.projectionRows(url: url, width: size.0, height: size.1).map { Row(label: $0.0, value: $0.1) } }
        }
        return details
    }

    /// ReplayGain, CUE sheet and lyrics of a song: from its own tags, or from the .cue and .lrc files beside it. Blocking (reads a folder).
    static func musicRows(for url: URL, tags: [Row]) -> [Row] {
        guard MediaTypes.audio.contains(url.pathExtension.lowercased()) else { return [] }
        var dictionary: [String: String] = [:]
        for row in tags { dictionary[row.label.lowercased()] = row.value }
        let music = MusicTags(dictionary)
        var rows: [Row] = []
        let gain = music.replayGain
        var parts: [String] = []
        if let value = gain.trackGain { parts.append(String(format: "Track %+.1f dB", value)) }
        if let value = gain.albumGain { parts.append(String(format: "Album %+.1f dB", value)) }
        rows.append(Row(label: "ReplayGain", value: parts.isEmpty ? "None" : parts.joined(separator: " · ")))
        if music.cueSheet != nil { rows.append(Row(label: "CUE sheet", value: "In the file")) }
        else if let sheet = CueSheet.sidecar(for: url) { rows.append(Row(label: "CUE sheet", value: sheet.lastPathComponent)) }
        else { rows.append(Row(label: "CUE sheet", value: "None")) }
        if music.lyrics != nil { rows.append(Row(label: "Lyrics", value: "In the file")) }
        else if let (_, name) = PlayerModel.sidecarLyrics(for: url) { rows.append(Row(label: "Lyrics", value: name)) }
        else { rows.append(Row(label: "Lyrics", value: "None")) }
        return rows
    }

    static func read(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> MediaDetails {
        var details = MediaDetails()
        details.containerTags = tags(of: ctx.pointee.metadata)
        let f = ctx.pointee
        if f.start_time != REEL_AV_NOPTS_VALUE, f.start_time != 0 {
            details.containerRows.append(Row(label: "Start time", value: String(format: "%.3f s", Double(f.start_time) / Double(AV_TIME_BASE))))
        }
        if f.nb_chapters > 0 { details.containerRows.append(Row(label: "Chapters", value: "\(f.nb_chapters)")) }
        var firstImage: Data?
        var firstImageText: String?
        var firstIsTimed = false
        for i in 0..<Int(f.nb_streams) {
            guard let s = f.streams[i] else { continue }
            let par = s.pointee.codecpar.pointee
            details.tracks.append(track(for: s, ctx: ctx, index: i))
            // The pictures of an MP4's chapters come before its cover: they count only when there is no cover.
            let timed = s.pointee.disposition & AV_DISPOSITION_TIMED_THUMBNAILS != 0
            if firstImage == nil || (firstIsTimed && !timed) {
                if s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0, s.pointee.attached_pic.size > 0, let data = s.pointee.attached_pic.data {
                    firstImage = Data(bytes: data, count: Int(s.pointee.attached_pic.size))
                    firstIsTimed = timed
                    firstImageText = "\(FFmpeg.codecName(par.codec_id).uppercased()) \(par.width)×\(par.height)"
                } else if par.codec_type == AVMEDIA_TYPE_ATTACHMENT, par.extradata_size > 0, let extra = par.extradata,
                          let mime = FFmpeg.dictionaryValue(s.pointee.metadata, "mimetype"), mime.hasPrefix("image/") {
                    firstImage = Data(bytes: extra, count: Int(par.extradata_size))
                    firstImageText = mime
                }
            }
        }
        // Ogg and Opus keep their tags (Vorbis comments) with the first stream: they are the file's tags.
        if let name = f.iformat?.pointee.name, String(cString: name).contains("ogg"), f.nb_streams > 0, let first = f.streams[0] {
            let known = Set(details.containerTags.map { $0.label.lowercased() })
            let moved = tags(of: first.pointee.metadata).filter { !known.contains($0.label.lowercased()) && $0.label.lowercased() != "encoder" }
            if !moved.isEmpty {
                details.containerTags = (details.containerTags + moved).sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
                if let i = details.tracks.firstIndex(where: { $0.index == 0 }) { details.tracks[i].tags.removeAll { row in moved.contains(row) } }
            }
        }
        // A picture that does not decode is no cover, nor is one that claims more pixels than any cover has: showing it would unpack gigabytes.
        if let firstImage, let image = NSImage(data: firstImage), image.isValid, CoverPicture.withinPixelLimit(image) {
            details.coverArt = firstImage
            let size = image.representations.first.map { "\($0.pixelsWide)×\($0.pixelsHigh)" }
            details.coverDescription = [firstImageText.map { $0.contains("×") ? $0 : $0 }, size.flatMap { (firstImageText ?? "").contains("×") ? nil : $0 }]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return details
    }

    static func tags(of dict: OpaquePointer?) -> [Row] {
        var rows: [Row] = []
        var entry: UnsafePointer<AVDictionaryEntry>?
        while let next = av_dict_iterate(dict, entry) {
            entry = next
            guard let key = next.pointee.key, let value = next.pointee.value else { continue }
            let text = String(cString: value)
            if text.isEmpty { continue }
            rows.append(Row(label: String(cString: key), value: text))
        }
        return rows.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    private static func track(for s: UnsafeMutablePointer<AVStream>, ctx: UnsafeMutablePointer<AVFormatContext>, index: Int) -> Track {
        let par = s.pointee.codecpar.pointee
        var track = Track(index: index)
        func add(_ label: String, _ value: String?) { if let value, !value.isEmpty { track.rows.append(Row(label: label, value: value)) } }

        let codecTag = par.codec_tag
        if codecTag != 0 {
            let bytes = [UInt8(codecTag & 0xff), UInt8((codecTag >> 8) & 0xff), UInt8((codecTag >> 16) & 0xff), UInt8((codecTag >> 24) & 0xff)]
            let printable = bytes.allSatisfy { $0 >= 32 && $0 < 127 }
            add("Codec tag", printable ? String(decoding: bytes, as: UTF8.self) : String(format: "0x%04X", codecTag))
        }
        switch par.codec_type {
        case AVMEDIA_TYPE_VIDEO:
            if par.level > 0 { add("Level", levelText(par.codec_id, par.level)) }
            add("Color range", par.color_range == AVCOL_RANGE_JPEG ? "full" : (par.color_range == AVCOL_RANGE_MPEG ? "limited" : nil))
            add("Chroma location", chromaText(par.chroma_location))
            if par.bits_per_raw_sample > 0 { add("Bits per sample", "\(par.bits_per_raw_sample)") }
            let fieldOrder: String? = switch par.field_order {
            case AV_FIELD_PROGRESSIVE: "progressive"
            case AV_FIELD_TT: "interlaced, top field first"
            case AV_FIELD_BB: "interlaced, bottom field first"
            case AV_FIELD_TB: "interlaced, top first (reversed)"
            case AV_FIELD_BT: "interlaced, bottom first (reversed)"
            default: nil
            }
            add("Scan", fieldOrder)
            if par.width > 0, par.height > 0 {
                let sar = PixelShape.stated(by: s) ?? par.sample_aspect_ratio
                let ratio = (sar.num > 0 && sar.den > 0 ? Double(sar.num) / Double(sar.den) : 1) * Double(par.width) / Double(par.height)
                add("Display aspect", aspectText(ratio))
            }
            let average = FFmpeg.rationalDouble(s.pointee.avg_frame_rate), real = FFmpeg.rationalDouble(s.pointee.r_frame_rate)
            if average > 0, real > 0, abs(average - real) > 0.01 { add("Frame rate (average)", String(format: "%.3f fps", average)) }
            if s.pointee.nb_frames > 0 { add("Frames", "\(s.pointee.nb_frames)") }
        case AVMEDIA_TYPE_AUDIO:
            add("Sample format", av_get_sample_fmt_name(AVSampleFormat(rawValue: par.format)).map { String(cString: $0) })
            if par.bits_per_raw_sample > 0 { add("Bits per sample", "\(par.bits_per_raw_sample)") }
            else if par.bits_per_coded_sample > 0 { add("Bits per sample", "\(par.bits_per_coded_sample)") }
            if par.frame_size > 0 { add("Frame size", "\(par.frame_size) samples") }
        default:
            break
        }
        if let duration = FFmpeg.seconds(s.pointee.duration, s.pointee.time_base), duration > 0 { add("Stream duration", TimeFormatting.duration(duration)) }
        let disposition = dispositionText(s.pointee.disposition)
        add("Flags", disposition)
        if par.extradata_size > 0 { add("Codec data", "\(par.extradata_size) bytes") }
        let skip: Set<String> = ["language", "title"]
        track.tags = tags(of: s.pointee.metadata).filter { !skip.contains($0.label.lowercased()) }
        return track
    }

    private static func levelText(_ codec: AVCodecID, _ level: Int32) -> String {
        switch codec {
        case AV_CODEC_ID_H264: return level % 10 == 0 ? "\(level / 10)" : String(format: "%.1f", Double(level) / 10)
        case AV_CODEC_ID_HEVC:
            let value = Double(level) / 30
            return value == value.rounded() ? "\(Int(value))" : String(format: "%.1f", value)
        default: return "\(level)"
        }
    }

    private static func chromaText(_ location: AVChromaLocation) -> String? {
        switch location {
        case AVCHROMA_LOC_LEFT: "left"
        case AVCHROMA_LOC_CENTER: "center"
        case AVCHROMA_LOC_TOPLEFT: "top left"
        case AVCHROMA_LOC_TOP: "top"
        case AVCHROMA_LOC_BOTTOMLEFT: "bottom left"
        case AVCHROMA_LOC_BOTTOM: "bottom"
        default: nil
        }
    }

    static func aspectText(_ ratio: Double) -> String {
        let known: [(Double, String)] = [(16.0 / 9, "16:9"), (4.0 / 3, "4:3"), (1.85, "1.85:1"), (2.35, "2.35:1"), (2.39, "2.39:1"), (21.0 / 9, "21:9"), (1, "1:1"), (3.0 / 2, "3:2"), (16.0 / 10, "16:10")]
        if let match = known.first(where: { abs($0.0 - ratio) < 0.012 }) { return match.1 }
        return String(format: "%.2f:1", ratio)
    }

    private static func dispositionText(_ d: Int32) -> String? {
        let names: [(Int32, String)] = [(AV_DISPOSITION_DEFAULT, "default"), (AV_DISPOSITION_FORCED, "forced"), (AV_DISPOSITION_HEARING_IMPAIRED, "hearing impaired"),
                                        (AV_DISPOSITION_VISUAL_IMPAIRED, "visually impaired"), (AV_DISPOSITION_ORIGINAL, "original"), (AV_DISPOSITION_COMMENT, "commentary"),
                                        (AV_DISPOSITION_ATTACHED_PIC, "cover picture"), (AV_DISPOSITION_DUB, "dub"), (AV_DISPOSITION_LYRICS, "lyrics"), (AV_DISPOSITION_KARAOKE, "karaoke")]
        let on = names.filter { d & $0.0 != 0 }.map(\.1)
        return on.isEmpty ? nil : on.joined(separator: ", ")
    }
}

/// The whole Media Info window as text, for Copy All: the same facts, section by section.
enum MediaInfoText {
    static func make(info: MediaInfo, details: MediaDetails?, engine: String?, decoding: String?, hardware: Bool?, speed: String?) -> String {
        var out: [String] = []
        func section(_ title: String, _ rows: [(String, String)]) {
            let present = rows.filter { !$0.1.isEmpty && $0.1 != "—" }
            guard !present.isEmpty else { return }
            out.append(title)
            for (label, value) in present { out.append("  \(label): \(value)") }
            out.append("")
        }
        section("File", [
            ("Name", info.url.isFileURL || info.url.isSourceItem ? info.url.shownName : NetworkSource.redacted(info.url)),
            ("Container", info.containerLongName.isEmpty ? info.container : "\(info.containerLongName) (\(info.container))"),
            ("Duration", TimeFormatting.duration(info.duration)),
            ("Bit rate", TimeFormatting.bitRate(info.bitRate)),
            ("Size", info.url.isFileURL ? (((try? info.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize).map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "") : ""),
        ] + (details?.containerRows.map { ($0.label, $0.value) } ?? []))
        section("Playback", [("Engine", engine ?? ""), ("Decoding", decoding ?? ""), ("Hardware", hardware.map { $0 ? "VideoToolbox" : "Software" } ?? ""), ("Speed", speed ?? "")])
        // A broadcast stream with several programs (the window lists them too; Video ▸ Program switches).
        if info.programs.count > 1 {
            section("Programs", info.programs.map { program in
                (program.title + (program.number == info.selectedProgram ? " (playing)" : ""),
                 ["program \(program.number)", program.provider, "streams " + program.streamIndexes.map(String.init).joined(separator: ", ")].compactMap { $0 }.joined(separator: " · "))
            })
        }
        if let details, !details.containerTags.isEmpty { section("Tags", details.containerTags.map { ($0.label, $0.value) }) }
        if let details, !details.musicRows.isEmpty { section("Music", details.musicRows.map { ($0.label, $0.value) }) }
        if let cover = details?.coverDescription { section("Cover art", [("Picture", cover)]) }
        for stream in info.streams where stream.kind != .attachment && !stream.isAttachedPicture {
            var rows: [(String, String)] = []
            let title: String
            switch stream.kind {
            case .video:
                title = "Video · Stream \(stream.index)"
                rows = [("Codec", [stream.codecLongName ?? stream.codecDisplayName, stream.profile].compactMap { $0 }.joined(separator: " · ")),
                        ("Resolution", "\(stream.width)×\(stream.height)"), ("Frame rate", stream.frameRate > 0 ? String(format: "%.3f fps", stream.frameRate) : ""),
                        ("Pixel format", [stream.pixelFormat, "\(stream.bitDepth)-bit"].compactMap { $0 }.joined(separator: " · ")),
                        ("Color", [stream.colorPrimaries, stream.colorTransfer, stream.colorSpace].compactMap { $0 }.joined(separator: " / "))]
                if stream.isHDR { rows += [("HDR", stream.hdr.formatLabel), ("HDR metadata", stream.hdr.details)] }
                else if let dv = stream.hdr.dolbyVisionLabel { rows.append(("Dolby Vision", dv)) }
                rows += MediaInfoReport.hdrRows(stream.hdr)
                if let compare = MediaInfoReport.compareLine(video: stream, engine: engine, decoding: decoding, hardware: hardware) { rows.append(("Compare with playback", compare)) }
            case .audio:
                title = "Audio · Stream \(stream.index)"
                rows = [("Codec", [stream.codecLongName ?? stream.codecDisplayName, stream.profile].compactMap { $0 }.joined(separator: " · ")),
                        ("Channels", stream.channelLayout ?? "\(stream.channels)"), ("Sample rate", stream.sampleRate > 0 ? "\(stream.sampleRate) Hz" : ""),
                        ("Language", stream.language ?? ""), ("Title", stream.title ?? "")]
            case .subtitle:
                title = "Subtitles · Stream \(stream.index)"
                rows = [("Format", stream.codecLongName ?? stream.codecDisplayName), ("Language", stream.language ?? ""), ("Title", stream.title ?? ""),
                        ("Subtitles menu", stream.subtitleMenuTitle), ("Unavailable", stream.subtitleUnavailableReason ?? "")]
            default:
                title = "Other · Stream \(stream.index)"
                rows = [("Codec", stream.codecName)]
            }
            if let rate = MediaInfoReport.bitRateText(of: stream, details: details) { rows.append(("Bit rate", rate)) }
            if let extra = details?.track(stream.index) {
                rows += extra.rows.map { ($0.label, $0.value) }
                rows += extra.tags.map { ("Tag \($0.label)", $0.value) }
            }
            section(title, rows)
        }
        if let details, !details.projectionRows.isEmpty, let video = info.primaryVideo { section("360° and 3D · Stream \(video.index)", details.projectionRows.map { ($0.label, $0.value) }) }
        for title in details?.captionTitles ?? [] {
            section("Subtitles · \(title)", [("Format", MediaInfoReport.captionFormat(title: title)), ("Carried in", "the picture data of the video (stream \(info.primaryVideo?.index ?? 0))"), ("Subtitles menu", title)])
        }
        if !info.chapters.isEmpty {
            section("Chapters", info.chapters.enumerated().map { index, chapter in
                (TimeFormatting.clock(chapter.start, forceHours: info.duration >= 3600), chapter.displayTitle(index: index))
            })
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }
}
