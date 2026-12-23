import Foundation

/// Files that say no length: a WebM or MKV that was never closed (a recording made in a browser, one that a crash cut off) and bare H.264 and HEVC streams.
/// They play, but with a length of 0 the timeline takes no click and no drag and shows no pictures. The length is found by reading the packets once, on a
/// second reader at low priority, while the film already plays.
extension HybridEngine {
    /// How long the reading may take. A film of many gigabytes on a slow drive keeps "unknown", as before.
    nonisolated(unsafe) static var lengthSearchLimit: TimeInterval = 120

    /// Shown while the decoder works its way to a far place in a bare stream, picture by picture from the top: the clock and the picture stand still.
    nonisolated static let findingPlace = "Finding the place…"

    func findMissingLength() {
        guard duration <= 0, let info, demuxer.url.isFileURL, demuxer.growth == nil, demuxer.disc == nil, demuxer.shift == nil, demuxer.sectorSource == nil,
              info.isRawPictures || info.container.contains("matroska") else { return }
        let token = IOInterruptToken()
        lengthSearch = token
        let url = demuxer.url
        let streams = Set([videoStreamIndex, audioStreamIndex].compactMap { $0 })
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let found = MusicDuration.scan(url, streams: streams, limit: Self.lengthSearchLimit, interrupt: token) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.lengthWasFound(found) } }
        }
    }

    private func lengthWasFound(_ seconds: Double) {
        guard !isShutDown, duration <= 0 else { return }
        info?.duration = seconds
        // The window takes the length over with the next look at the clock, which stands still in a paused film.
        delegate?.engine(self, timeDidChange: currentTime)
    }
}
