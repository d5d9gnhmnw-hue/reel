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
    static let nativeVideoCodecs: Set<String> = ["h264", "hevc", "prores", "mjpeg", "mpeg4", "h263", "dvvideo", "rawvideo", "png", "apng", "gif", "qtrle", "svq3", "cinepak", "jpeg2000"]

    /// Audio codecs CoreAudio decodes.
    static let nativeAudioCodecs: Set<String> = ["aac", "aac_latm", "mp3", "mp2", "mp1", "ac3", "eac3", "alac", "flac", "amr_nb", "amr_wb", "ilbc", "qdm2", "qdmc", "adpcm_ima_qt", "gsm", "gsm_ms", "adpcm_ms"]

    /// `needsPicturePipeline`: the video has picture adjustments or filters on (Video menu), which only the extended engine's GPU stage applies.
    static func choose(for info: MediaInfo, mode: Mode = .automatic, needsPicturePipeline: Bool = false) -> EngineKind {
        switch mode {
        case .native: return .native
        case .extended: return .extended
        case .automatic: break
        }
        return decideAutomatically(info) && !needsPicturePipeline ? .native : .extended
    }

    static func decideAutomatically(_ info: MediaInfo) -> Bool {
        // libavformat reports "mov,mp4,m4a,3gp,3g2,mj2" for the QuickTime family.
        let containers = Set(info.container.split(separator: ",").map { String($0).lowercased() })
        guard !containers.isDisjoint(with: nativeContainers) else { return false }
        // Several pictures to choose between (Video ▸ Video Track) is the extended engine's.
        guard info.videoStreams.count <= 1 else { return false }
        for video in info.videoStreams {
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
        }
        return true
    }
}
