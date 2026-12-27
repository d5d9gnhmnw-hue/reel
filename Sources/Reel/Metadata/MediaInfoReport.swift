import AppKit
import Foundation

/// The facts Media Info adds in lane Y: a stream's bit rate even when the container does not state it, the HDR metadata and Dolby Vision
/// level in full, a line that compares the file with how it is played, and a JSON form of the whole report.
enum MediaInfoReport {
    /// The bit rate of a stream: the container's own number, else the statistics tag some muxers write (BPS), else nil.
    /// The second element says where it came from ("stated" or "from the BPS tag").
    static func bitRate(of stream: StreamInfo, details: MediaDetails?) -> (value: Int64, source: String)? {
        if stream.bitRate > 0 { return (stream.bitRate, "stated") }
        guard let tags = details?.track(stream.index)?.tags else { return nil }
        for row in tags where row.label.uppercased() == "BPS" || row.label.uppercased().hasPrefix("BPS-") {
            if let value = Int64(row.value.trimmingCharacters(in: .whitespaces)), value > 0 { return (value, "from the BPS tag") }
        }
        return nil
    }

    static func bitRateText(of stream: StreamInfo, details: MediaDetails?) -> String? {
        guard let rate = bitRate(of: stream, details: details) else { return nil }
        return rate.source == "stated" ? TimeFormatting.bitRate(rate.value) : "\(TimeFormatting.bitRate(rate.value)) (\(rate.source))"
    }

    /// Mastering display, content light level and Dolby Vision, one row each; empty for a picture with none of them.
    static func hdrRows(_ hdr: HDRMetadata) -> [(String, String)] {
        var rows: [(String, String)] = []
        if let max = hdr.maxLuminance {
            var text = "up to \(HDRMetadata.nits(max))"
            if let min = hdr.minLuminance { text += ", down to \(HDRMetadata.nits(min))" }
            rows.append(("Mastering display", text))
        }
        if hdr.maxCLL != nil || hdr.maxFALL != nil {
            rows.append(("Content light", [hdr.maxCLL.map { "MaxCLL \($0) nits" }, hdr.maxFALL.map { "MaxFALL \($0) nits" }].compactMap { $0 }.joined(separator: " · ")))
        }
        if let profile = hdr.dolbyVisionProfile {
            var text = "Profile \(profile)"
            if let level = hdr.dolbyVisionLevel { text += ", level \(level)" }
            rows.append(("Dolby Vision", text))
            if let compat = hdr.dolbyVisionCompatibility {
                let meaning = [0: "no base layer compatibility", 1: "HDR10 base layer", 2: "SDR base layer", 4: "HLG base layer"][compat]
                rows.append(("Dolby Vision base", meaning ?? "compatibility id \(compat)"))
            }
        }
        return rows
    }

    /// File against playback for the picture: what the file asks for and what plays it. Never claims how it looks; only the decode path.
    static func compareLine(video stream: StreamInfo, engine: String?, decoding: String?, hardware: Bool?) -> String? {
        guard let engine, !engine.isEmpty else { return nil }
        let file = "\(stream.codecDisplayName) \(stream.width)×\(stream.height)" + (stream.bitDepth > 8 ? ", \(stream.bitDepth)-bit" : "")
        var path = hardware == true ? "VideoToolbox (hardware)" : (hardware == false ? "software" : (decoding ?? "decoder not reported yet"))
        if let decoding, !decoding.isEmpty, hardware != nil { path += ", \(decoding)" }
        return "\(file) is played by the \(engine) engine through \(path)."
    }

    /// The rows lane Y adds to a video stream, after the ones that were already there.
    static func videoRows(_ stream: StreamInfo, details: MediaDetails?, engine: String?, decoding: String?, hardware: Bool?) -> [(String, String)] {
        var rows = hdrRows(stream.hdr)
        if let compare = compareLine(video: stream, engine: engine, decoding: decoding, hardware: hardware) { rows.append(("Compare with playback", compare)) }
        return rows
    }

    /// What the container says about 360° projection and 3D layout (container only, nothing decoded), in the Projection menu's words.
    /// Empty for a flat 2D picture. Includes spatial video (two views) and frame-packed 3D.
    static func projectionRows(url: URL, width: Int, height: Int) -> [(String, String)] {
        projectionRows(ProjectionDetector.detect(url: url, width: width, height: height))
    }

    static func projectionRows(_ detection: ProjectionDetection) -> [(String, String)] {
        guard detection.found else { return [] }
        let setup = detection.setup
        var rows: [(String, String)] = []
        if setup.kind != .flat { rows.append(("Projection", setup.kind.title)) }
        if setup.layout != .mono {
            rows.append(("3D layout", setup.layout.title + (setup.swapEyes ? " (right eye first)" : "")))
            if setup.layout == .multiView { rows.append(("Spatial video", "two views (MV-HEVC); the left view plays as an ordinary picture")) }
        }
        if let source = detection.source { rows.append(("Detected from", source)) }
        return rows
    }

    /// The kind of caption data behind a Subtitles-menu title such as "Closed Captions (Service 2, Spanish)".
    static func captionFormat(title: String) -> String {
        if title.hasPrefix("Caption Text") { return "CEA-608 caption text (text channel)" }
        if title.contains("Service") { return "CEA-708 closed captions" }
        return "CEA-608 closed captions"
    }

    // MARK: JSON

    /// The report as JSON: file, playback, tags, and every stream with its facts. File names appear only as the file's own name.
    static func json(info: MediaInfo, details: MediaDetails?, engine: String?, decoding: String?, hardware: Bool?, speed: String?) throws -> Data {
        var root: [String: Any] = [:]
        var file: [String: Any] = [
            "name": info.url.isFileURL || info.url.isSourceItem ? info.url.shownName : LogRedaction.redactAddressSecrets(info.url.absoluteString),
            "container": info.container,
            "durationSeconds": info.duration,
            "bitRate": info.bitRate,
        ]
        if info.url.isFileURL, let size = (try? info.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { file["sizeBytes"] = size }
        root["file"] = file
        var playback: [String: Any] = [:]
        if let engine { playback["engine"] = engine }
        if let decoding, !decoding.isEmpty { playback["decoding"] = decoding }
        if let hardware { playback["hardwareDecoding"] = hardware }
        if let speed { playback["speed"] = speed }
        root["playback"] = playback
        if let details {
            root["tags"] = Dictionary(details.containerTags.map { ($0.label, $0.value) }, uniquingKeysWith: { first, _ in first })
            if let cover = details.coverDescription { root["coverArt"] = cover }
        }
        root["streams"] = info.streams.filter { $0.kind != .attachment && !$0.isAttachedPicture }.map { stream -> [String: Any] in
            var entry: [String: Any] = ["index": stream.index, "kind": stream.kind.rawValue, "codec": stream.codecName]
            if let profile = stream.profile { entry["profile"] = profile }
            if let language = stream.language { entry["language"] = language }
            if let title = stream.title { entry["title"] = title }
            if let rate = bitRate(of: stream, details: details) { entry["bitRate"] = rate.value; entry["bitRateSource"] = rate.source }
            switch stream.kind {
            case .video:
                entry["width"] = stream.width; entry["height"] = stream.height; entry["frameRate"] = stream.frameRate; entry["bitDepth"] = stream.bitDepth
                if let pf = stream.pixelFormat { entry["pixelFormat"] = pf }
                var hdr: [String: Any] = ["format": stream.hdr.formatLabel]
                if let v = stream.hdr.maxLuminance { hdr["masteringMaxNits"] = v }
                if let v = stream.hdr.minLuminance { hdr["masteringMinNits"] = v }
                if let v = stream.hdr.maxCLL { hdr["maxCLL"] = v }
                if let v = stream.hdr.maxFALL { hdr["maxFALL"] = v }
                if let v = stream.hdr.dolbyVisionProfile { hdr["dolbyVisionProfile"] = v }
                if let v = stream.hdr.dolbyVisionLevel { hdr["dolbyVisionLevel"] = v }
                if let v = stream.hdr.dolbyVisionCompatibility { hdr["dolbyVisionCompatibility"] = v }
                if let v = stream.hdr.transfer { hdr["transfer"] = v }
                if let v = stream.hdr.primaries { hdr["primaries"] = v }
                entry["hdr"] = hdr
                if let line = compareLine(video: stream, engine: engine, decoding: decoding, hardware: hardware) { entry["comparedWithPlayback"] = line }
            case .audio:
                entry["channels"] = stream.channels; entry["sampleRate"] = stream.sampleRate
                if let layout = stream.channelLayout { entry["channelLayout"] = layout }
            default: break
            }
            return entry
        }
        if let details {
            if !details.captionTitles.isEmpty {
                root["captions"] = details.captionTitles.map { ["title": $0, "format": captionFormat(title: $0)] }
            }
            if !details.projectionRows.isEmpty {
                root["projection"] = Dictionary(details.projectionRows.map { ($0.label, $0.value) }, uniquingKeysWith: { first, _ in first })
            }
        }
        // A broadcast capture with several programs and a file with several pictures: which one is playing (the window and Copy All say the same).
        if info.programs.count > 1 {
            root["programs"] = info.programs.map { program -> [String: Any] in
                var entry: [String: Any] = ["number": program.number, "title": program.title, "streams": program.streamIndexes, "playing": program.number == info.selectedProgram]
                if let provider = program.provider, !provider.isEmpty { entry["provider"] = provider }
                return entry
            }
        }
        if let chosen = info.chosenVideoIndex, info.videoStreams.count > 1 { playback["videoTrack"] = chosen; root["playback"] = playback }
        root["chapters"] = info.chapters.enumerated().map { index, chapter in ["start": chapter.start, "title": chapter.displayTitle(index: index)] as [String: Any] }
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}
