import CoreGraphics
import Foundation

/// Everything the probe learned about a file, independent of which engine plays it.
struct MediaInfo: Equatable {
    var url: URL
    var container: String
    var containerLongName: String
    var duration: Double
    var bitRate: Int64
    var title: String?
    var streams: [StreamInfo]
    var chapters: [ChapterInfo]
    /// The file's tags (container and first audio stream), keys in lower case: artist, album, track, lyrics, replaygain_track_gain...
    var tags: [String: String] = [:]
    /// The programs of a transport stream (MPEG-TS) that has several; empty for every other file (ProgramInfo.swift).
    var programs: [ProgramInfo] = []
    /// The qualities of an HLS master playlist with the streams of each (ProgramStreams.swift); empty for every other file.
    var variantGroups: [VariantGroup] = []
    /// Which program `streams` was narrowed to (nil: not narrowed, the file has one program or none).
    var selectedProgram: Int?
    /// The video stream the viewer chose among several (nil: the file's own default).
    var chosenVideoIndex: Int?

    /// Pictures only: not cover art, not the enhancement layer of another stream, not a thumbnail track.
    var videoStreams: [StreamInfo] { streams.filter { $0.kind == .video && !$0.isAttachedPicture && !$0.isDependent } }
    var audioStreams: [StreamInfo] { streams.filter { $0.kind == .audio } }
    var subtitleStreams: [StreamInfo] { streams.filter { $0.kind == .subtitle } }
    var primaryVideo: StreamInfo? { videoStreams.first { $0.index == chosenVideoIndex } ?? videoStreams.first(where: \.isDefault) ?? bestVariant ?? videoStreams.first }
    /// The picture variants of an HLS master playlist (several pictures with an advertised bandwidth), lowest first. Empty for any other file.
    var videoVariants: [StreamInfo] {
        let withBandwidth = videoStreams.filter { $0.variantBitrate > 0 }
        return withBandwidth.count > 1 ? withBandwidth.sorted { ($0.variantBitrate, $0.width * $0.height) < ($1.variantBitrate, $1.width * $1.height) } : []
    }
    /// What Automatic plays: the variant with the highest bandwidth (Reel does not switch between variants by itself).
    var bestVariant: StreamInfo? { videoVariants.last }
    var isAudioOnly: Bool { videoStreams.isEmpty && !audioStreams.isEmpty }
    /// The sound tracks the extended engine has a decoder for (all of them when it has none at all, so that the file still says what it holds).
    var audibleStreams: [StreamInfo] {
        let known = audioStreams.filter { FFmpeg.canDecode($0.codecName) }
        return known.isEmpty ? audioStreams : known
    }
    /// A bare H.264 or HEVC stream (.h264, .265): pictures one after another, without times, a length or an index.
    var isRawPictures: Bool { Demuxer.rawPictureFormats.contains(container) }

    var naturalSize: CGSize? {
        guard let v = primaryVideo, v.width > 0, v.height > 0 else { return nil }
        let sar = v.sampleAspectRatio > 0 ? v.sampleAspectRatio : 1
        let size = CGSize(width: Double(v.width) * sar, height: Double(v.height))
        return v.isRotatedSideways ? CGSize(width: size.height, height: size.width) : size
    }

    var displayTitle: String { title ?? url.shownStem }
}

struct StreamInfo: Equatable, Identifiable {
    enum Kind: String { case video, audio, subtitle, data, attachment, other }

    var index: Int
    var kind: Kind
    var codecName: String
    /// The four letters the container calls the format by ("hvc1" and "hev1" are both HEVC); nil when it has none that can be written.
    var codecTag: String?
    var codecLongName: String?
    var profile: String?
    var language: String?
    var title: String?
    var isDefault = false
    var isForced = false
    var isHearingImpaired = false
    var isAttachedPicture = false
    /// An enhancement layer, a still image or a thumbnail track: not a picture of its own to choose.
    var isDependent = false
    var bitRate: Int64 = 0
    /// The advertised bandwidth of the variant this stream belongs to in an HLS master playlist (bits per second); 0 for everything else.
    var variantBitrate: Int64 = 0
    /// Where the track starts on the file's own clock, in seconds (nil when the file does not say).
    var startTime: Double?

    // video
    var width = 0
    var height = 0
    var sampleAspectRatio = 1.0
    /// Degrees counterclockwise the display matrix turns the picture to make it upright; 0 when none.
    var rotation = 0.0
    /// The file marks the picture as a 360-degree (or other spherical) one.
    var isSpherical = false
    /// QuickTime (MOV) has a mark for this kind of sphere: a whole or half one in one picture, not a cube or a part of one.
    var sphereFitsQuickTime = false
    /// The display matrix swaps width and height.
    var isRotatedSideways: Bool { (((Int((rotation / 90).rounded()) % 2) + 2) % 2) == 1 }
    var frameRate = 0.0
    /// Pictures a second over the whole file, where they come unevenly and are clearly fewer than `frameRate` says (else 0). That one is the finest step
    /// between two of them: a phone's 30 uneven pictures a second can lie on a grid of 120.
    var averageFrameRate = 0.0
    /// What a receiver has to keep up with.
    var steadyFrameRate: Double { averageFrameRate > 0 ? min(frameRate, averageFrameRate) : frameRate }
    var pixelFormat: String?
    /// The container's field_order tag: "progressive", "tff", "bff" or nil when it says nothing. A hint only;
    /// the decoder's per-frame flags decide what gets deinterlaced.
    var fieldOrderHint: String?
    /// The pictures of a file on this Mac were looked at when it was opened (`EngineSelector.lookingForTeeth`): the two fields show two moments.
    var fieldsLieApart = false
    var bitDepth = 8
    /// Color tags and HDR metadata (from the container, refined from the first decoded frame).
    var hdr = HDRMetadata()

    var colorPrimaries: String? { hdr.primaries }
    var colorTransfer: String? { hdr.transfer }
    var colorSpace: String? { hdr.matrix }

    // audio
    var sampleRate = 0
    /// Bits per sample of the source sound when the file says (0: lossy or not stated).
    var audioBitDepth = 0
    var channels = 0
    /// Bits per sample of the stored audio (16, 24, 32; 0 when the codec has none, such as lossy ones).
    var bitsPerSample = 0
    var channelLayout: String?

    var id: Int { index }

    var isHDR: Bool { hdrFormat != .sdr }

    /// Which HDR system the stream carries.
    var hdrFormat: HDRFormat { hdr.format }

    /// True once we know the stream is wide-gamut 10-bit HDR, so the window opts into EDR.
    var wantsEDR: Bool { isHDR && bitDepth >= 10 }

    /// "English · AAC · 5.1" / "H.264 · 1920×1080" for menus and the info sheet.
    var displayName: String {
        var parts: [String] = []
        let languageName = language.flatMap { Locale.current.localizedString(forLanguageCode: $0) ?? $0.uppercased() }
        if let title, !title.isEmpty { parts.append(title) }
        // "English · English" when the title is just the language name again.
        if let languageName, languageName.caseInsensitiveCompare(title ?? "") != .orderedSame { parts.append(languageName) }
        switch kind {
        case .audio:
            parts.append(codecDisplayName)
            if let channelLayout { parts.append(channelLayout.replacingOccurrences(of: "(side)", with: "")) }
        case .video:
            parts.append(codecDisplayName)
            if width > 0 { parts.append("\(width)×\(height)") }
        case .subtitle:
            parts.append(codecDisplayName)
        default:
            parts.append(codecName)
        }
        // (Not twice: a track that the file calls "Forced" says it already.)
        if isForced, title?.localizedCaseInsensitiveContains("forced") != true { parts.append("forced") }
        if isHearingImpaired { parts.append("SDH") }
        return parts.joined(separator: " · ")
    }

    var codecDisplayName: String {
        switch codecName {
        case "h264": "H.264"
        case "hevc": "HEVC"
        case "av1": "AV1"
        case "vp9": "VP9"
        case "vp8": "VP8"
        case "mpeg4": "MPEG-4 Part 2"
        case "msmpeg4v3": "DivX 3"
        case "mpeg2video": "MPEG-2"
        case "mpeg1video": "MPEG-1"
        case "vc1": "VC-1"
        case "wmv3": "WMV 9"
        case "prores": "ProRes"
        case "dnxhd": "DNxHD"
        case "mjpeg": "Motion JPEG"
        case "theora": "Theora"
        case "aac": "AAC"
        case "ac3": "Dolby Digital"
        case "eac3": "Dolby Digital Plus"
        case "truehd": "Dolby TrueHD"
        case "dts": profile.map { $0.contains("HD") ? "DTS-HD" : "DTS" } ?? "DTS"
        case "mp3": "MP3"
        case "mp2": "MP2"
        case "flac": "FLAC"
        case "alac": "Apple Lossless"
        case "opus": "Opus"
        case "vorbis": "Vorbis"
        case "wmav2", "wmapro", "wmav1": "WMA"
        case "subrip", "srt": "SRT"
        case "ass", "ssa": "ASS"
        case "webvtt": "WebVTT"
        case "mov_text": "Timed Text"
        case "hdmv_pgs_subtitle": "PGS"
        case "dvd_subtitle": "VobSub"
        case "dvb_subtitle": "DVB"
        case "eia_608": "Closed Captions"
        case "dvb_teletext": "Teletext"
        case "arib_caption": "ARIB Captions"
        default:
            if codecName.hasPrefix("pcm_") { "PCM" } else { codecName.uppercased() }
        }
    }

    var isBitmapSubtitle: Bool {
        ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"].contains(codecName)
    }
}

struct ChapterInfo: Equatable, Identifiable {
    var start: Double
    var end: Double
    var title: String?
    var id: Double { start }

    func displayTitle(index: Int) -> String { title ?? "Chapter \(index + 1)" }
}

/// HDR transfer system a video stream is tagged for.
enum HDRFormat: String, Equatable {
    case sdr, hdr10, hlg, dolbyVision

    var label: String {
        switch self {
        case .sdr: "SDR"
        case .hdr10: "HDR10 (PQ)"
        case .hlg: "HLG"
        case .dolbyVision: "Dolby Vision"
        }
    }

    var isHDR: Bool { self != .sdr }
}

/// Color signaling plus the static HDR metadata that travels with a video
/// stream: transfer function, primaries, matrix, mastering display luminance,
/// content light levels, and the Dolby Vision configuration when present.
struct HDRMetadata: Equatable {
    var transfer: String?          // "smpte2084" (PQ), "arib-std-b67" (HLG), "bt709"…
    var primaries: String?         // "bt2020", "bt709", "smpte432" (P3)…
    var matrix: String?            // "bt2020nc", "bt709"…
    var fullRange = false
    /// Mastering display (SMPTE ST 2086) luminance in cd/m².
    var maxLuminance: Double?
    var minLuminance: Double?
    /// Content light level (CTA-861.3).
    var maxCLL: Int?
    var maxFALL: Int?
    var dolbyVisionProfile: Int?
    var dolbyVisionLevel: Int?
    /// dv_bl_signal_compatibility_id: 1 = HDR10-compatible base layer, 4 = HLG, 2 = SDR, 0 = none.
    var dolbyVisionCompatibility: Int?

    var format: HDRFormat {
        // Profile 5 (IPTPQc2) is only Dolby Vision; other profiles carry a PQ/HLG base layer.
        if dolbyVisionProfile == 5 { return .dolbyVision }
        switch transfer {
        case "smpte2084": return .hdr10
        case "arib-std-b67": return .hlg
        default: return .sdr
        }
    }

    var isHDR: Bool { format.isHDR }
    var isWideGamut: Bool { primaries == "bt2020" || primaries == "smpte431" || primaries == "smpte432" }
    var hasStaticMetadata: Bool { maxLuminance != nil || maxCLL != nil }
    /// Dolby Vision that the extended engine cannot render correctly (no RPU processing).
    var needsDolbyVisionProcessing: Bool { dolbyVisionProfile == 5 }

    var dolbyVisionLabel: String? {
        guard let profile = dolbyVisionProfile else { return nil }
        var label = "Dolby Vision profile \(profile)"
        if let compat = dolbyVisionCompatibility, profile != 5 { label += ".\(compat)" }
        switch dolbyVisionCompatibility {
        case 1 where profile != 5: label += " (HDR10-compatible)"
        case 4 where profile != 5: label += " (HLG-compatible)"
        case 2 where profile != 5: label += " (SDR-compatible)"
        default: break
        }
        return label
    }

    /// "HDR10 (PQ)" / "HDR10 (PQ) · Dolby Vision profile 8.1 (HDR10-compatible)".
    var formatLabel: String {
        var label = format.label
        if let dv = dolbyVisionLabel, format != .dolbyVision { label += " · \(dv)" }
        else if format == .dolbyVision, let profile = dolbyVisionProfile { label += " profile \(profile)" }
        return label
    }

    /// "BT.2020 · PQ · mastered 1000 nits (min 0.0001) · MaxCLL 1000 · MaxFALL 400".
    var details: String {
        var parts: [String] = []
        if let primaries { parts.append(Self.primariesLabel(primaries)) }
        if let transfer { parts.append(Self.transferLabel(transfer)) }
        if let maxLuminance {
            var text = "mastered \(Self.nits(maxLuminance))"
            if let minLuminance { text += " (min \(Self.nits(minLuminance)))" }
            parts.append(text)
        }
        if let maxCLL { parts.append("MaxCLL \(maxCLL)") }
        if let maxFALL { parts.append("MaxFALL \(maxFALL)") }
        return parts.joined(separator: " · ")
    }

    static func primariesLabel(_ raw: String) -> String {
        switch raw {
        case "bt2020": "BT.2020"
        case "bt709": "BT.709"
        case "smpte432": "P3-D65"
        case "smpte431": "P3-DCI"
        case "bt470bg": "BT.601 (PAL)"
        case "smpte170m": "BT.601 (NTSC)"
        default: raw
        }
    }

    static func transferLabel(_ raw: String) -> String {
        switch raw {
        case "smpte2084": "PQ"
        case "arib-std-b67": "HLG"
        case "bt709": "BT.709 gamma"
        case "iec61966-2-1": "sRGB"
        case "bt2020-10", "bt2020-12": "BT.2020 gamma"
        default: raw
        }
    }

    static func nits(_ value: Double) -> String {
        if value >= 1 { return String(format: "%.0f nits", value) }
        return String(format: "%.4f nits", value).replacingOccurrences(of: "0+ nits$", with: " nits", options: .regularExpression)
    }
}

/// Which playback engine a file goes through.
enum EngineKind: String, Equatable {
    /// AVPlayer: the system decodes and renders; AirPlay, HDR and Dolby Vision as in QuickTime Player.
    case native
    /// FFmpeg demuxes and decodes (VideoToolbox when it can); AVSampleBufferDisplayLayer renders.
    case extended

    var label: String {
        switch self {
        case .native: "Native (AVFoundation)"
        case .extended: "Extended (FFmpeg + VideoToolbox)"
        }
    }
}

extension HDRMetadata {
    /// Frame-level tags win; container-only facts (Dolby Vision configuration) fill in.
    func merged(container: HDRMetadata) -> HDRMetadata {
        var m = self
        m.transfer = m.transfer ?? container.transfer
        m.primaries = m.primaries ?? container.primaries
        m.matrix = m.matrix ?? container.matrix
        m.maxLuminance = m.maxLuminance ?? container.maxLuminance
        m.minLuminance = m.minLuminance ?? container.minLuminance
        m.maxCLL = m.maxCLL ?? container.maxCLL
        m.maxFALL = m.maxFALL ?? container.maxFALL
        m.dolbyVisionProfile = m.dolbyVisionProfile ?? container.dolbyVisionProfile
        m.dolbyVisionLevel = m.dolbyVisionLevel ?? container.dolbyVisionLevel
        m.dolbyVisionCompatibility = m.dolbyVisionCompatibility ?? container.dolbyVisionCompatibility
        return m
    }
}
