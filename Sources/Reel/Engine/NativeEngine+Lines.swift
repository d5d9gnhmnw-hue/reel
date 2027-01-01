import AVFoundation
import Foundation

/// The text track inside an MP4, drawn by Reel instead of the system player. The system player has its own small letters at the lower edge of the picture,
/// where the control bar covers them, and neither the size, the color, the place nor the delay of Settings reaches them. The lines are read from the file
/// (as they are for a second track); until they are there, and wherever Reel cannot draw (the small window of Picture in Picture, an Apple TV), the system's
/// stay.
@MainActor
final class NativeLines {
    /// The option that was chosen when the lines were asked for.
    fileprivate var id: String?
    fileprivate var track: SubtitleTrack?
    /// While the lines are being read.
    fileprivate var interrupt: IOInterruptToken?
    /// The same, once that has taken so long that the system shows its lines meanwhile.
    fileprivate var lateRead: IOInterruptToken?
    /// On the item while Reel draws: it switches the system's drawing off.
    fileprivate var output: AVPlayerItemLegibleOutput?
    fileprivate var isInSmallWindow = false

    var drawn: SubtitleTrack? { output == nil ? nil : track }

    fileprivate func forget() {
        interrupt?.cancel(); interrupt = nil
        lateRead?.cancel(); lateRead = nil
        id = nil; track = nil
    }
}

extension NativeEngine {
    /// The small window shows the player's own layer and nothing of Reel's.
    func pictureInPictureChanged(_ isUp: Bool) {
        lines.isInSmallWindow = isUp
        refreshLines()
    }

    /// The system player draws no line while this output is on the item.
    func silenceSystemLines() {
        guard let item, lines.output == nil else { return }
        let output = AVPlayerItemLegibleOutput()
        output.suppressesPlayerRendering = true
        item.add(output)
        lines.output = output
    }

    func refreshLines() {
        let id = isClosed ? nil : selectedSubtitleTrackID
        if id != lines.id {
            lines.forget()
            lines.id = id
            if let id, let stream = textStream(of: id) { readLines(stream, for: id) }
        }
        // The system's drawing is off from the start, and with nothing chosen it stays off: a line it has made ready before its own choice at the start is
        // taken back would stand on the picture for good. In the moment another track is read it stays as it is.
        let waits = lines.output != nil && (id == nil || lines.interrupt != nil)
        let draws = (lines.track != nil || waits) && !lines.isInSmallWindow && !player.isExternalPlaybackActive
        guard draws != (lines.output != nil) else { return }
        if draws {
            silenceSystemLines()
        } else {
            if let output = lines.output { item?.remove(output) }
            lines.output = nil
        }
        // A film that stands reports no time: the line at this place is drawn now.
        delegate?.engine(self, timeDidChange: currentTime)
    }

    /// Whether the text of the film lies at the times that are written in it. In a part cut out of a film without converting, an edit list says where it begins;
    /// ffmpeg moves whole lines there, seconds too early when the cut fell between two of them. The system player has the times right and keeps its lines then.
    private nonisolated static func keepsFileTimes(_ asset: AVURLAsset) async -> Bool {
        for type in [AVMediaType.text, .subtitle] {
            for track in (try? await asset.loadTracks(withMediaType: type)) ?? [] {
                guard let parts = try? await track.load(.segments), parts.count <= 1 else { return false }
                if let part = parts.first, part.isEmpty || part.timeMapping.source.start != .zero || part.timeMapping.target.start != .zero { return false }
            }
        }
        return true
    }

    private func readLines(_ stream: Int, for id: String) {
        let interrupt = IOInterruptToken(), film = self.url, asset = self.asset
        lines.interrupt = interrupt
        Task.detached(priority: .userInitiated) { [weak self] in
            let cues = await Self.keepsFileTimes(asset) ? (try? SubtitleFile.loadEmbedded(of: film, streamIndex: stream, interrupt: interrupt, onlyFromZero: true)) ?? [] : []
            await MainActor.run { [weak self] in
                guard let self, self.lines.interrupt === interrupt || self.lines.lateRead === interrupt else { return }
                self.lines.interrupt = nil; self.lines.lateRead = nil
                if !cues.isEmpty {
                    let track = SubtitleTrack()
                    track.add(cues)
                    self.lines.track = track
                }
                self.refreshLines()
                self.delegate?.engine(self, timeDidChange: self.currentTime)
            }
        }
        // A slow drive: the system shows its own lines until these are read.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, self.lines.interrupt === interrupt else { return }
            self.lines.lateRead = interrupt; self.lines.interrupt = nil
            self.refreshLines()
        }
    }
}
