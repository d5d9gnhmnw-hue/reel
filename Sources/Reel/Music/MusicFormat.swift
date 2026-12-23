import Foundation

/// The one-line description of how a music file is stored, for the Now Playing view and the statistics panel:
/// "FLAC · 24-bit · 96 kHz · 2 ch" for lossless, "MP3 · 192 kbps · 44.1 kHz · 2 ch" for lossy.
enum MusicFormat {
    static func line(for info: MediaInfo) -> String? {
        guard let stream = info.audioStreams.first(where: \.isDefault) ?? info.audioStreams.first else { return nil }
        var parts = [codecLabel(stream, container: info.container)]
        if let depth = depthLabel(stream) {
            parts.append(depth)
        } else if let rate = bitRate(stream, info: info) {
            parts.append("\(rate / 1000) kbps")
        }
        if let rate = rateLabel(stream) { parts.append(rate) }
        if stream.channels > 0 { parts.append(channelLabel(stream.channels)) }
        return parts.joined(separator: " · ")
    }

    static func codecLabel(_ stream: StreamInfo, container: String) -> String {
        let containers = Set(container.split(separator: ",").map(String.init))
        if stream.codecName.hasPrefix("pcm_") {
            if containers.contains("wav") || containers.contains("w64") { return "WAV" }
            if containers.contains("aiff") { return "AIFF" }
            if containers.contains("caf") { return "CAF" }
            return "PCM"
        }
        switch stream.codecName {
        case "ape": return "Monkey's Audio"
        case "wavpack": return "WavPack"
        case "tta": return "TTA"
        case "mpc7", "mpc8": return "Musepack"
        case "amr_nb": return "AMR-NB"
        case "amr_wb": return "AMR-WB"
        case "wmav1", "wmav2", "wmapro", "wmalossless": return stream.codecName == "wmalossless" ? "WMA Lossless" : "WMA"
        case "adpcm_ima_wav", "adpcm_ms": return "ADPCM"
        case "alac": return "ALAC"
        case "mlp": return "MLP"
        case "aac_latm": return "AAC"
        case let name where name.hasPrefix("dsd"): return "DSD"
        default: return stream.codecDisplayName
        }
    }

    /// "24-bit" / "32-bit float" for sources that store samples at a fixed depth (nil for lossy codecs).
    static func depthLabel(_ stream: StreamInfo) -> String? {
        let name = stream.codecName
        if name.hasPrefix("dsd") { return dsdName(stream.sampleRate) }
        guard stream.bitsPerSample > 0 else { return nil }
        let float = name.hasPrefix("pcm_f")
        return "\(stream.bitsPerSample)-bit" + (float ? " float" : "")
    }

    /// DSD is decoded at 1/8 of its bit rate: 352,800 Hz is DSD64 (2.8224 MHz).
    static func dsdName(_ decodedRate: Int) -> String {
        let multiple = Double(decodedRate * 8) / 44_100
        switch Int(multiple.rounded()) {
        case 64: return "DSD64"
        case 128: return "DSD128"
        case 256: return "DSD256"
        case 512: return "DSD512"
        default: return "DSD"
        }
    }

    static func bitRate(_ stream: StreamInfo, info: MediaInfo) -> Int? {
        let value = stream.bitRate > 0 ? stream.bitRate : info.bitRate
        return value > 0 ? Int((Double(value) / 1000).rounded()) * 1000 : nil
    }

    /// 44100 → "44.1 kHz", 96000 → "96 kHz".
    static func rateLabel(_ stream: StreamInfo) -> String? {
        guard stream.sampleRate > 0 else { return nil }
        let rate = stream.codecName.hasPrefix("dsd") ? stream.sampleRate * 8 : stream.sampleRate
        if rate >= 1_000_000 { return String(format: "%.1f MHz", Double(rate) / 1_000_000) }
        let khz = Double(rate) / 1000
        return (khz == khz.rounded() ? String(format: "%.0f", khz) : String(format: "%.1f", khz)) + " kHz"
    }

    static func channelLabel(_ channels: Int) -> String {
        switch channels {
        case 6: "5.1 ch"
        case 8: "7.1 ch"
        default: "\(channels) ch"
        }
    }
}

/// How often the engines report the time for a file with no picture: ten times a second is smooth for a progress bar and a lyric line,
/// and a third of the wakeups of the 30 a second a picture needs (measured with `--music-energy`).
enum MusicClock {
    static let audioOnlyRate: Int32 = 10
}
