import Foundation

@MainActor
extension HybridEngine {
    var liveTimeline: LiveTimeline? { demuxer.liveTimeline }

    /// The chosen subtitle track of a buffered stream comes in a list of its own: it is read beside the buffer. No other list is asked for.
    func followListedSubtitles() {
        let wanted = subtitleStreamIndex.flatMap { !isShutDown && demuxer.listedSubtitles[$0] != nil ? $0 : nil }
        guard wanted != listedSubtitles?.stream else { return }
        stopListedSubtitles()
        guard let stream = wanted, let shift = demuxer.shift, let track = embeddedSubtitles else { return }
        listedSubtitles = ListedSubtitleReader(url: demuxer.url, stream: stream, among: demuxer.listedSubtitles, startOffset: demuxer.startOffsetSeconds,
                                               clockShift: { [weak shift] raw, waited in shift.map { $0.clockShift(at: raw) ?? (waited ? $0.latestClockShift : nil) } ?? 0 }, track: track,
                                               arrived: { [weak self] in self?.captionsArrived() })
    }

    func stopListedSubtitles() {
        listedSubtitles?.stop()
        listedSubtitles = nil
    }

    /// The file is still being written: where it ends now is not its end.
    var isStillGrowing: Bool { demuxer.growth.map { !$0.isOver || saysMore(than: $0.timeline?.end ?? .infinity) } ?? false }

    /// An MKV that is being downloaded and states a length well past `seconds`. (A recording may state one too, the one it was meant to have. What an MP4
    /// lacks its index knows.)
    private func saysMore(than seconds: Double) -> Bool { demuxer.growth?.isPartOfMatroska == true && demuxer.info.duration > seconds + 10 }

    /// The file has grown since playing came to its end: Play goes on from there (`readsOnAtPlay`).
    var hasGrownSinceItsEnd: Bool { demuxer.growth?.source.hasGrownSinceItFellQuiet == true }

    /// A download stopped coming while playing was at its edge (`seconds`), and the file itself says that the film goes on: this is not its end.
    func lacksTheRest(at seconds: Double) -> Bool {
        guard let growth = demuxer.growth else { return false }
        return growth.indexed.last.map { $0.time > seconds + 1 } ?? saysMore(than: seconds)
    }

    /// The clock's own observer does not fire while it is stopped (paused), but the buffer goes on growing: tell the player a few times a second.
    func startFollowTimer() {
        guard demuxer.shift != nil || demuxer.growth != nil, followTimer == nil else { return }
        followTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPlaying else { return }
                self.delegate?.engine(self, timeDidChange: self.currentTime)
            }
        }
    }

    /// Playback ▸ Go to Live (a buffered stream) and Go to End (a file still being written): the newest picture there is.
    func goToLiveEdge() {
        guard let timeline = demuxer.liveTimeline else { return }
        if let shift = demuxer.shift {
            // As far before the end as it takes until the next piece of a list is there: at the very end nothing would come for so long.
            let early = shift.usualWait > 0 ? shift.usualWait + 0.5 : 0
            seek(to: max(timeline.start, timeline.end - early))
        } else {
            seek(to: max(0, timeline.end - 0.5))
        }
        if !isPlaying { play() }
    }

    /// The "Time shift" and "Growing file" rows.
    var sourceStatisticsRows: [PlaybackStatistics.Row] {
        var rows: [PlaybackStatistics.Row] = []
        if let shift = demuxer.shift {
            rows.append(.init(label: "Time shift", value: ShiftText.summary(shift.store.readout(), playhead: currentTime, lostCount: shift.cursorLostCount)))
        }
        if let growth = demuxer.growth { rows.append(.init(label: "Growing file", value: growth.summary(playhead: currentTime))) }
        if let sectors = demuxer.sectorSource {
            rows.append(.init(label: "CD sectors", value: "\(sectors.sectorCount) sectors of 2352 bytes · \(ShiftText.bytes(sectors.deliveredBytes)) of MPEG data read · \(sectors.damagedSectors) damaged (replaced by empty data)"))
        }
        return rows
    }
}

/// Plain-words text for the statistics row and `--shift-report`.
enum ShiftText {
    static func summary(_ r: ShiftReadout, playhead: Double, lostCount: Int = 0) -> String {
        var parts = ["\(seconds(r.seconds)) held (\(bytes(r.bytesHeld)): \(bytes(r.memoryBytes)) in memory, \(bytes(r.diskBytes)) on disk)"]
        let limit = r.maxSeconds >= 60 ? "\(Int(r.maxSeconds / 60)) min" : "\(Int(r.maxSeconds)) s"
        parts.append("keeps up to \(limit) / \(bytes(r.maxBytes))")
        parts.append("\(seconds(max(0, r.endTime - playhead))) behind live")
        if r.diskFailed { parts.append("disk unavailable, memory only") }
        if r.epochs > 0 { parts.append("\(r.epochs) restart\(r.epochs == 1 ? "" : "s") of the stream's clock") }
        if lostCount > 0 { parts.append("playback position dropped off the start \(lostCount)×") }
        return parts.joined(separator: " · ")
    }

    static func seconds(_ s: Double) -> String {
        s >= 90 ? String(format: "%d min %02d s", Int(s) / 60, Int(s) % 60) : String(format: "%.1f s", s)
    }

    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }
}
