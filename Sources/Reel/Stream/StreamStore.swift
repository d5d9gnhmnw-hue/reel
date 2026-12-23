import Foundation

/// The only things the stream server can ever send: the initialization segment, the newest media segments and the playlist that lists
/// them. Everything lives in memory; nothing is written to disk and nothing is looked up by a name from a request.
final class StreamStore: @unchecked Sendable {
    struct Entry { let sequence: Int; let duration: Double; let data: Data }

    private let lock = NSLock()
    private var initialization: Data?
    private var entries: [Entry] = []
    private var nextSequence = 0
    private var finished = false
    private var _bytes = 0
    /// Seconds of every segment ever appended, including those since dropped (the stream's own clock at the end of the newest whole segment).
    private var appendedSeconds = 0.0
    private var _lastSegmentAt: Date?
    /// Segments the playlist lists (what a viewer can start from), and how many are kept so a viewer a little behind still finds them.
    let listed: Int
    let retained: Int

    init(listed: Int = 10, retained: Int = 16) {
        self.listed = max(2, listed)
        self.retained = max(self.listed, retained)
    }

    func setInitialization(_ data: Data) { lock.withLock { initialization = data; _bytes += data.count } }

    @discardableResult
    func append(segment data: Data, duration: Double) -> Int {
        lock.withLock {
            let sequence = nextSequence
            nextSequence += 1
            let length = max(0.001, duration.isFinite ? duration : 1)
            entries.append(Entry(sequence: sequence, duration: length, data: data))
            appendedSeconds += length
            if entries.count > retained { entries.removeFirst(entries.count - retained) }
            _bytes += data.count
            _lastSegmentAt = Date()
            return sequence
        }
    }

    /// No more segments will come (the file ended, or the source stopped). The playlist then ends too.
    func finish() { lock.withLock { finished = true } }

    var isFinished: Bool { lock.withLock { finished } }
    var initializationData: Data? { lock.withLock { initialization } }
    var segmentCount: Int { lock.withLock { nextSequence } }
    var bytesProduced: Int { lock.withLock { _bytes } }
    var lastSegmentAt: Date? { lock.withLock { _lastSegmentAt } }
    /// Seconds of media in the segments produced so far that are still held.
    var heldSeconds: Double { lock.withLock { entries.reduce(0) { $0 + $1.duration } } }
    /// The stretch of the stream's own clock a viewer can still fetch: from the start of the oldest kept segment to the end of the newest whole one.
    var heldWindow: (start: Double, end: Double) {
        lock.withLock {
            let held = entries.reduce(0) { $0 + $1.duration }
            return (max(0, appendedSeconds - held), appendedSeconds)
        }
    }
    /// Where the playlist a viewer is given begins and ends on the stream's clock: the older segments the store still keeps (for a request already
    /// on its way) are not listed, so a receiver is not offered them.
    var listedWindow: (start: Double, end: Double) {
        lock.withLock {
            let offered = entries.suffix(listed).reduce(0) { $0 + $1.duration }
            return (max(0, appendedSeconds - offered), appendedSeconds)
        }
    }
    var retainedCount: Int { lock.withLock { entries.count } }

    func segment(_ sequence: Int) -> Data? { lock.withLock { entries.first { $0.sequence == sequence }?.data } }

    /// The playlist, or nil until the first segment exists (a viewer who asks earlier is told to try again).
    func playlist() -> String? {
        lock.withLock {
            guard initialization != nil, !entries.isEmpty else { return nil }
            let window = Array(entries.suffix(listed))
            let target = Int(ceil(window.map(\.duration).max() ?? 1))
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(max(1, target))\n#EXT-X-MEDIA-SEQUENCE:\(window[0].sequence)\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n"
            for entry in window {
                text += String(format: "#EXTINF:%.3f,\nseg%d.m4s\n", entry.duration, entry.sequence)
            }
            if finished { text += "#EXT-X-ENDLIST\n" }
            return text
        }
    }

    /// A page that plays the stream in Safari and on iPhone, iPad and Apple TV without an app (other browsers do not play HLS by themselves).
    static let page = """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Reel</title>
    <style>html,body{margin:0;height:100%;background:#000;color:#bbb;font:14px -apple-system,system-ui,sans-serif}video{width:100%;height:calc(100% - 28px);display:block;background:#000}p{margin:0;padding:6px 10px;height:16px}</style></head>
    <body><video src="index.m3u8" controls autoplay playsinline></video><p>Streaming from Reel. If nothing plays, open index.m3u8 in a player that supports HLS.</p></body></html>
    """
}

/// What the viewer count reads from: the addresses that asked for the playlist or a segment recently.
final class StreamViewers: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String: Date] = [:]
    let window: TimeInterval
    private let clock: () -> Date

    init(window: TimeInterval = 15, clock: @escaping () -> Date = Date.init) {
        self.window = window
        self.clock = clock
    }

    func note(_ address: String) { lock.withLock { seen[address] = clock() } }

    var count: Int {
        lock.withLock {
            let limit = clock().addingTimeInterval(-window)
            seen = seen.filter { $0.value >= limit }
            return seen.count
        }
    }

    /// "no viewers yet", "1 viewer", "3 viewers"
    static func text(_ count: Int) -> String { count == 0 ? "no viewers yet" : (count == 1 ? "1 viewer" : "\(count) viewers") }
}
