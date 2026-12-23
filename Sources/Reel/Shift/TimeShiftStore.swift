import Darwin
import Foundation
import os

/// One compressed packet as the time-shift buffer keeps it. FFmpeg-free on purpose, so the storage rules can be tested without a stream.
struct ShiftRecord {
    var streamIndex: Int32
    var pts: Int64
    var dts: Int64
    var duration: Int64
    var flags: Int32
    var payload: Data
    /// Where the packet falls on the playback timeline, in seconds (nil when it carries no timestamp).
    var time: Double?
    /// A picture a viewer can start from (a key picture of the main video stream, or about once a second in a sound-only stream).
    var isAnchor: Bool
    /// The decoder settings that hold from this packet on, when they change here.
    var settings: Data? = nil
}

/// How the store reaches the disk; tests replace it to make the disk fill up.
struct ShiftDiskIO {
    var create: (URL) -> Int32
    var write: (Int32, Data, Int64) -> Bool
    var read: (Int32, Int, Int64) -> Data?
    var close: (Int32) -> Void
    var remove: (URL) -> Void

    static let real = ShiftDiskIO(
        create: { Darwin.open($0.path, O_RDWR | O_CREAT | O_EXCL, 0o600) },
        write: { fd, data, offset in
            var done = 0
            return data.withUnsafeBytes { raw -> Bool in
                while done < data.count {
                    let n = pwrite(fd, raw.baseAddress!.advanced(by: done), data.count - done, offset + Int64(done))
                    if n <= 0 { return false }
                    done += n
                }
                return true
            }
        },
        read: { fd, size, offset in
            var out = Data(count: size)
            var done = 0
            let ok = out.withUnsafeMutableBytes { raw -> Bool in
                while done < size {
                    let n = pread(fd, raw.baseAddress!.advanced(by: done), size - done, offset + Int64(done))
                    if n <= 0 { return false }
                    done += n
                }
                return true
            }
            return ok ? out : nil
        },
        close: { _ = Darwin.close($0) },
        remove: { try? FileManager.default.removeItem(at: $0) })
}

/// What the buffer holds right now: the numbers behind the statistics row and the timeline.
struct ShiftReadout: Equatable {
    var startTime: Double = 0
    var endTime: Double = 0
    var seconds: Double { max(0, endTime - startTime) }
    var bytesHeld: Int64 = 0
    var memoryBytes: Int64 = 0
    var diskBytes: Int64 = 0
    var maxSeconds: Double = 0
    var maxBytes: Int64 = 0
    /// The disk refused a write (full, or the folder vanished): the buffer goes on in memory with a shorter reach.
    var diskFailed = false
    var evictedPackets = 0
    var epochs = 0
    var segments = 0
    var entries = 0
}

/// The packets of a live stream, in arrival order, with a time index. The newest few seconds stay in memory; older packets
/// move to segment files in a private folder; the oldest are dropped when the span or the byte cap is reached (a whole
/// picture group at a time, so the start always begins on a picture a viewer can start from). Thread-safe: one writer (the
/// pump) and any number of readers.
final class TimeShiftStore: @unchecked Sendable {
    private struct Entry {
        var streamIndex: Int32
        var flags: Int32
        var size: Int32
        var segment: Int32          // -1 while the payload is in memory
        var pts: Int64
        var dts: Int64
        var duration: Int64
        var offset: Int64
        var time: Double            // .nan without a timestamp
        var payload: Data?
        var isAnchor: Bool
    }

    private struct Segment {
        var id: Int32
        var fd: Int32
        var url: URL
        var size: Int64 = 0
        var lastSeq: Int = -1
    }

    private let lock = NSCondition()
    private var entries: [Entry] = []
    private var head = 0                 // first live index into entries
    private var compacted = 0            // entries removed from the front of the array (seq = compacted + array index)
    private var anchors: [(seq: Int, time: Double)] = []
    private var anchorHead = 0
    private var spillSeq = 0             // next seq whose payload may move to disk
    private var segments: [Segment] = []
    private var nextSegmentID: Int32 = 1
    private var liveTime = -Double.infinity
    private var heldBytes: Int64 = 0
    private var memBytes: Int64 = 0
    private var diskBytes: Int64 = 0
    private var evicted = 0
    private var epochCount = 0
    private var failed = false
    private var closed = false
    /// Where each stream's decoder settings changed (rare and small: they stay in memory). The first entry of a stream is what it began with.
    private var changes: [Int32: [(seq: Int, settings: Data)]] = [:]
    private(set) var ended = false
    private var endCode: Int32 = 0
    private var folder: URL?
    private let io: ShiftDiskIO
    private let segmentLimit: Int64
    var maxSeconds: Double
    var maxBytes: Int64
    let hotSeconds: Double
    /// Even with a dead disk the buffer keeps this much in memory (it is the whole buffer then).
    let memoryOnlyLimit: Int64

    init(folder: URL?, maxSeconds: Double, maxBytes: Int64, hotSeconds: Double = 8, segmentBytes: Int64 = 8 << 20, memoryOnlyLimit: Int64 = 96 << 20, io: ShiftDiskIO = .real) {
        self.folder = folder
        self.maxSeconds = maxSeconds
        self.maxBytes = maxBytes
        self.hotSeconds = hotSeconds
        self.segmentLimit = max(1, segmentBytes)
        self.memoryOnlyLimit = memoryOnlyLimit
        self.io = io
        failed = folder == nil
        showLocked()
    }

    deinit { removeEverything() }

    // MARK: Writing

    func append(_ record: ShiftRecord) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        if let t = record.time, t.isFinite {
            if record.isAnchor, let last = anchors.last, anchors.count > anchorHead, t < last.time - 2 || t > last.time + 60 {
                dropAllLocked()      // the stream's clock jumped (a restart on the server): the old part cannot be joined to the new one
                epochCount += 1
            }
            // One wild time on a packet that starts nothing is not taken for the live edge: it would age everything else out.
            if record.isAnchor { liveTime = liveTime > t + 60 ? t : max(liveTime, t) }
            else if !liveTime.isFinite || (t > liveTime && t <= liveTime + 60) { liveTime = t }
        }
        let seq = compacted + entries.count
        let size = record.payload.count
        entries.append(Entry(streamIndex: record.streamIndex, flags: record.flags, size: Int32(clamping: size), segment: -1, pts: record.pts, dts: record.dts,
                             duration: record.duration, offset: 0, time: record.time ?? .nan, payload: record.payload, isAnchor: record.isAnchor))
        heldBytes += Int64(size); memBytes += Int64(size)
        if record.isAnchor, let t = record.time { anchors.append((seq, t)) }
        if let settings = record.settings {
            var all = changes[record.streamIndex] ?? []
            all.append((seq, settings))
            while all.count > 1, all[1].seq <= compacted + head { all.removeFirst() }   // nothing before it is held any more
            changes[record.streamIndex] = all
        }
        spillLocked()
        evictLocked()
        showLocked()
        lock.broadcast()
    }

    /// The source ended (code 0) or failed for good; readers get this once they reach the end.
    func end(code: Int32) {
        lock.lock(); ended = true; endCode = code; lock.broadcast(); lock.unlock()
    }

    // MARK: Reading

    struct Position: Equatable { var seq: Int }

    /// The first and the next-to-be-written position.
    var bounds: (first: Int, end: Int) {
        lock.lock(); defer { lock.unlock() }
        return (compacted + head, compacted + entries.count)
    }

    /// Reads the packet at `seq`, waiting up to `timeout` for it to arrive. `.lost` when it was dropped, `.ended` at the end.
    enum Fetch { case record(ShiftRecord), wait, lost(first: Int), ended(code: Int32), closed }

    func fetch(_ seq: Int, timeout: TimeInterval, cancelled: () -> Bool = { false }) -> Fetch {
        lock.lock(); defer { lock.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            if closed { return .closed }
            let first = compacted + head
            if seq < first { return .lost(first: first) }
            let index = seq - compacted
            if index < entries.count {
                guard let record = loadLocked(index) else {
                    // The payload could not be read back (the file vanished): the packet is gone; the reader resumes at the next picture it can start from.
                    let next = anchors[anchorHead...].first(where: { $0.seq > seq })?.seq ?? (seq + 1)
                    return .lost(first: next)
                }
                return .record(record)
            }
            if ended { return .ended(code: endCode) }
            if cancelled() || timeout <= 0 || !lock.wait(until: deadline) { return .wait }
        }
    }

    /// What stream `index` begins with, for the settings of its packets before the first change.
    func noteFirstSettings(_ settings: Data, of index: Int32) {
        lock.lock(); defer { lock.unlock() }
        if changes[index] == nil { changes[index] = [(-1, settings)] }
    }

    /// The settings that hold at `seq` when the stream ever changed them, and where they began.
    func settings(at seq: Int, of index: Int32) -> (seq: Int, settings: Data)? {
        lock.lock(); defer { lock.unlock() }
        guard let all = changes[index] else { return nil }
        return all.last { $0.seq <= seq }
    }

    /// The anchor at or before `time`; the first anchor when `time` is before the buffer; the last when it is past the live edge.
    func anchor(atOrBefore time: Double) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard anchors.count > anchorHead else { return nil }
        var lo = anchorHead, hi = anchors.count - 1, best = anchorHead
        while lo <= hi {
            let mid = (lo + hi) / 2
            if anchors[mid].time <= time { best = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return anchors[best].seq
    }

    func newestAnchor() -> Int? {
        lock.lock(); defer { lock.unlock() }
        return anchors.count > anchorHead ? anchors.last!.seq : nil
    }

    func oldestAnchor() -> Int? {
        lock.lock(); defer { lock.unlock() }
        return anchors.count > anchorHead ? anchors[anchorHead].seq : nil
    }

    func time(ofSeq seq: Int) -> Double? {
        lock.lock(); defer { lock.unlock() }
        let index = seq - compacted
        guard index >= head, index < entries.count, entries[index].time.isFinite else { return nil }
        return entries[index].time
    }

    /// The numbers as of the last packet. Has a lock of its own: the window asks on every tick of the clock, and `lock` is held while a slow disk takes a packet.
    func readout() -> ShiftReadout { shown.withLock { $0 } }
    private let shown = OSAllocatedUnfairLock(initialState: ShiftReadout())

    private func showLocked() {
        let r = measureLocked()
        shown.withLock { $0 = r }
    }

    private func measureLocked() -> ShiftReadout {
        var r = ShiftReadout()
        r.startTime = anchors.count > anchorHead ? anchors[anchorHead].time : 0
        r.endTime = liveTime.isFinite ? liveTime : r.startTime
        r.bytesHeld = heldBytes; r.memoryBytes = memBytes; r.diskBytes = diskBytes
        r.maxSeconds = maxSeconds; r.maxBytes = maxBytes
        r.diskFailed = diskFailedWithFolder
        r.evictedPackets = evicted; r.epochs = epochCount
        r.segments = segments.count; r.entries = entries.count - head
        return r
    }
    private var diskFailedWithFolder = false

    // MARK: Closing

    /// Stops the store and deletes its folder. Readers waiting wake up with `.closed`.
    func close() {
        lock.lock()
        closed = true
        lock.broadcast()
        removeEverythingLocked()
        lock.unlock()
    }

    private func removeEverything() { lock.lock(); removeEverythingLocked(); lock.unlock() }

    private func removeEverythingLocked() {
        for s in segments { io.close(s.fd) }
        segments.removeAll()
        if let folder { io.remove(folder) }
        folder = nil
        entries.removeAll(); head = 0; anchors.removeAll(); anchorHead = 0
        heldBytes = 0; memBytes = 0; diskBytes = 0
        showLocked()
    }

    // MARK: Internals (lock held)

    private func loadLocked(_ index: Int) -> ShiftRecord? {
        let e = entries[index]
        var data: Data
        if let payload = e.payload {
            data = payload
        } else {
            guard let s = segments.first(where: { $0.id == e.segment }), let d = io.read(s.fd, Int(e.size), e.offset) else { return nil }
            data = d
        }
        return ShiftRecord(streamIndex: e.streamIndex, pts: e.pts, dts: e.dts, duration: e.duration, flags: e.flags, payload: data,
                           time: e.time.isFinite ? e.time : nil, isAnchor: e.isAnchor)
    }

    /// Moves payloads older than the hot window to disk (or, with no usable disk, leaves them in memory).
    private func spillLocked() {
        guard !failed, folder != nil, liveTime.isFinite else { return }
        let limit = liveTime - hotSeconds
        while spillSeq - compacted < entries.count {
            let index = spillSeq - compacted
            if index < head { spillSeq = compacted + head; continue }
            let e = entries[index]
            if e.time.isFinite, e.time > limit { break }
            guard let payload = e.payload else { spillSeq += 1; continue }
            if !writeToDiskLocked(payload, index: index) { break }
            spillSeq += 1
        }
    }

    private func currentSegmentLocked(adding size: Int) -> Int? {
        if let last = segments.last, last.size + Int64(size) <= segmentLimit || last.size == 0 { return segments.count - 1 }
        guard let folder else { return nil }
        let id = nextSegmentID
        let url = folder.appendingPathComponent(String(format: "seg-%06d.bin", id))
        let fd = io.create(url)
        guard fd >= 0 else { return nil }
        nextSegmentID += 1
        segments.append(Segment(id: id, fd: fd, url: url))
        return segments.count - 1
    }

    private func writeToDiskLocked(_ payload: Data, index: Int) -> Bool {
        guard let si = currentSegmentLocked(adding: payload.count) else { failDiskLocked(); return false }
        let offset = segments[si].size
        guard io.write(segments[si].fd, payload, offset) else { failDiskLocked(); return false }
        segments[si].size += Int64(payload.count)
        segments[si].lastSeq = compacted + index
        entries[index].segment = segments[si].id
        entries[index].offset = offset
        entries[index].payload = nil
        memBytes -= Int64(payload.count); diskBytes += Int64(payload.count)
        return true
    }

    /// The disk is full or gone: what is already on it stays readable, new packets stay in memory, and the span shrinks to fit.
    private func failDiskLocked() {
        failed = true
        diskFailedWithFolder = true
    }

    private func evictLocked() {
        let byteCap = failed ? min(maxBytes, memoryOnlyLimit + diskBytes) : maxBytes
        while anchors.count - anchorHead > 1 {
            let second = anchors[anchorHead + 1]
            let tooOld = liveTime - second.time >= maxSeconds
            let tooBig = heldBytes > byteCap
            if !tooOld && !tooBig { break }
            dropFrontLocked(untilSeq: second.seq)
            anchorHead += 1
        }
        // One enormous group that alone exceeds twice the cap (a stream that never sends a key picture): start over from the next anchor.
        if heldBytes > max(byteCap, 1) * 2, anchors.count - anchorHead <= 1 {
            dropAllLocked()
        }
        if anchorHead > 4096, anchorHead > anchors.count / 2 { anchors.removeFirst(anchorHead); anchorHead = 0 }
        if head > 8192, head > entries.count / 2 {
            entries.removeFirst(head); compacted += head; head = 0
        }
        // Segment files wholly behind the first packet are deleted.
        let first = compacted + head
        while let s = segments.first, s.lastSeq >= 0, s.lastSeq < first {
            io.close(s.fd); io.remove(s.url)
            segments.removeFirst()
        }
    }

    private func dropFrontLocked(untilSeq seq: Int) {
        let target = seq - compacted
        while head < min(target, entries.count) {
            let e = entries[head]
            heldBytes -= Int64(e.size)
            if e.payload != nil { memBytes -= Int64(e.size) } else { diskBytes -= Int64(e.size) }
            entries[head].payload = nil
            head += 1
            evicted += 1
        }
        if spillSeq < compacted + head { spillSeq = compacted + head }
    }

    private func dropAllLocked() {
        dropFrontLocked(untilSeq: compacted + entries.count)
        anchorHead = anchors.count
        liveTime = -.infinity
        for s in segments { io.close(s.fd); io.remove(s.url) }
        segments.removeAll()
    }
}
