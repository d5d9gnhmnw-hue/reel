import Foundation

/// The plain sentences of the Audio statistics rows: what the sound is, and what Reel did with it. Pure text from facts, so every case is tested.
enum AudioInfo {
    /// The facts about the playing audio track.
    struct Facts: Equatable {
        var codec: String            // FFmpeg's name: "ac3", "eac3", "dts", "truehd", "aac", "flac"…
        var displayName: String      // "DTS-HD Master Audio"
        var profile: String?
        var channels: Int
        var layout: String?          // "5.1(side)"
        var sampleRate: Int
        var bitDepth: Int            // 0 when the file does not say
        var decodedBySystem = false  // Dolby Digital / Digital Plus handed to the system's decoder
        var device: AudioOutputDevice?
    }

    /// "48 kHz · 24-bit · 5.1(side) · 6 channels" (parts that are not known are left out).
    static func info(_ f: Facts) -> String {
        var parts: [String] = []
        if f.sampleRate > 0 {
            let khz = Double(f.sampleRate) / 1000
            parts.append(khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz))
        }
        if f.bitDepth > 0 { parts.append("\(f.bitDepth)-bit") }
        if let layout = f.layout, !layout.isEmpty { parts.append(layout) }
        if f.channels > 0 { parts.append("\(f.channels) channel\(f.channels == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    /// What was done with the track on its way out: "decoded to PCM", "sent to the system decoder", and for DTS and TrueHD the plain sentence
    /// that says it is decoded here because this output does not accept it untouched (or because Reel does not send it untouched).
    static func handling(_ f: Facts, downmix: String? = nil) -> String {
        let format = AudioPassThrough.format(forCodec: f.codec)
        var text: String
        switch format {
        case .dts?, .dtsHD?, .trueHD?:
            let name = format == .trueHD ? "Dolby TrueHD" : (f.profile?.uppercased().contains("HD") == true || f.displayName.contains("HD") ? "DTS-HD" : "DTS")
            if let device = f.device, device.encodedFormats.contains(where: { $0 == format || (format == .dts && $0 == .dtsHD) }) {
                text = "\(name) decoded here; Reel does not send \(name) untouched, even to \(device.name)"
            } else {
                text = "\(name) decoded here; this output does not accept \(name) pass-through"
            }
        case .ac3?, .eac3?:
            text = f.decodedBySystem ? "\(format!.title) handed to the system, which decodes it or sends it on as the output allows" : "\(format!.title) decoded to PCM here"
        case nil:
            text = "decoded to PCM here"
        }
        if let downmix { text += " · \(downmix)" }
        return text
    }
}
