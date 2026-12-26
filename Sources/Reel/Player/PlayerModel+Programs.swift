import Foundation

/// Video ▸ Program and Video ▸ Video Track: the streams of a file that are alternatives to each other. Both are the extended engine's;
/// the native engine plays what AVFoundation picks, so the menus say so there. Each choice is remembered for the file.
extension PlayerModel {
    var programs: [ProgramInfo] { info?.programs ?? [] }
    var selectedProgram: Int? { (engine as? ProgramSelecting)?.selectedProgram ?? info?.selectedProgram }
    var hasSeveralPrograms: Bool { programs.count > 1 }

    /// Why Video ▸ Program cannot switch right now, nil when it can.
    var programUnavailableReason: String? {
        if !hasMedia { return MenuReasons.noVideo }
        if engine is ProgramSelecting { return nil }
        return "Switching programs needs the extended engine (Settings ▸ Video)"
    }

    func selectProgram(_ number: Int) {
        guard let engine = engine as? ProgramSelecting, engine.selectedProgram != number else { return }
        guard engine.selectProgram(number) else { return }
        streamsDidChange(resetChoices: true)
        if let name = programs.first(where: { $0.number == number })?.title { flash(symbol: "tv", text: name, duration: 2) }
        if preferences.rememberTracks, let url {
            preferences.updateRememberedTracks(for: url) { $0.program = number; $0.videoTrack = nil }
            rememberedForFile = preferences.rememberedTracks(for: url)
        }
    }

    /// Statistics rows for the stream choices: the program in use, the video track in use among several, and why a subtitle track was chosen.
    var streamChoiceStatisticsRows: [PlaybackStatistics.Row] {
        var rows: [PlaybackStatistics.Row] = []
        if hasSeveralPrograms, let n = selectedProgram, let index = programs.firstIndex(where: { $0.number == n }) {
            rows.append(.init(label: "Program", value: "\(programs[index].title) (\(index + 1) of \(programs.count))"))
        }
        if hasSeveralVideoTracks, let id = selectedVideoTrackID, let track = videoTracks.first(where: { $0.id == id }) {
            rows.append(.init(label: "Video track", value: "\(track.title) (of \(videoTracks.count))"))
        }
        if let why = subtitleWhyLine { rows.append(.init(label: "Subtitle choice", value: why)) }
        let end = EndOfPlaylistAction.shared
        if end.action != .nothing {
            rows.append(.init(label: "At end of playlist", value: end.secondsLeft.map { "\(end.action.title) in \(SleepTimer.clockText($0) ?? "")" } ?? end.action.title))
        }
        return rows
    }

    // MARK: Video tracks

    var videoTracks: [TrackOption] { (engine as? VideoTrackSelecting)?.videoTracks ?? [] }
    var selectedVideoTrackID: String? { (engine as? VideoTrackSelecting)?.selectedVideoTrackID }
    var hasSeveralVideoTracks: Bool { (info?.videoStreams.count ?? 0) > 1 }

    var videoTrackUnavailableReason: String? {
        if !hasMedia { return MenuReasons.noVideo }
        if engine is VideoTrackSelecting { return nil }
        return "Choosing a video track needs the extended engine (Settings ▸ Video)"
    }

    func selectVideoTrack(_ id: String) {
        guard let engine = engine as? VideoTrackSelecting, engine.selectedVideoTrackID != id, engine.selectVideoTrack(id) else { return }
        streamsDidChange(resetChoices: false)
        if let title = engine.videoTracks.first(where: { $0.id == id })?.title { flash(symbol: "film", text: title, duration: 2) }
        if preferences.rememberTracks, let url, let track = engine.videoTracks.first(where: { $0.id == id }) {
            preferences.updateRememberedTracks(for: url) { $0.videoTrack = TrackChoice(kind: .track, id: id, language: nil, title: track.title) }
            rememberedForFile = preferences.rememberedTracks(for: url)
        }
    }

    /// Before an engine loads: this file's remembered program and video track (a program that is not in the file any more is ignored), and the
    /// picture quality chosen before a reconnect.
    func applyRememberedStreams(to engine: PlaybackEngine) {
        if let choice = videoVariantChoice {
            if videoVariants.contains(where: { $0.index == choice }) { (engine as? HybridEngine)?.selectVideoVariant(choice) } else { videoVariantChoice = nil }
        }
        guard let remembered = rememberedForFile else { return }
        if let number = remembered.program, let engine = engine as? ProgramSelecting, engine.programs.contains(where: { $0.number == number }) {
            engine.selectProgram(number)
        }
        if let choice = remembered.videoTrack, let engine = engine as? VideoTrackSelecting, let id = RememberedVideoTrack.match(choice, in: engine.videoTracks) {
            engine.selectVideoTrack(id)
        }
    }
}

enum RememberedVideoTrack {
    /// The track a remembered choice meant: the same id with the same title, else the same title anywhere, else nothing.
    static func match(_ choice: TrackChoice, in tracks: [TrackOption]) -> String? {
        guard choice.kind == .track else { return nil }
        if let id = choice.id, let t = tracks.first(where: { $0.id == id && (choice.title == nil || $0.title == choice.title) }) { return t.id }
        if let title = choice.title, let t = tracks.first(where: { $0.title == title }) { return t.id }
        return nil
    }
}
