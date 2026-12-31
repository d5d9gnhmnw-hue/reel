import CFFmpeg
import Darwin
import Foundation

/// A file that is still being written (a recording in progress, a download): read through our own byte source that does not report the end of the
/// file while it keeps growing. libavformat never sees an end-of-file until the writer has been quiet for `quietSeconds` (or the file was cut short or
/// replaced), so a partly written packet at the end is simply a slow read, and the demuxer goes on with whatever format it is.
final class GrowingFileSource: @unchecked Sendable {
    enum Ending: Equatable { case none, quiet, truncated, replaced, vanished }

    private let fd: Int32
    private let path: String
    private let device: dev_t
    private let inode: ino_t
    private let interrupt: IOInterruptToken
    /// The writer counts as finished after this long without a new byte (shorter while the file is being opened).
    var quiet: Double
    /// MP4 and MOV readers take the size known at open for the end of the file and stop there; for them the file has no known size (it can still be read from the start).
    var hidesSize = false
    /// The end of what is written is answered at once, as an end that is not final (looking ahead after a jump must not wait for the writer).
    var neverWaits = false
    /// While the file is opened and during a jump: a place past what is written (an index at the end of a download) is an end for now. Otherwise it is waited for.
    var looksAhead = false
    /// The read itself (a test stands in one that a signal interrupts).
    var readBytes: (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) }
    /// The look at the open file itself (a test stands in a share that does not answer, or sees who asks).
    var lookAt: (Int32, UnsafeMutablePointer<stat>) -> Int32 = { fstat($0, $1) }
    /// One look at a time, so an older answer never comes after a newer one. Held during the look, which a share can keep for long: only the reader and
    /// the look on the side wait for it. `lock` guards the stored values and is never held while the file is asked.
    private let looking = NSLock()
    private var lookIsOnItsWay = false
    private var lookedAt = 0.0
    private let lock = NSLock()
    private var _position: Int64 = 0
    /// The furthest byte ever handed out (a seek back does not lower it).
    private var highWater: Int64 = 0
    private var _size: Int64 = 0
    private var _ending = Ending.none
    private var lastGrowth = Date()
    private var quietSize = Int64.max
    private var _waits = 0
    private var _waitSeconds = 0.0
    private var growthSamples: [(Date, Int64)] = []

    init?(path: String, interrupt: IOInterruptToken, quietSeconds: Double) {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { Darwin.close(fd); return nil }
        self.fd = fd; self.path = path; self.interrupt = interrupt; quiet = quietSeconds
        device = st.st_dev; inode = st.st_ino; _size = Int64(st.st_size)
        // The quiet time counts from the last write: a file finished a while ago is not waited for.
        lastGrowth = min(Date(), Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9))
    }

    deinit { Darwin.close(fd) }

    var ending: Ending { lock.lock(); defer { lock.unlock() }; return _ending }
    var isFinished: Bool { ending != .none }
    var size: Int64 { lock.lock(); defer { lock.unlock() }; return _size }
    /// No new byte for as long as it takes to count the writer as finished (a reader that is not at the end has not noticed yet).
    var isQuiet: Bool { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastGrowth) >= quiet }

    /// The box of an MP4 that begins at `offset`: what it is, and where it ends (nil: its head is not there yet, or it has no length).
    func box(at offset: Int64) -> (kind: String, end: Int64)? {
        var head = [UInt8](repeating: 0, count: 16)
        let n = readBytes(fd, &head, 16, offset)
        guard n >= 8 else { return nil }
        func number(_ bytes: ArraySlice<UInt8>) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
        var length = number(head[0..<4])
        if length == 1, n == 16 { length = number(head[8..<16]) }
        guard length >= 8, length < 1 << 60 else { return nil }
        return (String(decoding: head[4..<8], as: UTF8.self), Int64.saturatingSum(offset, Int64(length)))
    }

    /// Where an MKV or WebM says that it ends. nil for anything else, and for one that is being recorded: its writer cannot know that yet.
    func statedMatroskaEnd() -> Int64? {
        var head = [UInt8](repeating: 0, count: 256)
        let count = readBytes(fd, &head, 256, 0)
        /// The length written at `at`, and how many bytes it takes there.
        func length(_ at: Int) -> (value: Int64, bytes: Int)? {
            guard at < count, head[at] > 0 else { return nil }
            let bytes = head[at].leadingZeroBitCount + 1
            guard at + bytes <= count else { return nil }
            let value = head[at + 1..<at + bytes].reduce(Int64(head[at]) & (1 << (8 - bytes) - 1)) { $0 << 8 | Int64($1) }
            return value == 1 << (7 * bytes) - 1 ? nil : (value, bytes)   // (all ones: not known)
        }
        guard count > 8, Array(head[0..<4]) == [0x1A, 0x45, 0xDF, 0xA3], let first = length(4), first.value < 200 else { return nil }
        let segment = 4 + first.bytes + Int(first.value)
        guard segment + 4 < count, Array(head[segment..<segment + 4]) == [0x18, 0x53, 0x80, 0x67], let whole = length(segment + 4) else { return nil }
        return Int64.saturatingSum(Int64(segment + 4 + whole.bytes), whole.value)
    }
    var position: Int64 { lock.lock(); defer { lock.unlock() }; return _position }
    var waits: Int { lock.lock(); defer { lock.unlock() }; return _waits }
    var waitSeconds: Double { lock.lock(); defer { lock.unlock() }; return _waitSeconds }
    /// Bytes added per second over the last few seconds (0 when it has stopped).
    var growthRate: Double {
        lock.lock(); defer { lock.unlock() }
        guard let first = growthSamples.first, let last = growthSamples.last, last.0 > first.0 else { return 0 }
        return Double(last.1 - first.1) / last.0.timeIntervalSince(first.0)
    }

    /// The size as it was seen last, at once. A look older than a fifth of a second is renewed on the side. For the main thread, which asks at every tick:
    /// a share that stopped answering keeps that look, not the window.
    func lastSeenSize() -> Int64 {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let size = _size
        let due = !lookIsOnItsWay && now - lookedAt > 0.2
        if due { lookIsOnItsWay = true }
        lock.unlock()
        if due {
            DispatchQueue.global(qos: .utility).async { [self] in
                refresh()
                lock.lock(); lookIsOnItsWay = false; lock.unlock()
            }
        }
        return size
    }

    /// Refreshes the known size (and notices a cut-short or replaced file). Cheap on a drive that answers: one fstat and one stat.
    @discardableResult
    func refresh() -> Int64 {
        looking.lock(); defer { looking.unlock() }
        // What had been read when the look began. While it waits for its answer (a share, or its turn on a busy Mac) the writer adds more and the reader reads
        // it: the size it brings is older than that, and nothing was cut.
        lock.lock(); let read = highWater; lock.unlock()
        var st = stat(), current = stat()
        let there = lookAt(fd, &st) == 0
        // A name that is gone (removed while open): the data held stays readable, and counts as finished once it has been read.
        let isAnother = there && stat(path, &current) == 0 && (current.st_ino != inode || current.st_dev != device)
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        lookedAt = ProcessInfo.processInfo.systemUptime
        guard there else { if _ending == .none { _ending = .vanished }; return _size }
        let newSize = Int64(st.st_size)
        if newSize > _size { lastGrowth = now }
        // Only what was there can be missing: a place past the end that was jumped to (an index not written yet) is not.
        if newSize < _size || newSize < read, _ending == .none { _ending = .truncated }
        _size = newSize
        if isAnother, _ending == .none { _ending = .replaced }
        if growthSamples.last.map({ now.timeIntervalSince($0.0) >= 0.5 }) ?? true {
            growthSamples.append((now, newSize))
            if growthSamples.count > 8 { growthSamples.removeFirst() }
        }
        return newSize
    }

    /// Up to `capacity` bytes at the read position. Waits while the file is at its end and still growing; 0 only when the end is final.
    func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        let waitStarted = Date()
        var waited = false
        defer {
            if waited { lock.lock(); _waits += 1; _waitSeconds += Date().timeIntervalSince(waitStarted); lock.unlock() }
        }
        while true {
            if interrupt.isCancelled { return DiscStreamResult.interrupted }
            lock.lock(); let at = _position; lock.unlock()
            let n = readBytes(fd, buffer, capacity, at)
            if n > 0 {
                lock.lock()
                _position = at + Int64(n)
                // The writer was quiet for so long that it counted as finished, and has gone on since: it is waited for again.
                if _ending == .quiet, _position > highWater { _ending = .none }
                highWater = max(highWater, _position)
                lock.unlock()
                return n
            }
            if n < 0 {
                // A signal that interrupted the read is not the end of the file: read again (returning 0 here ended the picture mid-recording).
                if errno == EINTR { continue }
                return -Int(errno)
            }
            // At the end of what is written.
            let size = refresh()
            if size > at { continue }
            lock.lock()
            let ended = _ending != .none
            // (Judged and noted in one hold: a wake that comes between the two must not be overruled by what was seen before it.)
            let fellQuiet = !ended && !neverWaits && !(looksAhead && at > size) && Date().timeIntervalSince(lastGrowth) >= quiet
            if fellQuiet { _ending = .quiet; quietSize = _size }
            lock.unlock()
            if ended || neverWaits || looksAhead && at > size || fellQuiet { return 0 }
            waited = true
            usleep(40_000)
        }
    }

    /// The Mac woke from sleep. The writer could not write meanwhile, so that time is no silence of its own: the quiet time starts again, and a
    /// writer that was counted as finished for it is waited for again. (A writer may need longer than any clock that stood still would give it.)
    func wake() {
        lock.lock(); defer { lock.unlock() }
        lastGrowth = Date()
        if _ending == .quiet { _ending = .none }
    }

    /// The file has grown since its writer was counted as finished (as far as it was last looked at; asks no drive). Bytes behind the last packet of a
    /// finished file, which the reader never takes, do not count.
    var hasGrownSinceItFellQuiet: Bool {
        let size = lastSeenSize()
        lock.lock(); defer { lock.unlock() }
        return _ending == .quiet && size > quietSize
    }

    /// After an end that was only the writer being quiet: if the file has grown since, the end was not final.
    func reviveIfGrown() -> Bool {
        let size = refresh()
        lock.lock(); defer { lock.unlock() }
        guard _ending == .quiet, size > highWater else { return false }
        _ending = .none
        lastGrowth = Date()
        return true
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        let size = refresh()
        if whence & 0x10000 != 0 { return hidesSize ? -1 : size }            // AVSEEK_SIZE
        var target: Int64
        switch whence & ~0x20000 {                           // AVSEEK_FORCE
        case SEEK_SET: target = offset
        case SEEK_CUR: target = Int64.saturatingSum(position, offset)
        case SEEK_END:
            if hidesSize { return -1 }
            target = Int64.saturatingSum(size, offset)
        default: return -1
        }
        target = max(0, target)
        lock.lock(); _position = target; lock.unlock()
        return target
    }
}

private let growingRead: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32 = { opaque, buffer, size in
    guard let opaque, let buffer, size > 0 else { return Int32(truncatingIfNeeded: -22) }
    let source = Unmanaged<GrowingFileSource>.fromOpaque(opaque).takeUnretainedValue()
    let n = source.read(into: buffer, capacity: Int(size))
    if n > 0 { return Int32(n) }
    if n == 0 { return Int32(truncatingIfNeeded: REEL_AVERROR_EOF) }
    return Int32(truncatingIfNeeded: n)
}

private let growingSeek: @convention(c) (UnsafeMutableRawPointer?, Int64, Int32) -> Int64 = { opaque, offset, whence in
    guard let opaque else { return -1 }
    return Unmanaged<GrowingFileSource>.fromOpaque(opaque).takeUnretainedValue().seek(offset: offset, whence: whence)
}

/// What the demuxer needs to follow one growing file: the byte source, the AVIO context on it, and the running estimate of where the file ends.
final class GrowthFollower: @unchecked Sendable {
    /// Local files modified within this many seconds of opening are followed.
    nonisolated(unsafe) static var recentWindow = 15.0
    /// The writer counts as finished after this long without a new byte.
    nonisolated(unsafe) static var quietSeconds = 5.0
    /// While the file is being opened and probed, a pause of this long in the writer is taken as its end (it can still be revived later).
    nonisolated(unsafe) static var openQuietSeconds = 2.0
    nonisolated(unsafe) static var isEnabled = true

    let source: GrowingFileSource
    private let lock = NSLock()
    private var firstTime: Double?
    private var lastEnd = 0.0
    private var lastPosition: Int64 = 0
    private(set) var avio: UnsafeMutablePointer<AVIOContext>?
    private let openedSize: Int64
    private let openedAt = Date()
    /// A download that has its index in front: where in the file each picture is, and its time. (Set once, before the first packet is read.)
    var indexed: [(position: Int64, time: Double)] = []
    /// The length such a file will have.
    var indexedLength = 0.0
    /// An MKV or WebM that is being downloaded: its head was written when it was whole, and says that more is to come.
    private(set) var isPartOfMatroska = false

    /// Whether `url` looks like a file somebody is still writing: a regular file touched in the last `recentWindow` seconds.
    static func looksActive(_ url: URL, now: Date = Date()) -> Bool {
        guard isEnabled, url.isFileURL else { return false }
        var st = stat()
        guard stat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return false }
        let modified = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        return now.timeIntervalSince(modified) < recentWindow && modified.timeIntervalSince(now) < 60
    }

    /// How long a recently modified file is watched before it is taken for one that is still being written.
    nonisolated(unsafe) static var confirmSeconds = 1.2
    /// A writer that is really writing has touched the file within this many seconds (Matroska clusters and fragments arrive about once a second).
    nonisolated(unsafe) static var hotSeconds = 1.5

    /// A file somebody wrote to a moment ago is only followed when it really grows while it is watched for `confirmSeconds`: a file that was just
    /// finished (a fresh download or export) must open at once as the ordinary file it is, with its own length and index. A writer that stays silent
    /// for that long when the file is opened is not followed (the file then plays to its current end, as before).
    static func confirmsGrowth(_ url: URL) -> Bool {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return false }
        let modified = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        // Not touched for a moment: finished (or paused), so no watching and no wait.
        guard Date().timeIntervalSince1970 - modified < hotSeconds else { return false }
        let first = Int64(st.st_size)
        let deadline = Date().addingTimeInterval(confirmSeconds)
        while Date() < deadline {
            usleep(25_000)
            if stat(url.path, &st) == 0, Int64(st.st_size) != first { return true }
        }
        return false
    }

    init?(url: URL, interrupt: IOInterruptToken) {
        guard let source = GrowingFileSource(path: url.path, interrupt: interrupt, quietSeconds: min(Self.quietSeconds, Self.openQuietSeconds)) else { return nil }
        self.source = source
        source.looksAhead = true
        source.hidesSize = ["mp4", "m4v", "mov", "m4a", "3gp", "3g2"].contains(url.pathExtension.lowercased())
        openedSize = source.size
        isPartOfMatroska = source.statedMatroskaEnd().map { $0 > source.size } ?? false
        let bufferSize = 64 * 1024
        guard let memory = av_malloc(bufferSize) else { return nil }
        let opaque = Unmanaged.passUnretained(source).toOpaque()
        guard let context = avio_alloc_context(memory.assumingMemoryBound(to: UInt8.self), Int32(bufferSize), 0, opaque, growingRead, nil, growingSeek) else {
            av_free(memory)
            return nil
        }
        avio = context
    }

    /// The file is open: from here the writer gets the full quiet time.
    func openFinished() { source.quiet = Self.quietSeconds; source.looksAhead = false }

    func releaseAVIO() {
        guard let avio else { return }
        DiscAVIO.free(avio)
        self.avio = nil
    }

    /// A packet came out: how far into the media the reader is, and where in the file.
    func note(end seconds: Double?, start: Double?, bytePosition: Int64) {
        lock.lock(); defer { lock.unlock() }
        if let seconds, seconds.isFinite, seconds >= lastEnd || bytePosition >= lastPosition { lastEnd = max(lastEnd, seconds) }
        if let start, firstTime == nil { firstTime = start }
        lastPosition = max(lastPosition, bytePosition)
    }

    /// What is there now is all there will be: the writer has stopped, or a download is complete. (A download that only pauses is not over: its index knows.)
    var isOver: Bool {
        if let last = indexed.last { return source.lastSeenSize() > last.position }
        return source.isFinished || source.isQuiet
    }

    private var nextBox: Int64 = 0, fragment: Int64?, wholeFragment: Int64 = 0

    /// Whether another fragment of an MP4 begins behind `position` and ends within `size`, so it is written in full. Each box's head is read once, and no
    /// further than it takes. Only for whoever reads the file.
    func hasWholeFragment(behind position: Int64, within size: Int64) -> Bool {
        while wholeFragment <= position, let box = source.box(at: nextBox), box.end <= size {
            if box.kind == "moof" { fragment = nextBox } else if box.kind == "mdat", let fragment { wholeFragment = fragment }
            nextBox = box.end
        }
        return wholeFragment > position
    }

    /// The end of `size` bytes of the file: the end of what has been read, scaled up while the reader is behind the writer.
    private func end(at size: Int64) -> Double {
        if let last = indexed.last {
            guard size <= last.position else { return max(lastEnd, indexedLength) }
            var low = 0, high = indexed.count
            while low < high { let middle = (low + high) / 2; if indexed[middle].position < size { low = middle + 1 } else { high = middle } }
            return max(lastEnd, low > 0 ? indexed[low - 1].time : 0)
        }
        return lastPosition > 0 && lastEnd > 0 && size > lastPosition + 4096 ? lastEnd * Double(size) / Double(lastPosition) : lastEnd
    }

    /// The length of what is written, as far as it is known.
    var writtenLength: Double { let size = source.size; lock.lock(); defer { lock.unlock() }; return end(at: size) }

    /// The timeline: from 0 to the end of what has been read, scaled up to the whole file while the reader is behind the writer. Asked for at every tick of
    /// the clock, so it waits for no drive.
    var timeline: LiveTimeline? {
        let size = source.lastSeenSize()
        // A file that has not grown since it was opened keeps its container's own length and index: the estimate below would only be worse.
        if size == openedSize, !source.isFinished || source.ending == .quiet { return nil }
        lock.lock(); defer { lock.unlock() }
        return LiveTimeline(kind: .growingFile, start: 0, end: end(at: size), isFinished: source.isFinished)
    }

    func summary(playhead: Double) -> String {
        let size = source.size
        var parts = ["\(ShiftText.bytes(size))"]
        switch source.ending {
        case .none:
            let rate = source.growthRate
            parts.append(rate > 1 ? "still growing, +\(ShiftText.bytes(Int64(rate))) a second" : "no new data lately (waiting up to \(Int(Self.quietSeconds)) s)")
        case .quiet: parts.append("stopped growing: playback ends here")
        case .truncated: parts.append("the file was cut shorter: playback ends here")
        case .replaced: parts.append("the file was replaced by another: playback ends here")
        case .vanished: parts.append("the file is gone: playback ends here")
        }
        parts.append(String(format: "caught up with the writer %d× (%.1f s waited)", source.waits, source.waitSeconds))
        parts.append("\(ShiftText.seconds(max(0, (timeline?.end ?? 0) - playhead))) to the end")
        return parts.joined(separator: " · ")
    }
}

extension Demuxer {
    /// Keeps the follower's picture of how far into the media the reader is.
    func noteGrowth(_ growth: GrowthFollower, _ packet: Packet) {
        let index = packet.streamIndex
        guard index >= 0, index < streamCount else { return }
        let tb = timeBase(index)
        let stamp = packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts
        let end = FFmpeg.seconds(stamp == REEL_AV_NOPTS_VALUE ? stamp : stamp &+ max(0, packet.duration), tb).map { $0 - startOffsetSeconds }
        let pos = packet.pointer.pointee.pos >= 0 ? packet.pointer.pointee.pos : growth.source.position
        growth.note(end: end, start: nil, bytePosition: pos)
    }
}

extension Demuxer {
    /// Clears libavformat's memory of having reached the end, so reading goes on into what the writer added.
    static func clearGrowthEOF(_ context: UnsafeMutablePointer<AVFormatContext>) {
        guard let pb = context.pointee.pb else { return }
        pb.pointee.eof_reached = 0
        pb.pointee.error = 0
    }
}
