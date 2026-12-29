import Foundation

/// An engine that can play one of several programs of a transport stream (Video ▸ Program). Only the extended engine reads them.
@MainActor
protocol ProgramSelecting: AnyObject {
    var programs: [ProgramInfo] { get }
    var selectedProgram: Int? { get }
    /// Switches to the program with this number: its picture, its default sound and its subtitles. False when there is no such program.
    @discardableResult func selectProgram(_ number: Int) -> Bool
}

/// An engine that can show one of several video streams of a file (Video ▸ Video Track).
@MainActor
protocol VideoTrackSelecting: AnyObject {
    var videoTracks: [TrackOption] { get }
    var selectedVideoTrackID: String? { get }
    @discardableResult func selectVideoTrack(_ id: String) -> Bool
}

extension HybridEngine: ProgramSelecting, VideoTrackSelecting {
    var programs: [ProgramInfo] { (allProgramsInfo ?? info)?.programs ?? [] }
    var selectedProgram: Int? { info?.selectedProgram }

    @discardableResult
    func selectProgram(_ number: Int) -> Bool {
        guard let full = allProgramsInfo, full.programs.contains(where: { $0.number == number }), !isShutDown else { return false }
        guard number != info?.selectedProgram else { return true }
        let narrowed = full.restricted(toProgram: number)
        info = narrowed
        videoStreamIndex = narrowed.primaryVideo?.index
        audioStreamIndex = (narrowed.audibleStreams.first(where: \.isDefault) ?? narrowed.audibleStreams.first)?.index
        subtitleStreamIndex = narrowed.subtitleStreams.first(where: { $0.isDefault || $0.isForced })?.index
        stopListedSubtitles()
        // Before the first load there is no run to restart: the decoders are made from these indexes when it starts.
        if loaded { restartWithCurrentSelection(removingCues: true) } else { delegate?.engineTracksDidChange(self) }
        return true
    }

    var videoTracks: [TrackOption] {
        guard let info, info.videoStreams.count > 1 else { return [] }
        return info.videoStreams.enumerated().map { n, s in TrackOption(id: "s:\(s.index)", title: s.videoTrackTitle(ordinal: n + 1)) }
    }

    var selectedVideoTrackID: String? { videoStreamIndex.map { "s:\($0)" } }

    @discardableResult
    func selectVideoTrack(_ id: String) -> Bool {
        guard var current = info, let index = Int(id.dropFirst(2)), id.hasPrefix("s:"), current.videoStreams.contains(where: { $0.index == index }), !isShutDown else { return false }
        guard index != videoStreamIndex else { return true }
        current.chosenVideoIndex = index
        info = current
        if var full = allProgramsInfo { full.chosenVideoIndex = index; allProgramsInfo = full }
        videoStreamIndex = index
        if loaded { restartWithCurrentSelection() } else { delegate?.engineTracksDidChange(self) }
        return true
    }
}

extension StreamInfo {
    /// "Track 2 · H.264 · 1280×720 · 25 fps", with the file's own name for it first when it has one.
    func videoTrackTitle(ordinal: Int) -> String {
        var parts: [String] = []
        if let title, !title.isEmpty { parts.append(title) } else { parts.append("Track \(ordinal)") }
        parts.append(codecDisplayName)
        if width > 0 { parts.append("\(width)×\(height)") }
        if frameRate > 0 { parts.append(String(format: "%.0f fps", frameRate.rounded())) }
        return parts.joined(separator: " · ")
    }
}
