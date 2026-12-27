import AppKit
import Foundation

extension PlayerModel {
    /// The owner's rotation, mirror and crop (View ▸ Video) as Convert applies them. Color adjustments travel separately: `convertAdjustments`.
    var convertPicture: ConvertPicture {
        // While a 360° or 3D picture is projected the turn and crop are off in the window (the projection view looks around instead), and the new file
        // is the flat picture the file holds: stored turns and crops must not change it behind the viewer's back.
        ConvertPicture.make(from: projection.isActive ? VideoGeometry() : look.geometry, shownSize: naturalSize, fileTurnsClockwise: fileTurnsClockwise)
    }

    var fileTurnsClockwise: Int { Self.fileTurnsClockwise(of: info) }

    /// The program of a broadcast, or the quality of a list, that the window shows: what Record, Convert and Export Clip keep.
    var shownProgram: ShownProgram? {
        guard let info else { return nil }
        if info.programs.count > 1 { return selectedProgram.map { ShownProgram(program: $0) } }
        let playing = (engine as? HybridEngine)?.currentVideoStreamIndex
        guard let picture = info.videoStreams.first(where: { $0.index == playing }) ?? info.primaryVideo, picture.variantBitrate > 0 else { return nil }
        return ShownProgram(bandwidth: picture.variantBitrate, width: picture.width, height: picture.height)
    }

    /// How far the file's own rotation flag turns the stored picture, in clockwise quarter turns (the flag is counterclockwise degrees).
    static func fileTurnsClockwise(of info: MediaInfo?) -> Int {
        let rotation = info?.primaryVideo?.rotation ?? 0
        let ccw = ((Int((rotation / 90).rounded()) % 4) + 4) % 4
        return (4 - ccw) % 4
    }

    /// The Video Adjustments sliders as the window shows them (nil when none are set or the switch is off): Convert, Export Clip and the other
    /// outputs run the same Metal stage on the same values, so the new file matches the picture on screen.
    var convertAdjustments: PictureAdjustments? { projection.isActive ? nil : look.activePicture }

    /// True when a closed-caption channel is inside this video's picture data (found by the extended engine's caption scan). The Convert sheet
    /// itself reads the file for the exact channels (`ConvertSheetModel.captionChannels`); this is for the sheets that need a yes or no.
    var hasEmbeddedClosedCaptions: Bool { !embeddedCaptionChannels.isEmpty }

    /// The closed-caption channels the extended engine's start-up scan found in this video's picture data (empty when none, or not looked for yet).
    var embeddedCaptionChannels: [CaptionChannel] { (engine as? HybridEngine)?.captions.presence?.channels ?? [] }

    /// The subtitle look Convert draws into the picture: the same choices as Settings ▸ Subtitle Style.
    var convertSubtitleStyle: ConvertSubtitleStyle {
        let p = Preferences.shared
        return ConvertSubtitleStyle(textColor: p.subtitleTextColor, background: p.subtitleBackground, bottomMargin: p.subtitleBottomMargin, scale: p.subtitleScale)
    }

    /// Stream index in the file for a track id the engines use ("s:3" for the extended engine, "a:1" / "l:0" for the system player, which
    /// counts within its group).
    func sourceStreamIndex(forTrackID id: String?, audio: Bool) -> Int? {
        guard let id, let info else { return nil }
        let parts = id.split(separator: ":")
        guard parts.count == 2, let n = Int(parts[1]) else { return nil }
        if parts[0] == "s" { return n }
        // The system player's list of subtitles holds more than the file's streams: a "Forced" variant of each, which it turns on by itself, and captions it makes.
        if !audio, parts[0] == "l" { return embeddedSubtitleStream(forTrackID: id)?.index }
        let streams = audio ? info.audioStreams : info.subtitleStreams
        // It lists the AAC and the AC-3 version of one language (as HandBrake writes them) as one track: the place in the list then says nothing, the
        // language does.
        if audio, audioTracks.count != streams.count, let track = audioTracks.first(where: { $0.id == id }), let language = track.language {
            let same = audioTracks.filter { $0.language == language }, spoken = streams.filter { LanguageCodes.normalize($0.language) == language }
            guard !spoken.isEmpty, let place = same.firstIndex(of: track) else { return nil }
            return spoken[min(place * max(1, spoken.count / same.count), spoken.count - 1)].index
        }
        return n < streams.count ? streams[n].index : nil
    }

    /// In and out for Export Clip: the A–B loop, else the bookmarks around the playhead.
    func clipRange() -> (start: Double?, end: Double?) {
        if abLoop.isActive, let a = abLoop.a, let b = abLoop.b { return (a, b) }
        let marks = bookmarks.map(\.time).sorted()
        if marks.count >= 2 {
            let now = currentTime + 0.001
            if let i = marks.lastIndex(where: { $0 <= now }), i + 1 < marks.count { return (marks[i], marks[i + 1]) }
            if let i = marks.lastIndex(where: { $0 <= now }) { return (marks[i], nil) }
            return (marks[0], marks[1])
        }
        if let only = marks.first { return (only, nil) }
        return (nil, nil)
    }

    func convertContext(mode: ConvertSheetModel.Mode) -> ConvertSheetModel.Context {
        var c = ConvertSheetModel.Context()
        c.program = shownProgram
        c.audioStreamIndex = sourceStreamIndex(forTrackID: selectedAudioTrackID, audio: true)
        c.subtitleStreamIndex = sourceStreamIndex(forTrackID: selectedSubtitleTrackID, audio: false)
        c.loopStart = abLoop.isActive ? abLoop.a : nil
        c.loopEnd = abLoop.isActive ? abLoop.b : nil
        c.picture = convertPicture
        c.adjustments = convertAdjustments
        c.style = convertSubtitleStyle
        if mode == .clip { let r = clipRange(); c.clipStart = r.start; c.clipEnd = r.end }
        if (engine as? HybridEngine)?.hasJoinedTimeline == true { c.joinedLength = duration }
        return c
    }

    /// What the GIF sheet draws into the pictures: the chosen subtitle track and the second one, as streams of the file, and what could not be sent.
    var gifSubtitleHandOver: (streams: [Int], notSent: [String]) {
        var streams: [Int] = [], notSent: [String] = []
        if let main = selectedSubtitleTrackID {
            if let index = sourceStreamIndex(forTrackID: main, audio: false) { streams.append(index) }
            else { notSent.append("the subtitle (it is not a track inside the file)") }
        }
        if let second = second.menuID {
            if let index = embeddedSubtitleStream(forTrackID: second)?.index, !streams.isEmpty || selectedSubtitleTrackID == nil { streams.append(index) }
            else { notSent.append("the second subtitle (it is not a readable track inside the file)") }
        }
        return (streams, notSent)
    }

    /// The plan for Stream to Network: the file's own streams, plus what the window changed (turn, mirror, crop, picture sliders, subtitles drawn in).
    func streamPlan(info: MediaInfo, forceEncode: Bool, fromDisc: Bool, h264Only: Bool = false, receiver: CastReceiverProfile? = nil) -> StreamPlan {
        let subtitles = gifSubtitleHandOver
        return StreamPlan.make(info: info, audioIndex: selectedAudioStream?.index, forceEncode: forceEncode, fromDisc: fromDisc,
                               look: OutputPictureStage.Look(picture: convertPicture, adjustments: convertAdjustments), burnStreams: subtitles.streams,
                               subtitleStyle: convertSubtitleStyle, keyGap: KeyPictureGap.cached(url, info: info), h264Only: h264Only, receiver: receiver)
    }

    /// File ▸ Convert…, Export Clip… and Extract Audio… for the open video.
    func showConvertSheet(_ mode: ConvertSheetModel.Mode) {
        guard let url else { ConvertSheetPresenter.present(mode: mode, source: nil); return }
        guard fromSourceReason == nil else { return }
        // Only a sheet that really opens over this window turns its keys off (one open over another window is brought forward instead).
        if ConvertSheetPresenter.present(mode: mode, source: url, context: convertContext(mode: mode), over: windowController?.window, then: { [weak self] in
            self?.isPresentingSheet = false
        }) {
            isPresentingSheet = true
        }
    }
}
