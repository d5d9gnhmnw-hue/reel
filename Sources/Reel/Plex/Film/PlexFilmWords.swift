import Foundation

/// What a film's page and the look say, as plain text: no views, so that every sentence can be checked.
enum PlexFilmWords {
    private static let english = Locale(identifier: "en_US")

    /// The player's own rule (PlayerModel+SourceItem): a place of five seconds or less, or in the last ten, starts at the beginning.
    static func resumes(place: Double, of length: Double) -> Bool { place > 5 && (length <= 0 || place < length - 10) }

    static func length(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0, seconds < 1_000_000 else { return "" }
        let minutes = max(1, Int((seconds / 60).rounded()))
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func timeLeft(place: Double, of duration: Double) -> String {
        guard resumes(place: place, of: duration), duration > 0 else { return "" }
        return "\(length(duration - place)) left"
    }

    static func facts(_ title: PlexTitle, _ details: PlexDetails?) -> String {
        var parts: [String] = []
        if title.year > 0 { parts.append(String(title.year)) }
        let long = length(Double(title.duration))
        if !long.isEmpty { parts.append(long) }
        if let rating = details?.contentRating, !rating.isEmpty { parts.append(rating) }
        if let genre = details?.genres.first { parts.append(genre) }
        return parts.joined(separator: " · ")
    }

    static func resolution(width: Int, height: Int) -> String {
        if width >= 3200 || height >= 1800 { return "4K" }
        if width >= 1800 || height >= 1000 { return "1080p" }
        if width >= 1200 || height >= 700 { return "720p" }
        return height > 0 ? "\(height)p" : ""
    }

    static func range(_ range: HDRFormat) -> String {
        switch range {
        case .sdr: ""
        case .hdr10: "HDR10"
        case .hlg: "HLG"
        case .dolbyVision: "Dolby Vision"
        }
    }

    static func videoName(_ codec: String) -> String {
        switch codec.lowercased() {
        case "hevc", "h265": "HEVC"
        case "h264", "avc": "H.264"
        case "av1": "AV1"
        case "vc1": "VC-1"
        case "mpeg2video": "MPEG-2"
        case "mpeg4": "MPEG-4"
        default: codec.uppercased()
        }
    }

    static func audioName(_ codec: String, channels: Int) -> String {
        let name = switch codec.lowercased() {
        case "truehd": "TrueHD"
        case "eac3": "Dolby Digital Plus"
        case "ac3": "Dolby Digital"
        case "dca", "dts": "DTS"
        case "aac": "AAC"
        case "flac": "FLAC"
        case "opus": "Opus"
        default: codec.uppercased()
        }
        let speakers = switch channels {
        case 8: "7.1"
        case 7: "6.1"
        case 6: "5.1"
        case 2: "Stereo"
        case 1: "Mono"
        default: ""
        }
        return [name, speakers].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func rate(_ kilobits: Int) -> String {
        guard kilobits > 0 else { return "" }
        return kilobits >= 1_000 ? "\((Double(kilobits) / 1_000).rounded().formatted(.number.locale(english).grouping(.never))) Mbps" : "\(kilobits) kbps"
    }

    /// "4K · HEVC · Dolby Vision"
    static func quality(_ version: PlexVersion) -> String {
        [resolution(width: version.width, height: version.height), videoName(version.videoCodec), range(version.range)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "62 Mbps · TrueHD 7.1"
    static func rates(_ version: PlexVersion) -> String {
        [rate(version.bitrate), audioName(version.audioCodec, channels: version.audioChannels)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// One line of the menu of versions: the quality; the data rate only where two have the same, and their place where that is the same too.
    /// (The line under the menu says the data rate of the chosen one.)
    static func choice(_ version: PlexVersion, among versions: [PlexVersion]) -> String {
        func full(_ one: PlexVersion) -> String { [quality(one), rate(one.bitrate)].filter { !$0.isEmpty }.joined(separator: " · ") }
        func isAlone(_ words: (PlexVersion) -> String) -> Bool { !versions.contains { $0.id != version.id && words($0) == words(version) } }
        if isAlone(quality) { return quality(version) }
        if isAlone(full) { return full(version) }
        return "\(full(version)) (\(versions.firstIndex { $0.id == version.id }.map { $0 + 1 } ?? 1))"
    }

    static func language(_ code: String) -> String? { english.localizedString(forLanguageCode: code) }

    static func subtitles(_ version: PlexVersion) -> String {
        var names: [String] = []
        var unnamed = false
        for stream in version.streams where stream.kind == .subtitle {
            guard let name = stream.language.flatMap(language) else { unnamed = true; continue }
            if !names.contains(name) { names.append(name) }
        }
        if names.isEmpty { return unnamed ? "Subtitles: yes" : "No subtitles" }
        let more = names.count > 3 ? " and \(names.count - 3) more" : ""
        return "Subtitles: " + names.prefix(3).joined(separator: ", ") + more
    }

    /// What this Mac will do with the file: the promise the statistics panel proves.
    static func promise(_ version: PlexVersion, mac: MediaEngineFacts) -> String {
        PlexVersionChoice.decodedInHardware(version, mac: mac) ? "Plays the original file. This Mac's media engine decodes it." : "Plays the original file. This Mac decodes it in software."
    }

    static func parts(_ version: PlexVersion) -> String { version.parts.count > 1 ? "In \(version.parts.count) parts" : "" }

    static func position(_ number: Int, of count: Int) -> String {
        "\(number.formatted(.number.locale(english))) of \(count.formatted(.number.locale(english)))"
    }

    /// "Northline · S2 E5 · The Long Way" for an episode, else the title.
    static func playTitle(_ title: PlexTitle, _ details: PlexDetails?) -> String {
        guard let episode = details?.episode else { return title.title }
        return "\(episode.showTitle) · S\(episode.season) E\(episode.number) · \(title.title)"
    }

    static let gone = "This film is no longer on the server."
    static let noFile = "The server has no file for this film."
    static let waiting = "The rest appears when your server answers."
    static let noSummary = "The server has no summary for this film."
}
