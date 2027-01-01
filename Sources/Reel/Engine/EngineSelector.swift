import Foundation
import VideoToolbox

/// Decides which engine plays a file. The native path wins whenever Apple's
/// stack is known to handle every stream; anything else goes through FFmpeg.
enum EngineSelector {
    enum Mode: String, CaseIterable, Identifiable {
        case automatic, native, extended
        var id: String { rawValue }
        var label: String {
            switch self {
            case .automatic: "Automatic"
            case .native: "Always native (AVFoundation)"
            case .extended: "Always extended (FFmpeg)"
            }
        }
    }

    /// Containers AVFoundation opens directly.
    static let nativeContainers: Set<String> = ["mov", "mp4", "m4a", "3gp", "mp3", "wav", "aiff", "aac", "caf", "flac", "ac3", "eac3"]

    /// Video codecs the system decodes inside those containers.
    static let nativeVideoCodecs: Set<String> = ["h264", "hevc", "prores", "mjpeg", "mpeg4", "h263", "dvvideo", "rawvideo"]

    /// HEVC and H.264 whose parameter sets may also lie between the pictures, and the Dolby Vision forms of both. AVFoundation opens such a file, plays its
    /// sound and shows no picture; ffmpeg writes "hev1" unless it is told otherwise, so many films have it.
    static let tagsShownBlack: Set<String> = ["hev1", "dvhe", "avc3", "dvav"]

    /// Audio codecs CoreAudio decodes. (Apple Positional Audio, the second sound track of iPhone videos, only CoreAudio does.)
    static let nativeAudioCodecs: Set<String> = ["aac", "aac_latm", "mp3", "mp2", "mp1", "ac3", "eac3", "alac", "flac", "amr_nb", "amr_wb", "ilbc", "adpcm_ima_qt", "gsm_ms", "adpcm_ms", "apple_apac"]

    /// `needsPicturePipeline`: the video has picture adjustments or filters on (Video menu), which only the extended engine's GPU stage applies.
    static func choose(for info: MediaInfo, mode: Mode = .automatic, needsPicturePipeline: Bool = false) -> EngineKind {
        switch mode {
        case .native: return .native
        case .extended: return .extended
        case .automatic: break
        }
        return decideAutomatically(info) && !needsPicturePipeline ? .native : .extended
    }

    /// The marking alone does not say it: cameras and television also write whole pictures as fields, and those are sharpest as they are.
    /// Takes a moment, and only in a file the system's player would get and that is marked. Not on the main thread.
    static func lookingForTeeth(_ info: MediaInfo, interrupt: IOInterruptToken? = nil) -> MediaInfo {
        guard info.url.isFileURL, let video = info.primaryVideo, let order = video.fieldOrderHint, order != "progressive", decideAutomatically(info),
              let at = info.streams.firstIndex(where: { $0.index == video.index }) else { return info }
        var info = info
        info.streams[at].fieldsLieApart = InterlaceDetector.fieldsLieApart(url: info.url, streamIndex: video.index, interrupt: interrupt)
        return info
    }

    static func decideAutomatically(_ info: MediaInfo) -> Bool {
        // libavformat reports "mov,mp4,m4a,3gp,3g2,mj2" for the QuickTime family.
        let containers = Set(info.container.split(separator: ",").map { String($0).lowercased() })
        guard !containers.isDisjoint(with: nativeContainers) else { return false }
        // Several pictures to choose between (Video ▸ Video Track) is the extended engine's.
        guard info.videoStreams.count <= 1 else { return false }
        for video in info.videoStreams {
            if let tag = video.codecTag, tagsShownBlack.contains(tag) { return false }
            // The system's player shows both fields of an interlaced picture at once, with teeth at every moving edge.
            if video.fieldsLieApart { return false }
            switch video.codecName {
            case "av1":
                // Only Macs with an AV1 decoder block play it natively; FFmpeg has dav1d for the rest.
                guard VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) else { return false }
            case "vp9":
                // AVFoundation plays VP9 only in WebM contexts it manages itself; keep control.
                return false
            case let name where !nativeVideoCodecs.contains(name):
                return false
            default:
                break
            }
        }
        for audio in info.audioStreams {
            if audio.codecName.hasPrefix("pcm_") { continue }
            if !nativeAudioCodecs.contains(audio.codecName) { return false }
            // MPEG sound the way an MP4 holds it: AVFoundation leaves the track out, and the film has no sound. (QuickTime files call it ".mp3", which plays.)
            if ["mp3", "mp2", "mp1"].contains(audio.codecName), audio.codecTag == "mp4a" { return false }
        }
        // VobSub: AVFoundation lists neither that track nor the text tracks beside it.
        if info.subtitleStreams.contains(where: { $0.isBitmapSubtitle && $0.subtitleUnavailableReason == nil }) { return false }
        return true
    }
}
