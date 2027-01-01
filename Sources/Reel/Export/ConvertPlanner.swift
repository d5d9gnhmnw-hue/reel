import CFFmpeg
import CoreGraphics
import Foundation

/// Which tracks can go into which container without re-encoding, and what the presets do with each track.
enum ContainerFit {
    /// Picture codecs the MP4 box can hold (what Apple's players accept, plus the ones FFmpeg writes dependably).
    static let mp4Video: Set<String> = ["h264", "hevc", "av1", "mpeg4", "mpeg2video", "vp9", "mjpeg", "png"]
    /// AV1 is not here: FFmpeg's MOV muxer refuses it ("av1 only supported in MP4 and AVIF"), so a copy into MOV would fail after it started.
    static let movVideo: Set<String> = ["h264", "hevc", "prores", "mpeg4", "mpeg2video", "mjpeg", "png", "dnxhd"]
    /// MP3 and MP2 are not here: Apple's players leave that track out, and the film is silent.
    static let mp4Audio: Set<String> = ["aac", "ac3", "eac3", "alac", "flac", "opus"]
    /// FLAC and Opus are not here: the MOV muxer refuses them as it does AV1.
    static let movAudio: Set<String> = ["aac", "ac3", "eac3", "mp3", "alac",
                                        "pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s24be", "pcm_s32le", "pcm_f32le"]
    static let textSubtitles: Set<String> = ["subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text"]

    static func videoFits(_ codec: String, in container: OutputContainer) -> Bool {
        switch container {
        case .mp4: mp4Video.contains(codec)
        case .mov: movVideo.contains(codec)
        case .matroska: matroskaHolds(codec)
        default: false
        }
    }

    static func audioFits(_ codec: String, in container: OutputContainer) -> Bool {
        switch container {
        case .mp4: mp4Audio.contains(codec)
        case .mov: movAudio.contains(codec)
        case .ipod: ["aac", "alac"].contains(codec)
        case .matroska, .mka: matroskaHolds(codec)
        case .flac: codec == "flac"
        case .mp3: codec == "mp3"
        case .ac3: codec == "ac3"
        case .eac3: codec == "eac3"
        case .opus: codec == "opus"
        case .adts: codec == "aac"
        }
    }

    /// Whether FFmpeg's Matroska writer takes this codec.
    static func matroskaHolds(_ codec: String) -> Bool {
        guard let descriptor = avcodec_descriptor_get_by_name(codec) else { return true }
        return matroskaHolds(descriptor.pointee.id)
    }

    static func matroskaHolds(_ id: AVCodecID) -> Bool {
        // In its tables, and refused all the same when the file is started.
        if [AV_CODEC_ID_ATRAC3, AV_CODEC_ID_COOK, AV_CODEC_ID_RA_288, AV_CODEC_ID_SIPR, AV_CODEC_ID_RV10, AV_CODEC_ID_RV20, AV_CODEC_ID_RV30].contains(id) { return false }
        guard let matroska = av_guess_format("matroska", nil, nil) else { return true }
        if avformat_query_codec(matroska, id, FF_COMPLIANCE_NORMAL) == 1 { return true }
        // Codecs it has no name of its own for go in under their AVI, WAV or QuickTime tag; it has none of that for subtitles.
        func hasTag(_ table: OpaquePointer?) -> Bool {
            var tables = [table, nil]
            return av_codec_get_tag(&tables, id) != 0
        }
        switch avcodec_get_type(id) {
        case AVMEDIA_TYPE_AUDIO: return hasTag(avformat_get_riff_audio_tags())
        case AVMEDIA_TYPE_VIDEO: return hasTag(avformat_get_riff_video_tags()) || hasTag(avformat_get_mov_video_tags())
        default: return false
        }
    }

    enum SubtitleFit: Equatable {
        case copy
        case convertText(String)
        case no(String)
    }

    static func subtitleFit(_ codec: String, in container: OutputContainer) -> SubtitleFit {
        switch container {
        case .matroska, .mka:
            // Matroska has no slot for MP4 timed text; it is written as SRT (the words and timing stay, the styling is simplified).
            if codec == "mov_text" || codec == "text" { return .convertText("srt") }
            return matroskaHolds(codec) ? .copy : .no(reason(codec, kind: .subtitle, container: container))
        case .mp4, .mov:
            if codec == "mov_text" { return .copy }
            if textSubtitles.contains(codec) { return .convertText("mov_text") }
            guard StreamInfo(index: 0, kind: .subtitle, codecName: codec).isBitmapSubtitle else { return .no(reason(codec, kind: .subtitle, container: container)) }
            return .no("picture-based subtitles cannot go in \(container.title)")
        default: return .no("this file type holds no subtitles")
        }
    }

    /// The container a lone audio track goes in without re-encoding.
    static func audioContainer(for codec: String) -> OutputContainer {
        switch codec {
        case "aac", "alac": .ipod
        case "mp3": .mp3
        case "flac": .flac
        case "ac3": .ac3
        case "eac3": .eac3
        case "opus": .opus
        default: .mka
        }
    }

    /// Why a codec cannot go in a container, in the words the sheet uses.
    static func reason(_ codec: String, kind: StreamInfo.Kind, container: OutputContainer) -> String {
        let name = StreamInfo(index: 0, kind: kind, codecName: codec).codecDisplayName
        return "\(name) cannot go in \(container.title)"
    }
}

enum ConvertPlanner {
    /// Longest picture side an encoder gets (8K). Anything larger is capped.
    static let largestSide = 8192

    static let keyFrameNote = "Cutting without re-encoding can only start at a key frame, so the new file may begin a little before the start time you chose."

    static func plan(info whole: MediaInfo, request: ConvertRequest, sourceBytes: Int64? = nil) -> ConvertPlan {
        // Only one program of a broadcast, or one quality of a list (ProgramStreams.swift): its picture, its sound, its subtitles.
        let elsewhere = whole.streamsOfOtherPrograms(request.program)
        var info = whole
        info.streams.removeAll { elsewhere.contains($0.index) }
        // The size of a list of pieces is that of the text file, not of the pictures and sound.
        let sourceBytes = whole.container.contains("hls") ? nil : sourceBytes
        var notes: [String] = []
        var blocker: String?
        let duration = info.duration
        let preset = request.preset

        // Time range.
        var trimStart: Double?, trimEnd: Double?
        if request.trimmed {
            let from = max(0, request.from ?? 0)
            let to = request.to ?? duration
            if !(from.isFinite && to.isFinite) || to <= from + 0.05 {
                blocker = "The end time has to be after the start time."
            } else if duration > 0, from >= duration {
                blocker = "The start time is past the end of the video."
            } else {
                trimStart = from > 0.0005 ? from : nil
                trimEnd = (duration > 0 && to >= duration - 0.001) ? nil : to
            }
        }
        var effectiveDuration = duration
        if let a = trimStart ?? (trimEnd != nil ? 0 : nil) { effectiveDuration = max(0, (trimEnd ?? duration) - a) }

        // Container.
        var container: OutputContainer
        var audioOnlyCodec: String?
        switch preset {
        case .keepQuality: container = request.container
        case .appleHEVC, .appleH264, .smaller1080, .smaller720: container = .mp4
        case .editing: container = .mov
        case .audioAAC, .audioALAC: container = .ipod
        case .audioFLAC: container = .flac
        case .audioMP3: container = .mp3
        case .audioOpus: container = .opus
        case .audioCopy:
            let chosen = chosenAudio(info: info, request: request).first
            audioOnlyCodec = chosen?.codecName
            container = chosen.map { ContainerFit.audioContainer(for: $0.codecName) } ?? .mka
        }
        _ = audioOnlyCodec

        var tracks: [TrackPlan] = []
        var estimatedBitsPerSecond = 0.0
        let video = info.primaryVideo

        // --- Video ---
        if preset.isAudioOnly {
            for v in info.videoStreams {
                tracks.append(TrackPlan(sourceIndex: v.index, kind: .video, title: v.displayName, action: .drop("only the sound is kept")))
            }
            // Cover art goes along when the new file can carry it.
            for v in info.streams where v.kind == .video && v.isAttachedPicture {
                let carries = [OutputContainer.ipod, .mp3, .flac].contains(container)
                tracks.append(TrackPlan(sourceIndex: v.index, kind: .video, title: v.displayName,
                                        action: carries ? .copy : .drop("this file type holds no cover art")))
            }
        } else if let video {
            switch preset {
            case .keepQuality:
                if ContainerFit.videoFits(video.codecName, in: container) {
                    var action = TrackAction.copy
                    if container.isAppleBox, video.codecName == "hevc" {
                        // Dolby Vision streams get the Dolby tag, which Apple devices need to switch the display into Dolby Vision.
                        // MOV files take hvc1 only (their muxer refuses dvh1); MP4 files carry the Dolby tag.
                        let tag = video.hdr.dolbyVisionProfile != nil && container == .mp4 ? "dvh1" : "hvc1"
                        action = .copyRetagged(tag)
                        notes.append(tag == "dvh1" ? "HEVC is tagged for Apple devices (Dolby Vision)." : "HEVC is tagged so Apple devices play it.")
                        if video.hdr.dolbyVisionProfile != nil, container == .mov {
                            if video.hdr.dolbyVisionProfile == 5 {
                                notes.append("QuickTime (MOV) files cannot carry the Dolby Vision information, and this film (profile 5) has no ordinary picture under it: its colors would come out wrong. MP4 and Matroska (MKV) keep it.")
                            } else {
                                notes.append("QuickTime (MOV) files cannot carry the Dolby Vision layer: the \(pictureUnder(video.hdr)) picture stays, and the Dolby Vision layer is left out. MP4 and Matroska keep it.")
                            }
                        }
                    }
                    // It goes in all the same: VLC and Reel play it from there.
                    if container.isAppleBox, ["vp9", "av1"].contains(video.codecName) || (video.codecName == "mpeg4" && video.profile != "Simple Profile") {
                        notes.append("\(video.codecName == "av1" ? "Older Macs and iPhones" : "QuickTime Player, iPhone and iPad") cannot show this picture (\(video.codecDisplayName)). For a file that plays there, choose Apple Devices (HEVC).")
                    }
                    tracks.append(TrackPlan(sourceIndex: video.index, kind: .video, title: video.displayName, action: action))
                    estimatedBitsPerSecond += Double(max(video.bitRate, 0))
                } else {
                    let why = ContainerFit.reason(video.codecName, kind: .video, container: container)
                    tracks.append(TrackPlan(sourceIndex: video.index, kind: .video, title: video.displayName, action: .drop(why)))
                    blocker = blocker ?? "\(why). \(container == .matroska ? "Convert" : "Pick Matroska (MKV), or convert") the picture with Apple Devices (HEVC)."
                }
            default:
                planVideoEncode(video: video, request: request, container: container, tracks: &tracks, notes: &notes, blocker: &blocker, bitsPerSecond: &estimatedBitsPerSecond)
            }
            for other in info.videoStreams where other.index != video.index {
                tracks.append(TrackPlan(sourceIndex: other.index, kind: .video, title: other.displayName, action: .drop("only the main picture is kept")))
            }
            for pic in info.streams where pic.kind == .video && pic.isAttachedPicture {
                let ok = ["mjpeg", "png"].contains(pic.codecName) && container != .mka
                tracks.append(TrackPlan(sourceIndex: pic.index, kind: .video, title: pic.displayName,
                                        action: ok ? .copy : .drop("cover art cannot go in \(container.title)")))
            }
        } else if !preset.isAudioOnly, !(preset == .keepQuality && container.isMatroska && !info.audioStreams.isEmpty) {
            // (A recording of a song or a podcast is such a copy.)
            blocker = blocker ?? "This file has no picture. Choose an Audio Only preset."
        }

        // --- Audio ---
        var audio = chosenAudio(info: info, request: request)
        if request.audioStreams == nil, let wanted = LanguageCodes.normalize(request.audioLanguage), !info.audioStreams.isEmpty {
            let name = Locale(identifier: "en_US").localizedString(forLanguageCode: wanted)?.capitalized ?? wanted
            if info.audioStreams.contains(where: { LanguageCodes.normalize($0.language) == wanted }) { notes.append("Only the \(name) sound is kept.") }
            else { notes.append("This file has no \(name) sound; its default sound track is kept.") }
        }
        // A broadcast can name a sound track on which nothing comes: it has no rate and no channels, and no file can be started with it.
        for silent in audio where silent.sampleRate <= 0 && silent.channels <= 0 && audio.contains(where: { $0.sampleRate > 0 }) {
            tracks.append(TrackPlan(sourceIndex: silent.index, kind: .audio, title: silent.displayName, action: .drop("no sound was found on it")))
            audio.removeAll { $0.index == silent.index }
        }
        if audio.isEmpty, info.audioStreams.isEmpty, preset.isAudioOnly { blocker = blocker ?? "This file has no sound." }
        if container == .mp3 || container == .flac || container == .ac3 || container == .eac3 || container == .opus || container == .adts || container == .ipod {
            // One track per file for these types (M4A could hold more, but players use the first).
            if audio.count > 1 {
                for extra in audio.dropFirst() {
                    tracks.append(TrackPlan(sourceIndex: extra.index, kind: .audio, title: extra.displayName, action: .drop("this file type holds one sound track")))
                }
                audio = Array(audio.prefix(1))
                notes.append("Only the first chosen sound track goes in a \(container.title) file.")
            }
        }
        let stereoOnly = preset == .smaller720 || preset == .smaller1080
        for a in audio {
            let (action, note) = audioAction(a, preset: preset, container: container, stereoOnly: stereoOnly)
            tracks.append(TrackPlan(sourceIndex: a.index, kind: .audio, title: a.displayName, action: action, note: note))
            switch action {
            case .copy, .copyRetagged: estimatedBitsPerSecond += Double(a.bitRate)
            case .encodeAudio(let e): estimatedBitsPerSecond += Double(e.bitRate)
            default: break
            }
            if let note { notes.append(note) }
        }
        for a in info.audioStreams where !audio.contains(where: { $0.index == a.index }) && !tracks.contains(where: { $0.sourceIndex == a.index }) {
            tracks.append(TrackPlan(sourceIndex: a.index, kind: .audio, title: a.displayName, action: .drop("not chosen")))
        }

        // --- Subtitles ---
        if preset.isAudioOnly || [.mp3, .flac, .ac3, .eac3, .opus, .adts, .ipod].contains(container) {
            for s in info.subtitleStreams { tracks.append(TrackPlan(sourceIndex: s.index, kind: .subtitle, title: s.displayName, action: .drop("only the sound is kept"))) }
        } else {
            let wanted = request.subtitleStreams.map(Set.init)
            var droppedBitmap = false
            for s in info.subtitleStreams {
                if request.burnSubtitle == s.index, preset.reencodesVideo {
                    tracks.append(TrackPlan(sourceIndex: s.index, kind: .subtitle, title: s.displayName, action: .burnIn, note: "Drawn into the picture with your subtitle style."))
                    continue
                }
                if let wanted, !wanted.contains(s.index) {
                    tracks.append(TrackPlan(sourceIndex: s.index, kind: .subtitle, title: s.displayName, action: .drop("not chosen")))
                    continue
                }
                switch ContainerFit.subtitleFit(s.codecName, in: container) {
                case .copy: tracks.append(TrackPlan(sourceIndex: s.index, kind: .subtitle, title: s.displayName, action: .copy))
                case .convertText(let name): tracks.append(TrackPlan(sourceIndex: s.index, kind: .subtitle, title: s.displayName, action: .convertSubtitle(name), note: "Text subtitles are converted to the \(container.title) text format; styling is simplified."))
                case .no(let why):
                    droppedBitmap = droppedBitmap || s.isBitmapSubtitle && !container.isMatroska
                    tracks.append(TrackPlan(sourceIndex: s.index, kind: .subtitle, title: s.displayName, action: .drop(why)))
                }
            }
            if droppedBitmap, preset.reencodesVideo { notes.append("Picture-based subtitles cannot go in \(container.title). Choose one to draw into the picture, or use Matroska (MKV) with Keep Quality.") }
            else if droppedBitmap { notes.append("Picture-based subtitles cannot go in \(container.title); they are left out. Matroska (MKV) keeps them.") }
            if request.burnSubtitle != nil, !preset.reencodesVideo { notes.append("Drawing a subtitle into the picture needs a preset that re-encodes the picture.") }
        }

        for s in whole.streams where elsewhere.contains(s.index) {
            tracks.append(TrackPlan(sourceIndex: s.index, kind: s.kind, title: s.displayName, action: .drop("belongs to another program or quality")))
        }

        // Data tracks and attachments (fonts).
        for s in info.streams where s.kind == .data || s.kind == .attachment || s.kind == .other {
            let keepFonts = s.kind == .attachment && container.isMatroska
            tracks.append(TrackPlan(sourceIndex: s.index, kind: s.kind, title: s.codecName, action: keepFonts ? .copy : .drop(s.kind == .attachment ? "attachments need Matroska" : "no use outside the original file")))
        }

        if trimStart != nil || trimEnd != nil {
            if preset.isStreamCopy {
                notes.append(keyFrameNote)
            } else {
                notes.append("The cut is exact to the frame.")
            }
        }
        if !request.picture.isNeutral, !preset.reencodesVideo, !preset.isAudioOnly {
            notes.append("Rotating or cropping needs a preset that re-encodes the picture, so it is not applied here.")
        }
        if request.hasAdjustments, !preset.reencodesVideo, !preset.isAudioOnly {
            notes.append("Video Adjustments change the picture, so they need a preset that re-encodes it. They are not applied here.")
        }
        if info.tags.keys.contains(where: MediaConverter.isPlaceTag) { notes.append("The place where this was filmed is left out of the new file.") }
        if container == .mov, !preset.isAudioOnly, let v = info.primaryVideo, v.isSpherical, !v.sphereFitsQuickTime {
            notes.append("QuickTime (MOV) files cannot carry this film's 360-degree mark. MP4 keeps it.")
        }
        tracks.sort { $0.sourceIndex < $1.sourceIndex }

        var bytes = FFmpeg.clampedInt64(max(0, estimatedBitsPerSecond / 8 * effectiveDuration))   // the length a damaged file gives can be any number
        if preset.isStreamCopy, bytes == 0, let sourceBytes, duration > 0 { bytes = Int64(Double(sourceBytes) * effectiveDuration / duration) }
        if preset.isStreamCopy, let sourceBytes, duration > 0, info.bitRate > 0 {
            bytes = min(bytes == 0 ? Int64.max : bytes, Int64(Double(sourceBytes) * effectiveDuration / duration))
        }
        return ConvertPlan(container: container, tracks: tracks, notes: dedup(notes), estimatedBytes: bytes, duration: effectiveDuration, blocker: blocker,
                           trimStart: trimStart, trimEnd: trimEnd)
    }

    private static func dedup(_ lines: [String]) -> [String] {
        var seen = Set<String>()
        return lines.filter { seen.insert($0).inserted }
    }

    static func chosenAudio(info: MediaInfo, request: ConvertRequest) -> [StreamInfo] {
        let all = info.audioStreams
        if let chosen = request.audioStreams { return all.filter { chosen.contains($0.index) } }
        if let wanted = LanguageCodes.normalize(request.audioLanguage), !all.isEmpty {
            let matches = all.filter { LanguageCodes.normalize($0.language) == wanted }
            if !matches.isEmpty { return matches }
            if let fallback = all.first(where: \.isDefault) ?? all.first { return [fallback] }
        }
        if request.preset.isAudioOnly {
            // Lone audio files take the default track unless one was chosen.
            if let d = all.first(where: \.isDefault) ?? all.first { return [d] }
            return []
        }
        return all
    }

    // MARK: Video

    /// What a Dolby Vision film (not profile 5) shows without its Dolby Vision information.
    private static func pictureUnder(_ hdr: HDRMetadata) -> String {
        switch hdr.format {
        case .hlg: "HLG"
        case .sdr: "standard-range"
        default: "HDR10"
        }
    }

    private static func planVideoEncode(video: StreamInfo, request: ConvertRequest, container: OutputContainer, tracks: inout [TrackPlan],
                                        notes: inout [String], blocker: inout String?, bitsPerSecond: inout Double) {
        let preset = request.preset
        let hdr = video.hdr.format
        if video.hdr.dolbyVisionProfile == 5 {
            blocker = blocker ?? "This Dolby Vision profile has no standard HDR picture inside to convert. Use Keep Quality to keep it as it is."
        }
        let isHDR = hdr.isHDR
        var encoder: String
        var tenBit: Bool
        var toneMap = false
        switch preset {
        case .appleH264:
            encoder = "h264_videotoolbox"
            tenBit = false
            if isHDR {
                toneMap = true
                notes.append("This video is HDR. H.264 is converted to standard range with Core Image tone mapping on the GPU (HLG and HDR10 both map to the standard BT.709 picture).")
            }
        case .editing:
            encoder = "prores_videotoolbox"
            tenBit = true
            if isHDR { notes.append("HDR is kept: ProRes is written 10-bit with the same HDR color tags.") }
        default:
            encoder = "hevc_videotoolbox"
            tenBit = video.bitDepth >= 10 || isHDR
            // (Profile 5 is not converted at all, and the sheet says why: nothing of it is "kept".)
            if isHDR, video.hdr.dolbyVisionProfile != 5 { notes.append("HDR is kept: HEVC Main 10 with the same HDR color tags and brightness data." + (video.hdr.dolbyVisionProfile != nil ? " The Dolby Vision layer is dropped; the \(pictureUnder(video.hdr)) picture stays." : "")) }
        }
        if isHDR, request.hdrHandling == .toneMap, !toneMap {
            toneMap = true
            tenBit = false
            notes.removeAll { $0.hasPrefix("HDR is kept") }
            notes.append("HDR is converted to standard range on request, with Core Image tone mapping on the GPU. The new file is an ordinary SDR picture.")
        }

        // Size: square pixels, the picture's own turn applied by the display matrix, the owner's turn/crop applied by Core Image.
        let shownGeometry = PictureGeometry.shownSize(width: video.width, height: video.height, sampleAspect: video.sampleAspectRatio, picture: request.picture)
        var w = shownGeometry.width, h = shownGeometry.height
        // The decoded picture is upright only after the display matrix: keep it as stored and let the matrix turn it, so the
        // size cap talks about the shown picture.
        let shownH = video.isRotatedSideways ? w : h
        let cap = Double(min(request.maxHeight ?? preset.maxHeight ?? Int.max, largestSide))
        if shownH > cap {
            let k = cap / shownH
            w *= k; h *= k
        }
        let maxSide = Double(largestSide)
        if max(w, h) > maxSide { let k = maxSide / max(w, h); w *= k; h *= k }
        let width = max(2, Int(w) & ~1), height = max(2, Int(h) & ~1)
        let usesCI = toneMap || request.burnSubtitle != nil || !request.picture.isNeutral || request.hasAdjustments
        var rateCap: Double?
        // A browser's recording does not say how many it has (0): the limit asked for holds there too.
        if let limit = request.maxFrameRate, limit > 0, video.frameRate > limit + 0.01 || video.frameRate <= 0 {
            rateCap = limit
            notes.append(String(format: "The picture is limited to %g pictures a second", limit) + (video.frameRate > 0 ? String(format: " (the file has %.3g).", video.frameRate) : "."))
        }
        var deinterlace = request.deinterlace
        if !deinterlace, request.deinterlaceAutomatic, preset.reencodesVideo, let verdict = request.interlaceFromCacheOnly ? InterlaceDetector.cachedVerdict(video: video, url: request.source) : InterlaceDetector.detect(video: video, url: request.source) {
            deinterlace = verdict.interlaced
            notes.append(verdict.interlaced ? "The picture is interlaced, so it is deinterlaced (Automatic): \(verdict.text)." : "The picture is not interlaced, so it is left as it is (Automatic).")
        }
        if deinterlace { notes.append("The picture is deinterlaced (bwdif) first, which takes it off the video chip for that step; the hardware encoder still does the encoding.") }
        let enc = VideoEncode(encoder: encoder, tenBit: tenBit, toneMap: toneMap, width: width, height: height, usesCoreImage: usesCI, frameRateCap: rateCap, deinterlace: deinterlace)
        tracks.append(TrackPlan(sourceIndex: video.index, kind: .video, title: video.displayName, action: .encodeVideo(enc),
                                note: width == video.width && height == video.height ? nil : "Resized to \(width)×\(height)."))
        bitsPerSecond += ConvertEstimate.videoBitsPerSecond(encode: enc, fps: video.frameRate, quality: request.quality)
        if enc.usesCoreImage, !toneMap, !request.picture.isNeutral { notes.append("Rotation and crop are applied on the GPU with Core Image.") }
        if let adjustments = request.adjustments, request.hasAdjustments {
            notes.append("Video Adjustments (\(adjustments.activeNames)) are applied on the GPU by the same stage the player uses, on the picture's own color values.")
        }
    }

    // MARK: Audio

    static func audioAction(_ a: StreamInfo, preset: ConvertPreset, container: OutputContainer, stereoOnly: Bool) -> (TrackAction, String?) {
        let codec = a.codecName
        let channels = max(1, a.channels)
        let lossless = ["flac", "alac", "truehd", "mlp", "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_s16be", "pcm_s24be", "pcm_f32le", "wavpack", "tta", "ape"].contains(codec) || codec.hasPrefix("pcm_")
        switch preset {
        case .audioAAC:
            return (.encodeAudio(AudioEncode(encoder: "aac_at", bitRate: aacRate(channels: min(channels, 6), scale: 1), channels: min(channels, 6))), channels > 6 ? "Sound with more than six channels is mixed down to 5.1." : nil)
        case .audioALAC:
            let mixes = channels > 6 && !alacKeeps(a)
            return (.encodeAudio(AudioEncode(encoder: "alac", bitRate: Int(max(a.bitRate, 700_000)), channels: mixes ? 6 : min(channels, 8))),
                    mixes ? "Apple Lossless cannot hold this sound with more than six channels, so it is mixed down to 5.1. FLAC keeps every channel." : nil)
        case .audioFLAC:
            return (.encodeAudio(AudioEncode(encoder: "flac", bitRate: Int(max(a.bitRate, 700_000)), channels: min(channels, 8))), nil)
        case .audioMP3:
            return (.encodeAudio(AudioEncode(encoder: "libmp3lame", bitRate: 256_000, channels: min(channels, 2))), channels > 2 ? "MP3 holds two channels, so the sound is mixed down to stereo." : nil)
        case .audioOpus:
            return (.encodeAudio(AudioEncode(encoder: "libopus", bitRate: 128_000, channels: min(channels, 2))), channels > 2 ? "Opus is written as stereo here, so the sound is mixed down to two channels." : nil)
        case .editing:
            return (.encodeAudio(AudioEncode(encoder: "pcm_s24le", bitRate: 48_000 * 24 * min(channels, 8), channels: min(channels, 8))), nil)
        case .keepQuality, .audioCopy:
            if ContainerFit.audioFits(codec, in: container) { return (.copy, nil) }
            // Cannot go in: convert only this track.
            if lossless {
                let (encoder, name) = losslessEncoder(a, container: container), kept = min(channels, 8)
                let rate = encoder == "pcm_s24le" ? 24 * kept * Int(max(a.sampleRate, 48_000)) : Int(max(a.bitRate, 700_000))
                return (.encodeAudio(AudioEncode(encoder: encoder, bitRate: rate, channels: kept)),
                        "\(ContainerFit.reason(codec, kind: .audio, container: container)). This track is converted to \(name); everything else is copied.")
            }
            if channels > 2 {
                return (.encodeAudio(AudioEncode(encoder: "eac3", bitRate: channels > 5 ? 640_000 : 448_000, channels: min(channels, 6))),
                        "\(ContainerFit.reason(codec, kind: .audio, container: container)). This track is converted to E-AC-3; everything else is copied.")
            }
            return (.encodeAudio(AudioEncode(encoder: "aac_at", bitRate: aacRate(channels: channels, scale: 1), channels: channels)),
                    "\(ContainerFit.reason(codec, kind: .audio, container: container)). This track is converted to AAC; everything else is copied.")
        case .appleHEVC, .appleH264, .smaller1080, .smaller720:
            // (MP3 in an MP4 is silent on Apple's devices and in AVFoundation.)
            if !stereoOnly, ContainerFit.audioFits(codec, in: container), ["aac", "ac3", "eac3", "alac"].contains(codec) { return (.copy, nil) }
            let ch = min(channels, 6)
            let scale = stereoOnly ? 0.75 : 1.0
            return (.encodeAudio(AudioEncode(encoder: "aac_at", bitRate: aacRate(channels: ch, scale: scale), channels: ch)), nil)
        }
    }

    /// What a copied sound track becomes that cannot stay as it is because some of it is missing: lossless sound stays lossless.
    static func writtenAnew(_ a: StreamInfo, container: OutputContainer) -> AudioEncode {
        let channels = max(1, a.channels)
        if ["flac", "alac"].contains(a.codecName) || a.codecName.hasPrefix("pcm_") {
            return AudioEncode(encoder: losslessEncoder(a, container: container).encoder, bitRate: Int(max(a.bitRate, 700_000)), channels: min(channels, 8))
        }
        if channels > 2 { return AudioEncode(encoder: "eac3", bitRate: 640_000, channels: min(channels, 6)) }
        return AudioEncode(encoder: "aac_at", bitRate: aacRate(channels: channels, scale: 1.2), channels: channels)
    }

    /// Apple Lossless has one arrangement for each number of channels; sound in another one is mixed into it. Whether every channel of `a` keeps its place.
    static func alacKeeps(_ a: StreamInfo) -> Bool {
        guard a.channels > 2 else { return true }
        guard let layout = a.channelLayout, !layout.isEmpty, !layout.contains("channels") else { return a.channels < 8 }
        return ["3.0", "4.0", "5.0", "5.0(side)", "5.1", "5.1(side)", "6.1", "6.1(back)", "7.1(wide)"].contains(layout)
    }

    /// What a lossless track becomes that cannot go in as it is, so that no channel is lost.
    static func losslessEncoder(_ a: StreamInfo, container: OutputContainer) -> (encoder: String, name: String) {
        let flacKeeps = a.channels <= 2 || a.channels > 6 || ["3.0", "quad", "quad(side)", "5.0", "5.0(side)", "5.1", "5.1(side)"].contains(a.channelLayout ?? "")
        if container.isMatroska { return flacKeeps ? ("flac", "FLAC") : ("alac", "Apple Lossless") }
        if alacKeeps(a) { return ("alac", "Apple Lossless") }
        if container == .mov { return ("pcm_s24le", "uncompressed 24-bit sound") }   // it holds no FLAC
        return flacKeeps && container == .mp4 ? ("flac", "FLAC") : ("alac", "Apple Lossless")
    }

    static func aacRate(channels: Int, scale: Double) -> Int {
        let base: Int
        switch channels {
        case 1: base = 96_000
        case 2: base = 160_000
        case 3...4: base = 256_000
        default: base = 384_000
        }
        return Int(Double(base) * scale)
    }
}
