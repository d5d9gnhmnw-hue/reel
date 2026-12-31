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
        lackedAtStart = previous?.missingAtStart
    }

    /// The server cannot resume a download (no Range support) and the file has a known length.
    private(set) var cannotResume = false
    func markCannotResume() { lock.lock(); cannotResume = true; lock.unlock() }

    /// FFmpeg asks for a new connection when this source closes its connection (Demuxer.keepBroadcastConnected).
    private var goesOnAfterClose = false
    func markGoesOnAfterClose() { lock.lock(); goesOnAfterClose = true; lock.unlock() }
    var goesOnWhenClosed: Bool { lock.lock(); defer { lock.unlock() }; return goesOnAfterClose }
    /// What a read came to: a broadcast that closed its connection and whose address is gone since (404) has ended, it did not fail.
    func settled(_ result: Int32) -> Int32 {
        guard result == NetworkError.notFound else { return result }
        lock.lock(); defer { lock.unlock() }
        return goesOnAfterClose ? REEL_AVERROR_EOF : result
    }

    /// The stream comes as a list of pieces (HLS), which are waited for and asked for again one by one (PieceOpener).
    var isInPieces: Bool { lock.lock(); defer { lock.unlock() }; return inPieces }
    /// Such a list without a length: a broadcast. It is not `isLive`, because it can end, with an end mark in its list.
    /// (A broadcast that keeps all its pieces in the list, "EVENT", has a length for FFmpeg and counts as a film here.)
    var isBroadcastInPieces: Bool { lock.lock(); defer { lock.unlock() }; return inPieces && !hasLength }
    private var inPieces = false, hasLength = false
    func markInPieces(hasLength: Bool) { lock.lock(); inPieces = true; self.hasLength = hasLength; lock.unlock() }
    /// Whatever comes without a length: stations, channels, broadcasts.
    var hasNoLength: Bool { isLive || goesOnWhenClosed || isBroadcastInPieces }
    /// Why the list could not be loaded again (FFmpeg's code, such as `NetworkError.notFound`), after all the waits. When such a stream ends and this is nil, the
    /// end is its own.
    var listFailure: Int32? { lock.lock(); defer { lock.unlock() }; return failedList }
    private var failedList: Int32?
    func noteList(failure: Int32?) { lock.lock(); failedList = failure; lock.unlock() }
    /// How many first pieces the film lacked when it was opened the first time; the tries to go on with it are measured by that (PieceOpener).
    /// nil: FFmpeg never opened it (the system player plays it, or it is a broadcast), so there is nothing to measure by.
    var missingAtStart: Int? { lock.lock(); defer { lock.unlock() }; return lackedAtStart }
    private var lackedAtStart: Int?
    func noteMissingAtStart(_ n: Int) { lock.lock(); lackedAtStart = n; lock.unlock() }

    /// A station, by its own headers.
    var isStation: Bool { lock.lock(); defer { lock.unlock() }; return station != nil }
    /// Cameras and multicasts, by their protocol.
    var isCamera: Bool { ["RTSP / RTP", "UDP / RTP multicast", "Secure RTP"].contains(protocolLabel) }

    /// Radio, cameras and broadcasts: a source that ending means the connection dropped, not that a program finished.
    var isLive: Bool {
        lock.lock(); defer { lock.unlock() }
        if station != nil { return true }
        return ["RTMP / RTMPS", "RTSP / RTP", "UDP / RTP multicast", "Secure RTP", "MMS / MMSH (Windows Media)"].contains(protocolLabel)
    }

    func noteOpened() { lock.lock(); openedIn = Date().timeIntervalSince(started); lastData = Date(); lock.unlock() }

    let reconnectGovernor = ReconnectGovernor()

    func noteReconnects(_ n: Int) { guard n > 0 else { return }; lock.lock(); reconnects += n; arrivedAtReconnect = nil; reconnectNoticed = Date(); lock.unlock() }
    /// The reconnects after which something came again.
    var resumedReconnects: Int { lock.lock(); defer { lock.unlock() }; return resumed }
    private var resumed = 0
    /// What had arrived when the newest reconnect was noticed. The read that made it can still bring a packet from before the break, although no try worked.
    private var arrivedAtReconnect: Int64?
    private var reconnectNoticed = Date.distantPast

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
        // (A list's own connection only counts the list, and some protocols count nothing: there the packets tell.)
        let arrived = inPieces || bytesRead <= 0 ? payloadBytes : bytesRead
        let bytesRead = max(bytesRead, payloadBytes)
        bytes = bytesRead
        lastData = now
        if resumed != reconnects {
            // (A piece that broke off for good hands out the last it held, a packet or two, before its list is asked again.)
            if let before = arrivedAtReconnect { if arrived > before, !inPieces || now.timeIntervalSince(reconnectNoticed) > 1 { resumed = reconnects } } else { arrivedAtReconnect = arrived }
        }
        if let pts { lastPTS = pts }
        let t = now.timeIntervalSinceReferenceDate
        if samples.last.map({ t - $0.time >= 0.5 }) ?? true {
            samples.append((t, bytesRead))
            while samples.count > 12 { samples.removeFirst() }
        }
        lock.unlock()
    }

    func forgetReadAhead() { lock.lock(); lastPTS = nil; lock.unlock() }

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
    /// Where pieces of a film were missing, by address (see Demuxer.isMissingAgain).
    private var losses: [String: Double] = [:]

    /// The pieces of a film are missing behind `place` (seconds). True when they were the last time, too.
    func isLossAgain(of url: URL, at place: Double) -> Bool {
        let key = NetworkSource.storageKey(url)
        lock.lock(); defer { lock.unlock() }
        if let before = losses[key], abs(before - place) < 2 { return true }
        if losses.count > 16 { losses = [:] }
        losses[key] = place
        return false
    }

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
