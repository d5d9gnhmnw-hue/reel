import CFFmpeg
import Foundation

/// The subtitles of a buffered live broadcast that come in a list of their own. FFmpeg fetches such a list only when somebody asks for it, and the thread
/// that fills the rewind buffer must not: a list that is slow or refused would hold up, or end, the reading of picture and sound. So the chosen list alone is
/// read on a connection and a thread of its own, and its lines are put on the buffer's clock. What was read stays in the track, so going back shows it again.
final class ListedSubtitleReader: @unchecked Sendable {
    let stream: Int
    /// The broadcast's subtitle tracks as the player's own reader numbers them, with their names.
    private let tracks: [Int: String]
    private let url: URL
    private let startOffset: Double
    /// What the buffer has taken off a second of the stream's clock (an ad splice makes it jump); nil while the buffer has not read that far.
    private let clockShift: @Sendable (_ raw: Double, _ waited: Bool) -> Double?
    /// Lines the buffer has not caught up with, and since when (only the reading thread's).
    private var waiting: [(cue: SubtitleCue, since: TimeInterval)] = []
    private let track: SubtitleTrack
    private let arrived: @Sendable () -> Void
    private let interrupt = IOInterruptToken()
    private let lock = NSLock()
    private var stopped = false

    /// `startOffset`: where the clock of the player's own reader starts.
    init(url: URL, stream: Int, among tracks: [Int: String], startOffset: Double, clockShift: @escaping @Sendable (Double, Bool) -> Double?, track: SubtitleTrack, arrived: @escaping @Sendable () -> Void) {
        self.url = url
        self.stream = stream
        self.tracks = tracks
        self.startOffset = startOffset
        self.clockShift = clockShift
        self.track = track
        self.arrived = arrived
        let thread = Thread { [self] in run() }
        thread.name = "reel.listed-subtitles"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Does not wait: a server that does not answer is left to the thread. Nothing is added to the track after this.
    func stop() {
        lock.lock(); stopped = true; lock.unlock()
        interrupt.cancel()
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func pause(_ seconds: Double) {
        let until = ProcessInfo.processInfo.systemUptime + seconds
        while !isStopped, ProcessInfo.processInfo.systemUptime < until { Thread.sleep(forTimeInterval: 0.05) }
    }

    private func run() {
        var wait = 1.0
        while !isStopped {
            autoreleasepool { if read() { wait = 1 } }
            pause(wait)
            wait = min(30, wait * 2)
        }
    }

    /// The number the chosen track has on another connection. A list that did not come there is left out, and the tracks behind it move up: by its number
    /// alone another language would show. nil when it is not there (or cannot be told from one of the same name): then it is looked for again later.
    private func find(in found: [Int: String]) -> Int? {
        func alike(_ tracks: [Int: String]) -> [Int] { tracks.filter { $0.value == self.tracks[stream] }.keys.sorted() }
        let here = alike(tracks), there = alike(found)
        return here.count == there.count ? here.firstIndex(of: stream).map { there[$0] } : nil
    }

    /// One connection, until it is of no more use. True when lines came.
    private func read() -> Bool {
        guard let demuxer = try? Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: false), let stream = find(in: demuxer.subtitlesWithLists()),
              let decoder = try? SubtitleDecoder(parameters: demuxer.codecParameters(stream), timeBase: demuxer.timeBase(stream), startOffsetSeconds: startOffset) else { return false }
        demuxer.setActiveStreams([stream])
        var failures = 0, gave = false
        while !isStopped, failures <= 20 {
            switch demuxer.readPacket() {
            case .packet(let packet):
                guard packet.streamIndex == stream else { continue }
                failures = 0
                let now = ProcessInfo.processInfo.systemUptime
                waiting += decoder.decode(packet).map { ($0, now) }
                if waiting.count > 1000 { waiting.removeFirst(waiting.count - 1000) }
            // (The end of what the list holds now: it is asked again when it is due.)
            case .endOfStream: pause(0.3)
            case .failure(let code):
                if code == REEL_AVERROR_EAGAIN { pause(0.02) } else { failures += 1; pause(0.5) }
            }
            if place() { gave = true }
        }
        return gave
    }

    /// Puts the lines whose place is known on the buffer's clock.
    private func place() -> Bool {
        guard !waiting.isEmpty else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        var placed: [SubtitleCue] = []
        waiting.removeAll { entry in
            guard let shift = clockShift(entry.cue.start + startOffset, now - entry.since > 15) else { return false }
            var cue = entry.cue
            cue.start -= shift
            cue.end -= shift
            placed.append(cue)
            return true
        }
        return add(placed)
    }

    private func add(_ cues: [SubtitleCue]) -> Bool {
        guard !cues.isEmpty else { return false }
        lock.lock()
        let isWanted = !stopped
        if isWanted { track.add(cues) }
        lock.unlock()
        if isWanted { arrived() }
        return isWanted
    }
}
