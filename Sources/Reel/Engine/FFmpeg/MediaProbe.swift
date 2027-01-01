import CFFmpeg
import Foundation

/// Reads a file's structure (container, streams, chapters) without decoding.
enum MediaProbe {
    static func probe(_ url: URL, sharesNetworkSession: Bool = true) throws -> MediaInfo {
        try open(url, sharesNetworkSession: sharesNetworkSession).info
    }

    /// Opens and probes in one go so the extended engine can reuse the demuxer instead
    /// of opening the file (or connecting to the server) a second time.
    static func open(_ url: URL, interrupt: IOInterruptToken? = nil, sharesNetworkSession: Bool = true, shift: ShiftPolicy? = nil, follow: Bool = false, keeps: Bool = false) throws -> (demuxer: Demuxer, info: MediaInfo) {
        let demuxer = try Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: sharesNetworkSession, shift: shift, follow: follow, keeps: keeps)
        return (demuxer, refined(demuxer.info, using: demuxer))
    }

    /// For converting: the length of a recording whose clock jumps is that of its joined timeline, the one the player shows and the converter
    /// writes. The file is read through once; the converter that follows uses the same map.
    static func forConverting(_ url: URL, interrupt: IOInterruptToken? = nil) throws -> MediaInfo {
        let demuxer = try Demuxer.forConverting(url, interrupt: interrupt)
        var info = refined(demuxer.info, using: demuxer)
        demuxer.joinTimeline(readingThrough: true)
        if let joined = demuxer.joinedDuration { info.duration = joined }
        return info
    }

    /// Containers often omit color tags (Matroska Colour elements are optional; VP9 has no
    /// transfer field at all), while the codec bitstream carries them. When the container
    /// leaves the primary video's transfer or primaries unspecified, decode its first
    /// keyframe and take the color tags and HDR metadata from the frame. A finished film on a server is looked at like a file when its
    /// format can be HDR (it was called SDR while its picture was HDR); any other is opened without a detour, and a station or a broadcast cannot be read twice.
    static func refined(_ info: MediaInfo, using demuxer: Demuxer) -> MediaInfo {
        // A raw audio stream with no length (MLP, TrueHD): find it by reading the packets (Music/MusicDuration.swift).
        if info.duration <= 0 || demuxer.isChainedAudioOgg, info.isAudioOnly, let scanned = MusicDuration.scan(demuxer.url) {
            var measured = info
            measured.duration = scanned
            return measured
        }
        guard let video = info.primaryVideo else { return info }
        let canBeHDR = ["hevc", "av1", "vp9"].contains(video.codecName) || video.hdr.primaries == "bt2020"
        guard demuxer.url.isFileURL || canBeHDR && demuxer.isFilmFromServer else { return info }
        let missingTags = video.hdr.transfer == nil || video.hdr.primaries == nil
        // HDR10 streams often carry mastering/light-level SEI that the container does not repeat.
        let missingMetadata = video.hdr.format == .hdr10 && !video.hdr.hasStaticMetadata && ["hevc", "av1"].contains(video.codecName)
        // Broadcast HLG: the container says BT.2020 standard range and only the pictures say HLG.
        let maybeHLG = video.hdr.primaries == "bt2020" && video.hdr.format == .sdr && ["hevc", "h264"].contains(video.codecName)
        guard missingTags || missingMetadata || maybeHLG else { return info }
        var refined = info
        if let observed = firstFrameColor(streamIndex: video.index, demuxer: demuxer),
           let i = refined.streams.firstIndex(where: { $0.index == video.index }) {
            var merged = refined.streams[i].hdr
            if maybeHLG, observed.transfer == "arib-std-b67" { merged.transfer = observed.transfer }
            merged.transfer = merged.transfer ?? observed.transfer
            merged.primaries = merged.primaries ?? observed.primaries
            merged.matrix = merged.matrix ?? observed.matrix
            merged.fullRange = merged.fullRange || observed.fullRange
            merged.maxLuminance = merged.maxLuminance ?? observed.maxLuminance
            merged.minLuminance = merged.minLuminance ?? observed.minLuminance
            merged.maxCLL = merged.maxCLL ?? observed.maxCLL
            merged.maxFALL = merged.maxFALL ?? observed.maxFALL
            refined.streams[i].hdr = merged
        }
        return refined
    }

    /// Decodes one keyframe (VideoToolbox when possible) and reports what the frame says
    /// about itself. Rewinds the demuxer afterwards.
    private static func firstFrameColor(streamIndex: Int, demuxer: Demuxer) -> HDRMetadata? {
        defer { try? demuxer.rewind(); demuxer.forgetReadAhead() }
        guard let decoder = try? VideoDecoder(parameters: demuxer.codecParameters(streamIndex), timeBase: demuxer.timeBase(streamIndex),
                                              frameRate: demuxer.averageFrameRate(streamIndex),
                                              startOffsetSeconds: demuxer.startOffsetSeconds, hardware: true) else { return nil }
        let previouslyActive = demuxer.activeStreams
        demuxer.setActiveStreams([streamIndex])
        defer { demuxer.setActiveStreams(previouslyActive) }
        var packetsRead = 0
        while packetsRead < 64 {
            guard case .packet(let packet) = demuxer.readPacket() else { return nil }
            guard packet.streamIndex == streamIndex else { continue }
            packetsRead += 1
            _ = decoder.send(packet)
            if case .frame = decoder.receive() { return decoder.observedColor }
        }
        // Frame-threaded decoders hold frames back until drained.
        _ = decoder.send(nil)
        if case .frame = decoder.receive() { return decoder.observedColor }
        return decoder.observedColor
    }

    /// What a stream says about Dolby Vision and HDR10+, found by decoding its first frames the way the engine's fallback
    /// path does. `plan` says which path the player will use. Nil for files without video.
    struct DynamicHDRSample {
        var plan: VideoPath
        var planNote: String?
        var framesDecoded: Int
        var report: DynamicHDRReport

        var line: String {
            var text = "planned path=\(plan.label)" + (planNote.map { " (\($0))" } ?? "")
            text += " · sampled \(framesDecoded) frames through \(report.path.label) · \(report.line.replacingOccurrences(of: "path=\(report.path.label) · ", with: ""))"
            return text
        }
    }

    static func dynamicHDRSample(_ url: URL, frames wanted: Int = 24, hardware: Bool = true) -> DynamicHDRSample? {
        guard let demuxer = try? Demuxer(url: url), let video = demuxer.info.primaryVideo else { return nil }
        let index = video.index
        let parameters = demuxer.codecParameters(index)
        let made = CompressedVideoPath.make(parameters: parameters, timeBase: demuxer.timeBase(index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                            frameRate: demuxer.averageFrameRate(index), container: video.hdr, hardwareDecoding: hardware)
        guard let decoder = try? VideoDecoder(parameters: parameters, timeBase: demuxer.timeBase(index), frameRate: demuxer.averageFrameRate(index),
                                              startOffsetSeconds: demuxer.startOffsetSeconds, hardware: hardware) else { return nil }
        demuxer.setActiveStreams([index])
        var decoded = 0, packets = 0
        reading: while decoded < wanted, packets < wanted * 6 {
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            guard packet.streamIndex == index else { continue }
            packets += 1
            _ = decoder.send(packet)
            while case .frame = decoder.receive() { decoded += 1; if decoded >= wanted { break reading } }
        }
        _ = decoder.send(nil)
        while case .frame = decoder.receive() { decoded += 1 }
        var plan: VideoPath = made.path != nil ? .systemDolbyVision : decoder.dynamicHDR.path
        if plan == .notStarted { plan = hardware ? .videoToolboxViaFFmpeg : .software }
        var report = decoder.dynamicHDR
        report.dolbyVision = DolbyVisionConfig.from(parameters: parameters)
        return DynamicHDRSample(plan: plan, planNote: made.path == nil && report.dolbyVision != nil ? made.reason : nil, framesDecoded: decoded, report: report)
    }

    static func info(from ctx: UnsafeMutablePointer<AVFormatContext>, url: URL) -> MediaInfo {
        let f = ctx.pointee
        var streams: [StreamInfo] = []
        for i in 0..<Int(f.nb_streams) {
            guard let s = f.streams[i] else { continue }
            streams.append(streamInfo(s, index: i, ctx: ctx))
        }
        // An HLS master playlist: FFmpeg lists every variant as a program and states its bandwidth there.
        var variantGroups: [VariantGroup] = []
        if f.nb_programs > 0, let programs = f.programs {
            for n in 0..<Int(f.nb_programs) {
                guard let program = programs[n], let text = FFmpeg.dictionaryValue(program.pointee.metadata, "variant_bitrate"), let bandwidth = Int64(text), bandwidth > 0 else { continue }
                variantGroups.append(VariantGroup(bandwidth: bandwidth, streamIndexes: (0..<Int(program.pointee.nb_stream_indexes)).map { Int(program.pointee.stream_index[$0]) }))
                for k in 0..<Int(program.pointee.nb_stream_indexes) {
                    let index = Int(program.pointee.stream_index[k])
                    if let at = streams.firstIndex(where: { $0.index == index && $0.kind == .video }) { streams[at].variantBitrate = bandwidth }
                }
            }
        }
        var chapters: [ChapterInfo] = []
        for i in 0..<Int(f.nb_chapters) {
            guard let c = f.chapters[i] else { continue }
            let tb = c.pointee.time_base
            let start = FFmpeg.seconds(c.pointee.start, tb) ?? 0
            let end = FFmpeg.seconds(c.pointee.end, tb) ?? start
            chapters.append(ChapterInfo(start: start, end: end, title: FFmpeg.dictionaryValue(c.pointee.metadata, "title")))
        }
        let start = f.start_time != REEL_AV_NOPTS_VALUE ? Double(f.start_time) / Double(AV_TIME_BASE) : 0
        chapters = chapters.map { ChapterInfo(start: max(0, $0.start - start), end: max(0, $0.end - start), title: $0.title) }
        let duration = f.duration != REEL_AV_NOPTS_VALUE ? Double(f.duration) / Double(AV_TIME_BASE) : 0
        chapters = ChapterList.normalized(chapters, duration: duration)
        var result = MediaInfo(
            url: url,
            container: f.iformat.map { String(cString: $0.pointee.name) } ?? "?",
            containerLongName: f.iformat.flatMap { $0.pointee.long_name.map { String(cString: $0) } } ?? "",
            duration: max(0, duration),
            bitRate: f.bit_rate,
            title: FFmpeg.dictionaryValue(f.metadata, "title"),
            streams: streams,
            chapters: chapters,
            tags: musicTags(ctx, streams: streams)
        )
        result.programs = ProgramInfo.read(from: ctx, streamCount: streams.count)
        result.variantGroups = variantGroups
        return result
    }

    /// Container tags, then the first audio stream's (Ogg, FLAC and Opus keep theirs on the stream); the container wins on a clash.
    private static func musicTags(_ ctx: UnsafeMutablePointer<AVFormatContext>, streams: [StreamInfo]) -> [String: String] {
        var tags: [String: String] = [:]
        if let first = streams.first(where: { $0.kind == .audio }), let s = ctx.pointee.streams[first.index] {
            tags = FFmpeg.dictionary(s.pointee.metadata)
        }
        for (key, value) in FFmpeg.dictionary(ctx.pointee.metadata) { tags[key] = value }
        return tags
    }

    private static func streamInfo(_ s: UnsafeMutablePointer<AVStream>, index: Int, ctx: UnsafeMutablePointer<AVFormatContext>) -> StreamInfo {
        let par = s.pointee.codecpar.pointee
        let kind: StreamInfo.Kind = switch par.codec_type {
        case AVMEDIA_TYPE_VIDEO: .video
        case AVMEDIA_TYPE_AUDIO: .audio
        case AVMEDIA_TYPE_SUBTITLE: .subtitle
        case AVMEDIA_TYPE_DATA: .data
        case AVMEDIA_TYPE_ATTACHMENT: .attachment
        default: .other
        }
        var info = StreamInfo(index: index, kind: kind, codecName: FFmpeg.codecName(par.codec_id))
        info.codecTag = FFmpeg.tagText(par.codec_tag)
        info.codecLongName = FFmpeg.codecLongName(par.codec_id)
        info.startTime = s.pointee.start_time == REEL_AV_NOPTS_VALUE ? nil : FFmpeg.seconds(s.pointee.start_time, s.pointee.time_base)
        if let profile = avcodec_profile_name(par.codec_id, par.profile) { info.profile = String(cString: profile) }
        info.language = FFmpeg.dictionaryValue(s.pointee.metadata, "language").flatMap { $0 == "und" ? nil : $0 }
        // (An MP4 keeps the name of a track, as HandBrake and Subler write it, in a box called "name".)
        info.title = FFmpeg.dictionaryValue(s.pointee.metadata, "title") ?? FFmpeg.dictionaryValue(s.pointee.metadata, "name")
        let disposition = s.pointee.disposition
        info.isDefault = disposition & AV_DISPOSITION_DEFAULT != 0
        info.isForced = disposition & AV_DISPOSITION_FORCED != 0
        info.isHearingImpaired = disposition & AV_DISPOSITION_HEARING_IMPAIRED != 0
        info.isAttachedPicture = disposition & AV_DISPOSITION_ATTACHED_PIC != 0
        info.isDependent = disposition & (AV_DISPOSITION_DEPENDENT | AV_DISPOSITION_STILL_IMAGE | AV_DISPOSITION_TIMED_THUMBNAILS) != 0
        info.bitRate = par.bit_rate

        switch kind {
        case .video:
            info.width = Int(par.width)
            info.height = Int(par.height)
            let sar = PixelShape.stated(by: s) ?? par.sample_aspect_ratio
            info.sampleAspectRatio = sar.num > 0 && sar.den > 0 ? Double(sar.num) / Double(sar.den) : 1
            info.rotation = reel_par_rotation(s.pointee.codecpar)
            var projection: Int32 = 0, yaw = 0.0, pitch = 0.0
            info.isSpherical = reel_stream_spherical(s, &projection, &yaw, &pitch) != 0
            info.sphereFitsQuickTime = [AV_SPHERICAL_EQUIRECTANGULAR, AV_SPHERICAL_HALF_EQUIRECTANGULAR, AV_SPHERICAL_FISHEYE, AV_SPHERICAL_RECTILINEAR].contains { Int32(bitPattern: $0.rawValue) == projection }
            info.frameRate = FFmpeg.pictureRate(ctx, s)
            let average = FFmpeg.rationalDouble(s.pointee.avg_frame_rate)
            if average < info.frameRate * 0.9 { info.averageFrameRate = average }
            let fmt = AVPixelFormat(rawValue: par.format)
            info.pixelFormat = FFmpeg.pixelFormatName(fmt)
            info.fieldOrderHint = switch par.field_order {
            case AV_FIELD_PROGRESSIVE: "progressive"
            case AV_FIELD_TT, AV_FIELD_TB: "tff"
            case AV_FIELD_BB, AV_FIELD_BT: "bff"
            default: nil
            }
            if let desc = av_pix_fmt_desc_get(fmt) {
                info.bitDepth = Int(desc.pointee.comp.0.depth)
            }
            info.hdr = HDRMetadata.from(parameters: s.pointee.codecpar)
        case .audio:
            info.sampleRate = Int(par.sample_rate)
            info.audioBitDepth = Int(par.bits_per_raw_sample > 0 ? par.bits_per_raw_sample : par.bits_per_coded_sample)
            info.bitsPerSample = Int(par.bits_per_raw_sample > 0 ? par.bits_per_raw_sample : par.bits_per_coded_sample)
            info.channels = Int(par.ch_layout.nb_channels)
            info.channelLayout = withUnsafePointer(to: par.ch_layout) { FFmpeg.channelLayoutDescription($0) }
        case .subtitle:
            info.width = Int(par.width)
            info.height = Int(par.height)
        default:
            break
        }
        return info
    }
}


// MARK: - HDR metadata from FFmpeg structures

extension HDRMetadata {
    /// Stream-level tags and side data (Matroska Colour/MasteringMetadata, MP4 colr/mdcv/clli/dvcC).
    static func from(parameters par: UnsafeMutablePointer<AVCodecParameters>) -> HDRMetadata {
        var metadata = HDRMetadata()
        let p = par.pointee
        metadata.primaries = FFmpeg.colorName(av_color_primaries_name(p.color_primaries).map { String(cString: $0) })
        metadata.transfer = FFmpeg.colorName(av_color_transfer_name(p.color_trc).map { String(cString: $0) })
        metadata.matrix = FFmpeg.colorName(av_color_space_name(p.color_space).map { String(cString: $0) })
        metadata.fullRange = p.color_range == AVCOL_RANGE_JPEG
        if let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA),
           sd.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            metadata.apply(UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVMasteringDisplayMetadata.self))
        }
        if let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_CONTENT_LIGHT_LEVEL),
           sd.pointee.size >= MemoryLayout<AVContentLightMetadata>.size {
            metadata.apply(UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVContentLightMetadata.self))
        }
        if let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF),
           sd.pointee.size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size {
            let dovi = UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVDOVIDecoderConfigurationRecord.self)
            metadata.dolbyVisionProfile = Int(dovi.dv_profile)
            metadata.dolbyVisionLevel = Int(dovi.dv_level)
            metadata.dolbyVisionCompatibility = Int(dovi.dv_bl_signal_compatibility_id)
        }
        return metadata
    }

    /// What a decoded frame says: color tags from the bitstream plus SEI/OBU metadata.
    static func from(frame f: UnsafeMutablePointer<AVFrame>) -> HDRMetadata {
        var metadata = HDRMetadata()
        let p = f.pointee
        metadata.primaries = FFmpeg.colorName(av_color_primaries_name(p.color_primaries).map { String(cString: $0) })
        metadata.transfer = FFmpeg.colorName(av_color_transfer_name(p.color_trc).map { String(cString: $0) })
        metadata.matrix = FFmpeg.colorName(av_color_space_name(p.colorspace).map { String(cString: $0) })
        metadata.fullRange = p.color_range == AVCOL_RANGE_JPEG
        if let sd = av_frame_get_side_data(f, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA),
           sd.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            metadata.apply(UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVMasteringDisplayMetadata.self))
        }
        if let sd = av_frame_get_side_data(f, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL),
           sd.pointee.size >= MemoryLayout<AVContentLightMetadata>.size {
            metadata.apply(UnsafeRawPointer(sd.pointee.data).loadUnaligned(as: AVContentLightMetadata.self))
        }
        return metadata
    }

    mutating func apply(_ mastering: AVMasteringDisplayMetadata) {
        guard mastering.has_luminance != 0 else { return }
        let maxL = FFmpeg.rationalDouble(mastering.max_luminance)
        let minL = FFmpeg.rationalDouble(mastering.min_luminance)
        if maxL > 0 { maxLuminance = maxL }
        if minL >= 0 { minLuminance = minL }
    }

    mutating func apply(_ light: AVContentLightMetadata) {
        if light.MaxCLL > 0 { maxCLL = Int(light.MaxCLL) }
        if light.MaxFALL > 0 { maxFALL = Int(light.MaxFALL) }
    }
}
