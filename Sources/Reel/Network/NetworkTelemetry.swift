import CFFmpeg
import Foundation

extension Notification.Name {
    /// Posted on the main thread when a stream's own title (ICY metadata) changes. `object` is the `NetworkSession`.
    static let reelNetworkTitleChanged = Notification.Name("local.reel.networkTitleChanged")
}

/// What is known about one network source while it plays: the numbers for the statistics panel and `--network-report`.
/// Written by the reader thread, read by the main thread.
final class NetworkSession: @unchecked Sendable {
    struct Snapshot: Equatable {
        var address: String
        var protocolLabel: String
        var cacheMode: NetworkCacheMode
        var reconnects: Int
        var title: String?
        var station: String?
        var genre: String?
        var advertisedKbps: Int?
        var bytes: Int64
        var inKbps: Double?
        var lastDataAge: Double?
        var readAheadSeconds: Double?
        var openedInSeconds: Double?
    }

    let address: String
    let protocolLabel: String
    let cacheMode: NetworkCacheMode
    private let started = Date()
    private let lock = NSLock()
    private var reconnects = 0
    private var title: String?
    private var station: String?
    private var genre: String?
    private var advertisedKbps: Int?
    private var bytes: Int64 = 0
    private var payloadBytes: Int64 = 0
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private var lastData = Date()
    private var lastPTS: Double?
    private var openedIn: Double?

    init(address: String, protocolLabel: String, cacheMode: NetworkCacheMode, carrying previous: NetworkSession? = nil) {
        self.address = address
        self.protocolLabel = protocolLabel
        self.cacheMode = cacheMode
        reconnects = previous?.snapshot().reconnects ?? 0
    }

    /// The server cannot resume a download (no Range support) and the file has a known length.
    private(set) var cannotResume = false
    func markCannotResume() { lock.lock(); cannotResume = true; lock.unlock() }

    /// FFmpeg asks for a new connection when this source closes its connection (Demuxer.keepBroadcastConnected).
    private var goesOnAfterClose = false
    func markGoesOnAfterClose() { lock.lock(); goesOnAfterClose = true; lock.unlock() }
    /// What a read came to: a broadcast that closed its connection and whose address is gone since (404) has ended, it did not fail.
    func settled(_ result: Int32) -> Int32 {
        guard result == NetworkError.notFound else { return result }
        lock.lock(); defer { lock.unlock() }
        return goesOnAfterClose ? REEL_AVERROR_EOF : result
    }

    /// Radio, cameras and broadcasts: a source that ending means the connection dropped, not that a program finished.
    var isLive: Bool {
        lock.lock(); defer { lock.unlock() }
        if station != nil { return true }
        return ["RTMP / RTMPS", "RTSP / RTP", "UDP / RTP multicast", "Secure RTP", "MMS / MMSH (Windows Media)"].contains(protocolLabel)
    }

    func noteOpened() { lock.lock(); openedIn = Date().timeIntervalSince(started); lastData = Date(); lock.unlock() }

    let reconnectGovernor = ReconnectGovernor()

    func noteReconnects(_ n: Int) { guard n > 0 else { return }; lock.lock(); reconnects += n; lock.unlock() }

    func setStation(name: String?, genre: String?, kbps: Int?) {
        lock.lock(); station = name; self.genre = genre; advertisedKbps = kbps; lock.unlock()
    }

    /// A new `StreamTitle` from the server; true when it differs from the one before.
    @discardableResult
    func setTitle(_ new: String?) -> Bool {
        let cleaned = new.map { Self.cleanTitle($0) }.flatMap { $0.isEmpty ? nil : $0 }
        lock.lock()
        let changed = title != cleaned
        title = cleaned
        lock.unlock()
        if changed { DispatchQueue.main.async { NotificationCenter.default.post(name: .reelNetworkTitleChanged, object: self) } }
        return changed
    }

    /// A packet arrived: `bytesRead` is the connection's running total, `pts` the packet's time in seconds when it has one, `payload` the packet's size.
    /// An HLS or DASH source fetches its segments through connections of its own, so the first connection's total only counts the playlist; the media
    /// delivered can never be more than what came in, so the larger of the two is the honest figure.
    func noteRead(bytesRead: Int64, pts: Double?, payload: Int = 0) {
        let now = Date()
        lock.lock()
        payloadBytes += Int64(max(0, payload))
        let bytesRead = max(bytesRead, payloadBytes)
        bytes = bytesRead
        lastData = now
        if let pts { lastPTS = pts }
        let t = now.timeIntervalSinceReferenceDate
        if samples.last.map({ t - $0.time >= 0.5 }) ?? true {
            samples.append((t, bytesRead))
            while samples.count > 12 { samples.removeFirst() }
        }
        lock.unlock()
    }

    /// Seconds since the last data arrived; large while the server is silent.
    var secondsSinceData: Double { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastData) }

    func snapshot(playhead: Double? = nil) -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        var kbps: Double?
        if let first = samples.first, let last = samples.last, last.time - first.time >= 1, last.bytes >= first.bytes {
            kbps = Double(last.bytes - first.bytes) * 8 / 1000 / (last.time - first.time)
        }
        var ahead: Double?
        if let playhead, let pts = lastPTS { ahead = max(0, pts - playhead) }
        return Snapshot(address: address, protocolLabel: protocolLabel, cacheMode: cacheMode, reconnects: reconnects, title: title, station: station, genre: genre,
                        advertisedKbps: advertisedKbps, bytes: bytes, inKbps: kbps, lastDataAge: Date().timeIntervalSince(lastData), readAheadSeconds: ahead, openedInSeconds: openedIn)
    }

    /// "Artist - Song" without the quotes and padding a server leaves in; bounded so a hostile server cannot flood a title bar.
    static func cleanTitle(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        t = String(t.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        if t.count > 200 { t = String(t.prefix(200)) + "…" }
        return t
    }

    /// The statistics-panel lines.
    static func rows(_ s: Snapshot) -> [(String, String)] {
        var rows: [(String, String)] = []
        var line = s.protocolLabel
        if let kbps = s.inKbps { line += " · \(kbpsText(kbps)) in" } else if let adv = s.advertisedKbps { line += " · \(adv) kbps advertised" }
        rows.append(("Network", line))
        var buffer = "\(s.cacheMode.label) cache"
        if let ahead = s.readAheadSeconds { buffer += String(format: " · %.1f s ahead", ahead) }
        buffer += " · \(s.reconnects) reconnect\(s.reconnects == 1 ? "" : "s")"
        rows.append(("Net buffer", buffer))
        if let station = s.station { rows.append(("Station", s.genre.map { "\(station) · \($0)" } ?? station)) }
        if let title = s.title { rows.append(("Now playing", title)) }
        return rows
    }

    static func kbpsText(_ kbps: Double) -> String {
        kbps >= 1000 ? String(format: "%.1f Mbps", kbps / 1000) : String(format: "%.0f kbps", kbps)
    }
}

/// The sessions of this run, by address. A reconnect of the same address keeps its counters.
final class NetworkRegistry: @unchecked Sendable {
    static let shared = NetworkRegistry()
    private let lock = NSLock()
    private var sessions: [String: NetworkSession] = [:]

    /// `registered: false` is for a second reader of an address that is already playing (Record, Convert): it counts its own reconnects in its own
    /// session and never replaces the one the player window, the statistics panel and the stall watcher read.
    func begin(url: URL, protocolLabel: String, mode: NetworkCacheMode, keepCounts: Bool, registered: Bool = true) -> NetworkSession {
        let key = NetworkSource.storageKey(url)
        lock.lock(); defer { lock.unlock() }
        let session = NetworkSession(address: NetworkSource.redacted(url), protocolLabel: protocolLabel, cacheMode: mode, carrying: keepCounts && registered ? sessions[key] : nil)
        guard registered else { return session }
        sessions[key] = session
        // The one silent the longest goes: a stream playing in another window keeps its session.
        if sessions.count > 16, let old = sessions.filter({ $0.key != key }).max(by: { $0.value.secondsSinceData < $1.value.secondsSinceData })?.key { sessions[old] = nil }
        return session
    }

    func session(for url: URL) -> NetworkSession? {
        lock.lock(); defer { lock.unlock() }
        return sessions[NetworkSource.storageKey(url)]
    }

    func forget(_ url: URL) { lock.lock(); sessions[NetworkSource.storageKey(url)] = nil; lock.unlock() }
}

/// FFmpeg says "Will reconnect at N in M second(s)" at warning level every time its HTTP layer resumes a dropped
/// connection. The reader thread that triggered it is the one inside `av_read_frame`, so counting per thread
/// attributes each reconnect to the right stream without touching FFmpeg's internals. The one FFmpeg log callback
/// (LogStore) counts them here.
enum ReconnectLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [UInt64: Int] = [:]

    private static func thread() -> UInt64 { var id: UInt64 = 0; pthread_threadid_np(nil, &id); return id }

    /// Reads that are broken off when they connect too often, by thread.
    nonisolated(unsafe) private static var breakable: [UInt64: IOInterruptToken] = [:]

    static func bump() {
        lock.lock(); defer { lock.unlock() }
        let id = thread()
        counts[id, default: 0] += 1
        if counts[id, default: 0] >= ReconnectGovernor.limit { breakable[id]?.breakOff() }
    }

    /// Runs one read or jump that ends at the governor's limit: libavformat starts its tries over several times inside a single call, which took a minute and a half.
    static func breakingOff<T>(_ token: IOInterruptToken, _ body: () -> T) -> T {
        lock.withLock { breakable[thread()] = token }
        defer { lock.withLock { breakable[thread()] = nil } }
        return body()
    }

    /// Reconnects counted on this thread since the last call.
    static func take() -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts.removeValue(forKey: thread()) ?? 0
    }
}
