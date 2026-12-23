import AVFoundation
import Foundation

/// How a file goes out: its video and sound unchanged ("copy"), or converted on the hardware. Decided from the file's own streams.
struct StreamPlan: Equatable {
    enum Video: Equatable {
        case none
        case copy
        /// Re-encoded with the VideoToolbox hardware encoder.
        case encode(codec: EncodedVideo, reason: String)
    }

    enum Audio: Equatable {
        case none
        case copy
        case encode(reason: String)
    }

    enum EncodedVideo: String, Equatable { case h264 = "H.264", hevc = "HEVC" }

    var video: Video
    var audio: Audio
    var videoStreamIndex: Int?
    var audioStreamIndex: Int?
    /// What the window changed about the picture (turn, mirror, crop, Video Adjustments sliders) and the subtitle streams of the file drawn into it
    /// (the chosen one, then the second one). Either one makes the picture a re-encode.
    var look = OutputPictureStage.Look()
    var burnStreams: [Int] = []
    var subtitleStyle = ConvertSubtitleStyle()
    /// A converted picture is kept inside what the receiver takes (nil: as it is).
    var limit: CastReceiverProfile.Limit?
    var changesPicture: Bool { !look.isNeutral || !burnStreams.isEmpty }
    /// Plain notes for the sheet ("Subtitles are not sent", "HDR is kept").
    var notes: [String] = []

    var isCopy: Bool {
        if case .encode = video { return false }
        if case .encode = audio { return false }
        return true
    }
    var needsVideoEncoder: Bool { if case .encode = video { return true } else { return false } }

    /// "Copy: the video and sound go out unchanged." / "Re-encode: the video is converted to H.264 on the hardware encoder."
    var summary: String {
        var parts: [String] = []
        switch video {
        case .none: break
        case .copy: parts.append("the video goes out unchanged")
        case .encode(let codec, let reason): parts.append("the video is converted to \(codec.rawValue) by the hardware encoder (\(reason))")
        }
        switch audio {
        case .none: break
        case .copy: parts.append("the sound goes out unchanged")
        case .encode(let reason): parts.append("the sound is converted to AAC (\(reason))")
        }
        guard !parts.isEmpty else { return "Nothing to stream." }
        if case .copy = video, case .copy = audio { return "Nothing is converted: the video and the sound go out as they are." }
        let text = parts.joined(separator: "; ")
        return (isCopy ? "No re-encoding: " : "Re-encoding: ") + text + "."
    }

    /// Sound every HLS player reads (Apple, Chromecast and browsers alike). FLAC and ALAC are legal in fMP4 but not read everywhere.
    static let copyableAudio: Set<String> = ["aac", "ac3", "eac3"]
    /// Sound this much later than the picture (seconds) is no longer copied.
    static let lateSoundTolerance = 0.1

    /// - Parameters:
    ///   - audioIndex: the sound track in use in the window (nil: the file's default).
    ///   - fromDisc: the title comes off a DVD or Blu-ray: its Dolby Digital has no frame size in a header (the MP4 writer refuses to copy it), so the sound is converted.
    ///   - forceEncode: convert even when the file could be copied (the sheet's switch; it is also how the two paths are compared).
    ///   - h264Only: the receiver (a Chromecast model known not to play HEVC) takes H.264 only: a video that would have been copied as HEVC or sent as 10-bit is converted to 8-bit H.264.
    ///   - receiver: the Chromecast model cast to, when known: a picture larger or faster than it takes is converted and brought inside.
    ///   - keyGap: what `KeyPictureGap` found; a copy of a video with a long wait between key pictures is converted instead (nil: not measured).
    static func make(info: MediaInfo, audioIndex: Int? = nil, forceEncode: Bool = false, fromDisc: Bool = false, look: OutputPictureStage.Look = .init(),
                     burnStreams: [Int] = [], subtitleStyle: ConvertSubtitleStyle = ConvertSubtitleStyle(), keyGap: KeyPictureGap.Result? = nil, h264Only: Bool = false,
                     receiver: CastReceiverProfile? = nil) -> StreamPlan {
        var plan = StreamPlan(video: .none, audio: .none)
        plan.look = look
        plan.burnStreams = Array(burnStreams.prefix(2))
        plan.subtitleStyle = subtitleStyle
        if let v = info.primaryVideo {
            plan.videoStreamIndex = v.index
            var copyable = canCopyVideo(v)
            if copyable.ok, h264Only, v.codecName != "h264" || v.bitDepth > 8 { copyable = (false, "the receiver does not play \(v.codecName == "hevc" ? "HEVC" : "10-bit video")") }
            if copyable.ok, h264Only, v.isHDR { copyable = (false, "the receiver does not show HDR") }
            // A picture the receiver's H.264 decoder does not take (too large or too fast); HEVC has its own, larger figures.
            let beyondH264 = receiver.map { !$0.h264.takes(v) } ?? false
            if copyable.ok, let receiver, !(v.codecName == "hevc" && receiver.playsHEVC ? receiver.hevc : receiver.h264).takes(v) {
                copyable = (false, "the receiver does not take a picture that large or fast")
            }
            if copyable.ok, let keyGap, keyGap.longestGap > KeyPictureGap.tolerableGap {
                copyable = (false, KeyPictureGap.sentence(keyGap) + ", so a copy would make pieces that long; it is converted with a key picture every 2 s")
            }
            if copyable.ok, !forceEncode, !plan.changesPicture {
                plan.video = .copy
            } else {
                // HEVC keeps 10-bit and HDR; H.264 is what every TV can play.
                let wantsHEVC = !h264Only && (v.bitDepth > 8 || v.isHDR || v.codecName == "hevc" || beyondH264 && receiver?.playsHEVC == true)
                plan.limit = receiver.map { wantsHEVC && $0.playsHEVC ? $0.hevc : $0.h264 }
                let reason = plan.changesPicture && copyable.ok && !forceEncode ? "the picture is changed as in the window" : forceEncode && copyable.ok ? "chosen in the sheet" : (copyable.reason ?? "not a format HLS can carry")
                plan.video = .encode(codec: wantsHEVC ? .hevc : .h264, reason: reason)
            }
            if v.isHDR {
                if case .encode(.h264, _) = plan.video { plan.notes.append("HDR is converted to standard range for this receiver.") }
                else { plan.notes.append("HDR stays HDR.") }
            }
        }
        let audioStreams = info.audioStreams
        let audio = audioIndex.flatMap { index in audioStreams.first { $0.index == index } } ?? audioStreams.first(where: \.isDefault) ?? audioStreams.first
        if let a = audio {
            plan.audioStreamIndex = a.index
            let discDolby = fromDisc && (a.codecName == "ac3" || a.codecName == "eac3")
            // Sound that begins after the picture: a player may start every track at once, so a copy would be early. Converted, the gap is filled with silence.
            let late = info.primaryVideo.flatMap { v in v.startTime.flatMap { video in a.startTime.map { $0 - video > lateSoundTolerance } } } ?? false
            if copyableAudio.contains(a.codecName), !forceEncode, !discDolby, !late { plan.audio = .copy }
            else { plan.audio = .encode(reason: discDolby && !forceEncode ? "Dolby Digital from a disc is converted so every player can read it" : forceEncode && copyableAudio.contains(a.codecName) ? "chosen in the sheet" : late && copyableAudio.contains(a.codecName) ? "it starts later than the picture, so silence is put in front" : "\(a.codecName.uppercased()) is not an HLS sound format") }
            if case .encode = plan.audio, a.channels > 6 { plan.notes.append("Sound with more than six channels is mixed down to 5.1.") }
        }
        if !plan.look.picture.isNeutral { plan.notes.append("Rotate, flip and crop from the Video menu are applied to the picture.") }
        if plan.look.hasAdjustments, let a = plan.look.adjustments { plan.notes.append("The picture sliders (\(a.activeNames)) are applied.") }
        if !plan.burnStreams.isEmpty { plan.notes.append(plan.burnStreams.count == 1 ? "The chosen subtitle is drawn into the picture." : "The chosen and the second subtitle are drawn into the picture.") }
        let unsentSubtitles = info.subtitleStreams.filter { !plan.burnStreams.contains($0.index) }
        if !unsentSubtitles.isEmpty { plan.notes.append(plan.burnStreams.isEmpty ? "Subtitles are not sent." : "The other subtitle tracks are not sent.") }
        if audioStreams.count > 1 { plan.notes.append("Only one sound track goes out.") }
        return plan
    }

    /// What the window adds that the stream does not carry: a subtitle track chosen in the window (a file's own, a loaded file, the second track) is never
    /// drawn into the picture, and the equalizer, Stereo Mode and Normalize Volume shape only what this Mac plays.
    func notes(windowHasSubtitles: Bool, audioStageActive: Bool, hasClosedCaptions: Bool = false, videoCodec: String = "h264") -> [String] {
        var out = notes
        if let note = captionNote(hasClosedCaptions: hasClosedCaptions, videoCodec: videoCodec) { out.append(note) }
        if windowHasSubtitles, burnStreams.isEmpty, !out.contains("Subtitles are not sent.") { out.append("Subtitles are not sent.") }
        if audioStageActive, audio != .none { out.append("The sound goes out as the file has it, without the equalizer or Stereo Mode.") }
        return out
    }

    /// What happens to closed captions inside the picture (CC1 to CC4, 708 services) in the stream: nothing is written beside a stream, so they are
    /// either inside the picture that goes out (copy) or gone (the hardware encoder writes none). Rules are `CaptionCarrying`'s.
    func captionNote(hasClosedCaptions: Bool, videoCodec: String = "h264") -> String? {
        guard hasClosedCaptions else { return nil }
        let path: CaptionCarrying.VideoPath
        switch video {
        case .none: return nil
        case .copy: path = .streamCopy
        case .encode: path = .hardwareEncode
        }
        switch CaptionCarrying.plan(sourceCarriesCaptions: true, videoCodec: videoCodec, outputContainer: "mp4", path: path).outcome {
        case .kept: return "Closed captions stay inside the picture that goes out; whether a TV or phone shows them is up to that device."
        case .lostUseSidecar: return "Closed captions are not sent: the hardware encoder drops them."
        case .nothingToKeep: return nil
        }
    }

    /// A reason this file cannot be streamed at all, in a sentence (nil when it can).
    static func refusal(for info: MediaInfo) -> String? {
        if info.primaryVideo?.hdr.needsDolbyVisionProcessing == true {
            return "This is Dolby Vision profile 5, which has no picture other devices can show, so Reel cannot stream it."
        }
        return nil
    }

    static func canCopyVideo(_ v: StreamInfo) -> (ok: Bool, reason: String?) {
        guard v.codecName == "h264" || v.codecName == "hevc" else { return (false, "\(v.codecDisplayName) is not H.264 or HEVC") }
        let format = v.pixelFormat ?? ""
        if v.codecName == "h264", v.bitDepth > 8 { return (false, "10-bit H.264 does not play on TVs and phones") }
        if format.contains("422") || format.contains("444") { return (false, "4:2:2 and 4:4:4 are not HLS formats") }
        if v.bitDepth > 10 { return (false, "\(v.bitDepth)-bit video") }
        return (true, nil)
    }
}

/// Reasons a stream is refused before anything is opened.
enum StreamEligibility {
    /// What the window is showing, as far as streaming is concerned.
    enum Source: Equatable {
        case file(URL)
        case live
        case none
        case remote
    }

    static func refusal(source: Source, isProtected: Bool = false) -> String? {
        switch source {
        case .none: return "Open a video first."
        case .remote: return "Only a file on this Mac or a live source can be streamed."
        case .live: return nil
        case .file(let url):
            if !url.isFileURL { return "Only a file on this Mac or a live source can be streamed." }
            if isProtected { return "This video is protected, so Reel will not stream it." }
            return nil
        }
    }

    /// Whether the system says the file is copy-protected (FairPlay and the like). Reads only the file's own header.
    static func isProtected(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        do {
            return try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask { try await asset.load(.hasProtectedContent) }
                group.addTask { try await Task.sleep(for: .seconds(5)); return false }
                let first = try await group.next() ?? false
                group.cancelAll()
                return first
            }
        } catch { return false }
    }
}
