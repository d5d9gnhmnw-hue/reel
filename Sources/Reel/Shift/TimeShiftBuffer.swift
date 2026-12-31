import CFFmpeg
import Darwin
import Foundation
import Synchronization

/// Settings ▸ Files and Network ▸ Pause and Rewind Live Streams: how far back a live stream can be rewound.
enum TimeShiftChoice: Int, CaseIterable, Identifiable {
    case off = 0, five = 5, fifteen = 15, thirty = 30
    var id: Int { rawValue }
    var label: String { self == .off ? "Off" : "\(rawValue) minutes" }
    var seconds: Double { Double(rawValue) * 60 }
}

/// The stored choice (in memory while tests and debug flags run).
final class TimeShiftSettings: @unchecked Sendable {
    static let shared = TimeShiftSettings()
    private let defaults: UserDefaults
    init(defaults: UserDefaults = StateIsolation.defaults) { self.defaults = defaults }

    var choice: TimeShiftChoice {
        get { (defaults.object(forKey: "timeShiftMinutes") as? NSNumber).flatMap { TimeShiftChoice(rawValue: $0.intValue) } ?? .five }
        set { defaults.set(newValue.rawValue, forKey: "timeShiftMinutes") }
    }

    /// The disk the buffer may take: a quarter of what is free, between 256 MB and 2 GB.
    /// What the volume holding `url` really has free; nil when it cannot be asked. Tests replace it. (Not what macOS could free up besides: a service
    /// answers that, which can take ten seconds during a backup.)
    nonisolated(unsafe) static var freeSpace: (URL) -> Int64? = { (try? $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init) }

    static func byteCap(freeBytes: Int64? = nil) -> Int64 {
        // Before the first stream the buffer's folder does not exist yet: then the folder it will be made in is asked.
        let free = freeBytes ?? freeSpace(TimeShiftFolders.base) ?? freeSpace(TimeShiftFolders.base.deletingLastPathComponent()) ?? 8 << 30
        return max(256 << 20, min(2 << 30, free / 4))
    }
}

/// What a source needs to be buffered: how long, how big, where. Nil policy = no buffer.
struct ShiftPolicy {
    var maxSeconds: Double
    var maxBytes: Int64
    var hotSeconds: Double = 8
    var segmentBytes: Int64 = 8 << 20
    var io: ShiftDiskIO = .real
    var useDisk = true

    static func fromSettings() -> ShiftPolicy? {
        let choice = TimeShiftSettings.shared.choice
        guard choice != .off else { return nil }
        let cap = TimeShiftSettings.byteCap()
        // Each piece of the buffer is an open file, and an app may hold only a few hundred: at most about 48 pieces.
        return ShiftPolicy(maxSeconds: choice.seconds, maxBytes: cap, segmentBytes: max(8 << 20, cap / 48))
    }
}

/// The private folders the buffers write into. One folder per open stream, named after the process, removed when the
/// stream closes and again when the app quits; folders of a process that crashed are swept at the next start.
enum TimeShiftFolders {
    nonisolated(unsafe) static var baseOverride: URL?
    static var base: URL { baseOverride ?? FileManager.default.temporaryDirectory.appendingPathComponent(TrialCopy.name("ReelTimeShift"), isDirectory: true) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var mine = Set<URL>()

    static func makeRunFolder(sweeping: Bool = true) -> URL? {
        if sweeping { sweepStale() }
        let name = "run-\(getpid())-\(UUID().uuidString.prefix(8))"
        let url = base.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        lock.lock(); mine.insert(url); lock.unlock()
        return url
    }

    static func release(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        lock.lock(); mine.remove(url); lock.unlock()
    }

    /// App quit: every folder this process made.
    static func removeAllMine() {
        lock.lock(); let all = mine; mine.removeAll(); lock.unlock()
        for url in all { try? FileManager.default.removeItem(at: url) }
    }

    static var openFolderCount: Int { lock.lock(); defer { lock.unlock() }; return mine.count }

    /// Removes folders left by a process that is gone (a crash, a kill), and any folder untouched for two days. Returns how many.
    @discardableResult
    static func sweepStale(now: Date = Date()) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return 0 }
        var removed = 0
        for name in names where name.hasPrefix("run-") {
            let parts = name.split(separator: "-")
            guard parts.count >= 3, let pid = Int32(parts[1]) else { continue }
            let url = base.appendingPathComponent(name)
            lock.lock(); let isMine = mine.contains(url); lock.unlock()
            if isMine { continue }
            let alive = pid == getpid() || (kill(pid, 0) == 0 || errno == EPERM)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if !alive || now.timeIntervalSince(modified) > 2 * 86_400 {
                try? FileManager.default.removeItem(at: url)
                removed += 1
            }
        }
        return removed
    }
}

/// The two flags libavformat's blocking calls watch for a buffered stream: the one that opens the stream (the player's
/// token, so a stream that never answers can be abandoned) and the one that ends the pump. The player's token must stop
/// meaning anything once the stream is open, because the player stops its reader on every seek and the connection has to go on.
final class ShiftInterruptGate: @unchecked Sendable {
    /// The pump's cancel flag: one-way 0 to 1, read by the pump thread and by libavformat's interrupt callback, set from the main thread.
    final class PumpFlag: Sendable { let value = Atomic<Int32>(0) }
    struct Flags { var opener: UnsafeMutablePointer<Int32>?; var pump: Unmanaged<PumpFlag> }
    let flags: UnsafeMutablePointer<Flags>
    private let pumpFlag = PumpFlag()

    init(opener: IOInterruptToken) {
        flags = .allocate(capacity: 1)
        flags.initialize(to: Flags(opener: opener.flag, pump: Unmanaged.passUnretained(pumpFlag)))
    }

    deinit { flags.deallocate() }

    func releaseOpener() { flags.pointee.opener = nil }
    func cancelPump() { pumpFlag.value.store(1, ordering: .releasing) }
    var pumpCancelled: Bool { pumpFlag.value.load(ordering: .acquiring) != 0 }

    static let callback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { opaque in
        guard let flags = opaque?.assumingMemoryBound(to: Flags.self) else { return 0 }
        if flags.pointee.pump._withUnsafeGuaranteedRef({ $0.value.load(ordering: .acquiring) }) != 0 { return 1 }
        if let opener = flags.pointee.opener, opener.pointee != 0 { return 1 }
        return 0
    }
}

/// Pause and rewind for a live stream: a pump thread keeps reading the connection into the store whether or not anyone is
/// watching, and the player reads from a cursor in it. Pausing only stops the cursor; going back moves it to an earlier
/// picture; going live moves it to the newest one. Everything is packets, never decoded pictures.
final class TimeShiftBuffer: @unchecked Sendable {
    let store: TimeShiftStore
    private let folder: URL?
    private let context: UnsafeMutablePointer<AVFormatContext>
    private let startOffset: Double
    private let anchorStream: Int
    private let hasVideoAnchor: Bool
    private let gate: ShiftInterruptGate
    private let onRead: (Int32, Packet) -> Bool
    private let state = NSLock()
    private var cursor = 0
    private var _cursorLost = false
    /// Per stream, where the settings its reader was last told of began.
    private var told: [Int32: Int] = [:]
    private var jumped = false
    private var stopped = false
    private var thread: Thread?
    private let finished = DispatchSemaphore(value: 0)
    private var started = false
    private var pumpEnded = false
    private var afterPump: (() -> Void)?
    private(set) var cursorLostCount = 0
    /// The stream whose key pictures are the places a viewer can jump to.
    var anchorStreamIndex: Int { anchorStream }
    private(set) var pumpErrors = 0
    /// The stream's own clock as far as it was read, before and after its last jump (of the program the viewer can jump in): which of its seconds went
    /// where on the buffer's clock. Empty for a stream whose clock is taken as it stands.
    private var clocks: [(shift: Double, from: Double, to: Double)] = []
    private var followsJumps = false

    /// What is taken off the second `raw` of the stream's own clock; nil while nothing near it has been read (the clock may be about to jump).
    func clockShift(at raw: Double) -> Double? {
        state.lock(); defer { state.unlock() }
        if !followsJumps { return 0 }
        return clocks.last { raw >= max($0.from, $0.to - 30) - 30 && raw <= $0.to + TimelineMap.forwardLimit }?.shift
    }
    /// The same when the wait for it has been long enough.
    var latestClockShift: Double { state.lock(); defer { state.unlock() }; return clocks.last?.shift ?? 0 }

    private func noteClock(shift: Double, raw: Double) {
        state.lock(); defer { state.unlock() }
        // (After an ad the program often goes on by its own old clock: that one is the last again.)
        var now = clocks.first { $0.shift == shift } ?? (shift, raw, raw)
        now.from = min(now.from, raw)
        now.to = max(now.to, raw)
        clocks = clocks.filter { $0.shift != shift }.suffix(1) + [now]
    }

    init(context: UnsafeMutablePointer<AVFormatContext>, startOffset: Double, policy: ShiftPolicy, gate: ShiftInterruptGate, onRead: @escaping (Int32, Packet) -> Bool) {
        self.context = context
        self.startOffset = startOffset
        self.gate = gate
        self.onRead = onRead
        var video = -1, audio = -1
        for i in 0..<Int(context.pointee.nb_streams) {
            guard let s = context.pointee.streams[i] else { continue }
            let type = s.pointee.codecpar.pointee.codec_type
            if type == AVMEDIA_TYPE_VIDEO, s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0, video < 0 { video = i }
            if type == AVMEDIA_TYPE_AUDIO, audio < 0 { audio = i }
        }
        hasTimes = (context.pointee.iformat?.pointee.flags ?? 0) & AVFMT_NOTIMESTAMPS == 0
        comesInPieces = context.pointee.iformat?.pointee.name.map { ["hls", "dash"].contains(String(cString: $0)) } ?? false
        hasVideoAnchor = video >= 0
        anchorStream = video >= 0 ? video : max(0, audio)
        folder = policy.useDisk ? TimeShiftFolders.makeRunFolder() : nil
        store = TimeShiftStore(folder: folder, maxSeconds: policy.maxSeconds, maxBytes: policy.maxBytes, hotSeconds: policy.hotSeconds,
                               segmentBytes: policy.segmentBytes, io: policy.io)
    }

    func start() {
        state.lock(); defer { state.unlock() }
        guard !started else { return }
        started = true
        let t = Thread { [self] in
            pump()
            state.lock(); pumpEnded = true; let next = afterPump; afterPump = nil; state.unlock()
            finished.signal()
            next?()
        }
        t.name = "reel.time-shift"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    /// Runs `body` once nothing reads the connection any more: now, or on the pump's thread when it is back from a read that nothing can end
    /// (a name lookup without an answer). Until then the connection must stay.
    func whenPumpEnded(_ body: @escaping () -> Void) {
        state.lock()
        let now = !started || pumpEnded
        if !now { afterPump = body }
        state.unlock()
        if now { body() }
    }

    /// Ends the pump and deletes the folder. Safe to call twice. Waits a second at most: see `whenPumpEnded`.
    func stop() {
        state.lock()
        let wasStarted = started
        let already = stopped
        stopped = true
        state.unlock()
        gate.cancelPump()
        store.close()
        if wasStarted, !already { _ = finished.wait(timeout: .now() + 1) }
        if let folder { TimeShiftFolders.release(folder) }
    }

    private var isStopped: Bool { state.lock(); defer { state.unlock() }; return stopped }

    deinit { if !isStopped { stop() } }

    // MARK: Pump

    /// The stream says when its pictures belong. A web camera that sends one JPEG after another does not: FFmpeg takes 25 a second for granted, so a camera with ten
    /// would always seem to be late, and to be waited for. Its pictures are shown as they come.
    let hasTimes: Bool
    /// The stream comes as a list of pieces.
    let comesInPieces: Bool
    /// A list brings a whole piece at a time: how long nothing comes between two of them (the middle one of the last five waits, so that one outage does not
    /// count; the very first is only the rest of a piece). 0 for a stream that comes evenly.
    private var waits: [Double] = []
    private var waited = 0
    var usualWait: Double { state.lock(); defer { state.unlock() }; return waits.isEmpty ? 0 : min(10, waits.sorted()[waits.count / 2]) }
    private func note(wait seconds: Double) {
        state.lock(); defer { state.unlock() }
        waited += 1
        guard waited > 1 else { return }
        waits.append(seconds)
        if waits.count > 5 { waits.removeFirst() }
    }

    /// Tests only: called before every read of the connection (a read nothing can end is stood in for here).
    nonisolated(unsafe) static var beforeRead: (@Sendable () -> Void)?

    private func pump() {
        var errors = 0
        var lastAnchor = -Double.infinity, silentUntil = -Double.infinity
        // A live stream whose clock jumps (an ad splice, a restarted encoder) is stored on one running timeline, so playing at the live
        // edge goes on and the rewind history is kept.
        let jumps = context.pointee.iformat?.pointee.name.map { ["mpegts", "mpeg", "hls", "flv"].contains(String(cString: $0)) } ?? false
        let first = (0..<Int(context.pointee.nb_streams)).map { i -> Data in
            guard let p = context.pointee.streams[i]?.pointee.codecpar.pointee, let bytes = p.extradata, p.extradata_size > 0 else { return Data() }
            return Data(bytes: bytes, count: Int(p.extradata_size))
        }
        state.lock(); followsJumps = jumps; state.unlock()
        // Every program of a multiplex has a clock of its own.
        var continuity: [Int32: TimelineContinuity] = [:]
        while !isStopped, !gate.pumpCancelled {
            guard let packet = Packet() else { store.end(code: -12); return }
            Self.beforeRead?()
            let asked = ProcessInfo.processInfo.systemUptime
            let r = av_read_frame(context, packet.pointer)
            if onRead(r, packet) {
                // Reconnects came faster than the limit: end the stream here so the player's own retry (with waits) decides.
                store.end(code: Demuxer.connectionGaveUp)
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            if comesInPieces, now - asked > 0.3 { note(wait: now - asked) }
            if now - asked > 1 { silentUntil = now }
            if r < 0 {
                if r == REEL_AVERROR_EOF { store.end(code: 0); return }
                if gate.pumpCancelled { return }
                if r == REEL_AVERROR_EAGAIN { usleep(5_000); continue }
                errors += 1
                state.lock(); pumpErrors += 1; state.unlock()
                if errors > 20 { store.end(code: r); return }
                usleep(5_000)
                continue
            }
            errors = 0
            let index = packet.streamIndex
            guard index >= 0, index < Int(context.pointee.nb_streams), let stream = context.pointee.streams[index] else { continue }
            let type = stream.pointee.codecpar.pointee.codec_type
            guard type == AVMEDIA_TYPE_VIDEO || type == AVMEDIA_TYPE_AUDIO || type == AVMEDIA_TYPE_SUBTITLE else { continue }
            Demuxer.dropImpossibleTimes(packet.pointer, stream.pointee.time_base)
            if jumps {
                let program = av_find_program_from_stream(context, nil, Int32(index))?.pointee.id ?? -1
                let raw = FFmpeg.seconds(packet.pointer.pointee.dts != REEL_AV_NOPTS_VALUE ? packet.pointer.pointee.dts : packet.pointer.pointee.pts, stream.pointee.time_base)
                continuity[program, default: TimelineContinuity()].apply(packet.pointer, timeBase: stream.pointee.time_base, leads: type != AVMEDIA_TYPE_SUBTITLE, afterWait: now - silentUntil < 1)
                if index == anchorStream, let raw, let shift = continuity[program]?.usedSeconds { noteClock(shift: shift, raw: raw) }
            }
            let p = packet.pointer.pointee
            let stamp = p.pts != REEL_AV_NOPTS_VALUE ? p.pts : p.dts
            let time = FFmpeg.seconds(stamp, stream.pointee.time_base).map { $0 - startOffset }
            var anchor = false
            if index == anchorStream, p.flags & AV_PKT_FLAG_KEY != 0, let time {
                anchor = hasVideoAnchor || time >= lastAnchor + 1
                if anchor { lastAnchor = time }
            }
            let payload = p.size > 0 && p.data != nil ? Data(bytes: p.data, count: Int(p.size)) : Data()
            // FLV streams and Ogg radio say only beside the packet that the decoder needs other settings from here on.
            var size = 0
            let settings = av_packet_get_side_data(packet.pointer, AV_PKT_DATA_NEW_EXTRADATA, &size).map { Data(bytes: $0, count: size) }
            // A stream that joined in after the opening has none noted.
            if settings != nil { store.noteFirstSettings(first.indices.contains(index) ? first[index] : Data(), of: Int32(index)) }
            store.append(ShiftRecord(streamIndex: Int32(index), pts: p.pts, dts: p.dts, duration: p.duration, flags: p.flags, payload: payload, time: time, isAnchor: anchor, settings: settings))
        }
    }

    // MARK: Reading

    /// The packet at the cursor, `.failure(EAGAIN)` after 50 ms without one, `.endOfStream` once the source ended and the cursor caught up.
    func next(interrupt: IOInterruptToken) -> Demuxer.ReadResult {
        for _ in 0..<4 {
            state.lock(); let at = cursor; state.unlock()
            switch store.fetch(at, timeout: 0.05, cancelled: { interrupt.isCancelled }) {
            case .record(let record):
                let settings = store.settings(at: at, of: record.streamIndex)
                state.lock()
                if cursor == at { cursor = at + 1 }
                // Told once where they change, and once after a jump, which may have gone over the change in either direction.
                let isNew = settings != nil && (told[record.streamIndex] ?? (jumped ? -2 : -1)) != settings?.seq
                if isNew { told[record.streamIndex] = settings?.seq }
                state.unlock()
                guard let packet = Self.makePacket(record) else { return .failure(-12) }
                if isNew, let bytes = settings?.settings, !bytes.isEmpty, let to = av_packet_new_side_data(packet.pointer, AV_PKT_DATA_NEW_EXTRADATA, bytes.count) {
                    bytes.copyBytes(to: to, count: bytes.count)
                }
                return .packet(packet)
            case .wait:
                return .failure(REEL_AVERROR_EAGAIN)
            case .lost(let first):
                // The place being read was dropped while the player waited (paused for longer than the buffer holds): go to the oldest picture.
                state.lock()
                cursor = Self.cursorAfterLoss(first: first, oldestAnchor: store.oldestAnchor())
                _cursorLost = true
                told = [:]; jumped = true
                cursorLostCount += 1
                state.unlock()
            case .ended(let code):
                return code == 0 ? .endOfStream : .failure(code)
            case .closed:
                return .endOfStream
            }
        }
        return .failure(REEL_AVERROR_EAGAIN)
    }

    /// Where the cursor goes when the packet it waited for is gone: the oldest picture when the buffer moved on (that is `first`), and the picture after it when
    /// the packet could not be read back from disk (the store then names the next picture; going back to the oldest would replay up to the same packet for ever).
    static func cursorAfterLoss(first: Int, oldestAnchor: Int?) -> Int { max(first, oldestAnchor ?? first) }

    /// The engine asks after each tick whether the cursor had to jump (then it restarts its pipeline at the buffer start).
    func takeCursorLost() -> Bool {
        state.lock(); defer { state.unlock() }
        let was = _cursorLost
        _cursorLost = false
        return was
    }

    /// Moves the cursor to the picture at or before `seconds` (the first picture when that is before the buffer, the newest when past it).
    @discardableResult
    func seek(to seconds: Double) -> Bool {
        guard let seq = store.anchor(atOrBefore: seconds) else { return false }
        state.lock(); cursor = seq; _cursorLost = false; told = [:]; jumped = true; state.unlock()
        return true
    }

    func goLive() -> Bool {
        guard let seq = store.newestAnchor() else { return false }
        state.lock(); cursor = seq; told = [:]; jumped = true; state.unlock()
        return true
    }

    var cursorPosition: Int { state.lock(); defer { state.unlock() }; return cursor }

    var cursorTime: Double? { store.time(ofSeq: cursorPosition) }

    private static func makePacket(_ r: ShiftRecord) -> Packet? {
        guard let packet = Packet() else { return nil }
        let p = packet.pointer
        guard av_new_packet(p, Int32(r.payload.count)) >= 0 else { return nil }
        if !r.payload.isEmpty { r.payload.withUnsafeBytes { _ = memcpy(p.pointee.data, $0.baseAddress!, r.payload.count) } }
        p.pointee.stream_index = r.streamIndex
        p.pointee.pts = r.pts
        p.pointee.dts = r.dts
        p.pointee.duration = r.duration
        p.pointee.flags = r.flags
        p.pointee.pos = -1
        return packet
    }
}

extension Demuxer {
    /// A live stream has no length (or is a station, camera or broadcast); a finished file or a stream that knows how long it is can seek by itself.
    static func isShiftCandidate(_ context: UnsafeMutablePointer<AVFormatContext>, session: NetworkSession) -> Bool {
        var hasMedia = false
        for i in 0..<Int(context.pointee.nb_streams) {
            guard let s = context.pointee.streams[i] else { continue }
            let type = s.pointee.codecpar.pointee.codec_type
            if (type == AVMEDIA_TYPE_VIDEO && s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0) || type == AVMEDIA_TYPE_AUDIO { hasMedia = true }
        }
        return hasMedia && (context.pointee.duration <= 0 || session.isLive)
    }

    /// The pump's version of `noteNetworkRead` (the pump has no `self`: it must not keep the demuxer alive).
    static func noteRead(_ session: NetworkSession, context: UnsafeMutablePointer<AVFormatContext>, startOffset: Double, result: Int32, packet: Packet, cancelled: () -> Bool) -> Bool {
        let reconnects = ReconnectLog.take()
        session.noteReconnects(reconnects)
        let giveUp = !session.isInPieces && session.govern(reconnects: reconnects, cancelled: cancelled)
        guard result == 0 else { return giveUp }
        var pts: Double?
        let index = packet.streamIndex
        if packet.pts != REEL_AV_NOPTS_VALUE || packet.dts != REEL_AV_NOPTS_VALUE, index >= 0, index < Int(context.pointee.nb_streams), let s = context.pointee.streams[index] {
            pts = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, s.pointee.time_base).map { $0 - startOffset }
        }
        session.noteRead(bytesRead: context.pointee.pb?.pointee.bytes_read ?? 0, pts: pts, payload: Int(packet.pointer.pointee.size))
        if context.pointee.event_flags & AVFMT_EVENT_FLAG_METADATA_UPDATED != 0 {
            context.pointee.event_flags &= ~AVFMT_EVENT_FLAG_METADATA_UPDATED
            session.setTitle(FFmpeg.dictionaryValue(context.pointee.metadata, "StreamTitle"))
        }
        Demuxer.noteSong(session, in: context, packet: packet)
        return giveUp
    }

    /// The error a read ends with when the connection kept dropping faster than the reconnect limit (AVERROR(EIO): the player may retry, with waits).
    static let connectionGaveUp: Int32 = -5
}
