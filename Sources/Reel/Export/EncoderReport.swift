import Foundation

/// Which chip does the encoding, in one plain line, for the statistics rows "Encoder" (conversions) and "Stream encoder", and for `--convert`,
/// `--export-gif` and `--stream-test`. Reel only ever asks for the Apple VideoToolbox encoders and forbids the CPU fallback (allow_sw off), so a
/// video encode is either on the media engine or it fails with a message; sound and GIF pictures have no hardware encoder and say so.
enum EncoderReport {
    /// "H.264 on the media engine", "ProRes on the media engine", or the CPU encoder with the reason.
    static func video(encoder: String?, plan: StreamPlan? = nil) -> String {
        guard let encoder, !encoder.isEmpty else { return "no video encoder (the picture is copied)" }
        let label: String
        switch encoder {
        case "h264_videotoolbox": label = "H.264"
        case "hevc_videotoolbox": label = "HEVC"
        case "prores_videotoolbox": label = "ProRes"
        case "gif": return "GIF encoder on the CPU (a GIF has no hardware encoder)"
        default: label = encoder
        }
        if encoder.hasSuffix("_videotoolbox") { return "\(label) on the media engine (hardware only, no CPU fallback)" }
        return "\(label) on the CPU (no hardware encoder for it on this Mac)"
    }

    /// The sound: AAC and the other encoders Reel uses run on the CPU (macOS has no sound encoder chip); a copy needs none.
    static func audio(encoder: String?) -> String {
        guard let encoder, !encoder.isEmpty else { return "sound copied" }
        return "sound: \(encoder.uppercased()) on the CPU (no sound encoder chip)"
    }

    /// For a conversion plan: "H.264 on the media engine (hardware only, no CPU fallback) · sound: AAC on the CPU".
    static func forConvert(_ plan: ConvertPlan) -> String {
        var parts: [String] = []
        if let video = plan.videoEncode { parts.append(Self.video(encoder: video.encoder) + (video.deinterlace ? " (deinterlacing runs on the CPU first)" : "")) }
        else if plan.keptTracks.contains(where: { $0.kind == .video }) { parts.append("video copied, nothing is encoded") }
        let audio = plan.keptTracks.compactMap { track -> String? in if case .encodeAudio(let a) = track.action { return a.encoder } else { return nil } }
        if let first = audio.first { parts.append(Self.audio(encoder: first)) }
        else if plan.keptTracks.contains(where: { $0.kind == .audio }) { parts.append("sound copied") }
        return parts.isEmpty ? "nothing is encoded" : parts.joined(separator: " · ")
    }

    /// For a stream: the plan before it starts, the encoder that actually opened once it runs (`opened`).
    static func forStream(plan: StreamPlan?, live: Bool, opened: String) -> String {
        if live { return Self.video(encoder: opened.isEmpty ? "h264_videotoolbox" : opened) + " · sound: AAC on the CPU" }
        guard let plan else { return "starting" }
        var parts: [String] = []
        switch plan.video {
        case .none: break
        case .copy: parts.append("video copied, nothing is encoded")
        case .encode(let codec, _): parts.append(Self.video(encoder: opened.isEmpty ? (codec == .hevc ? "hevc_videotoolbox" : "h264_videotoolbox") : opened))
        }
        switch plan.audio {
        case .none: break
        case .copy: parts.append("sound copied")
        case .encode: parts.append("sound: AAC on the CPU")
        }
        return parts.isEmpty ? "nothing is encoded" : parts.joined(separator: " · ")
    }
}
