import CFFmpeg
import Darwin
import Foundation

/// Where the clock of a local MPEG transport or program stream jumps: a recording with the ads cut out, several files joined into one, or a
/// 33-bit counter that was reset. The file's own clock references (PCR, SCR) are read in order and cut into stretches that each run on
/// without a jump; the stretches are laid end to end, so picture, sound and subtitles share one timeline that only goes forward.
///
/// The position of a packet in the file says which stretch it belongs to, so a straight read, a seek and a second reader of the same file all
/// agree. A file without a jump is one stretch, and nothing about it is changed. Small files are read through at once; larger ones in the
/// background, and whoever is ahead of that pass reads up to where they are first.
final class TimelineMap: @unchecked Sendable {
    enum Kind { case transport, program }

    /// One stretch of the file whose clock runs on. Times are seconds; `start` is where it begins on the joined timeline, counted from
    /// the first clock reference of the file.
    struct Stretch: Equatable, Codable {
        var byte: Int64
        var raw: Double
        var lastRaw: Double
        var lastByte: Int64
        var start: Double
        /// The first and the latest presentation timestamp of picture or sound in this stretch: the parts are joined on these.
        var firstPTS: Double?
        var endPTS: Double?
        /// The packet numbers its clock references come under (a transport stream has one clock per channel).
        var clocks = [0]
        var clockLength: Double { max(0, TimelineMap.near(lastRaw - raw)) }
        /// Where its timestamps begin, and how long it runs.
        var first: Double { firstPTS ?? raw }
        var length: Double { firstPTS.flatMap { f in endPTS.map { max(0, TimelineMap.near($0 - f)) } } ?? clockLength }

        mutating func note(pts: Double) {
            guard let first = firstPTS, let end = endPTS else { firstPTS = pts; endPTS = pts + TimelineMap.frame; return }
            if TimelineMap.near(pts - first) < 0 { firstPTS = pts }
            if TimelineMap.near(pts + TimelineMap.frame - end) > 0 { endPTS = pts + TimelineMap.frame }
        }
    }

    /// What one picture or sound packet lasts, roughly: the gap left at a join.
    static let frame = 0.034

    /// A clock reference counts 90 kHz ticks in 33 bits.
    static let wrap = Double(1 << 33) / 90_000
    /// A step bigger than this is a jump (the limits the recorder uses).
    static let backwardLimit = 3.0
    static let forwardLimit = 9.0
    /// The difference of two clock values, taking the counter's wrap into account.
    static func near(_ d: Double) -> Double { d - wrap * (d / wrap).rounded() }

    /// Files up to this size are read through when they are opened.
    nonisolated(unsafe) static var synchronousLimit: Int64 = 8 << 20

    private let path: String
    private let kind: Kind
    /// Held by whoever reads on; `lock` guards only what was found and is never held while the drive is read.
    private let scanLock = NSLock()
    private let lock = NSLock()
    private var readThrough = false
    /// The whole file has been read once (a file still being written may have grown since).
    var wasReadThrough: Bool { lock.lock(); defer { lock.unlock() }; return readThrough }
    private var stretches: [Stretch] = []
    private var scanned: Int64 = 0
    private var finished = false
    private var size: Int64
    private var packetSize = 0
    private var clockPID = -1
    private var clockByte: Int64 = 0
    private var suspect: Stretch?
    /// The other clocks of a transport stream: those seen beside the followed one (another channel in the same recording), those seen since
    /// it came last, and what the first of these says about its own part.
    private var beside: Set<Int> = []
    private var others: Set<Int> = []
    private var rival: Stretch?
    /// The packets of every stream are counted (0 to 15). A cut or a join breaks the count; a pause does not. `countedAt` is where the latest of each began.
    private var counters = [UInt8](repeating: 0xFF, count: 8192)
    private var countedAt = [Int64](repeating: -1, count: 8192)
    private var brokeSinceClock = false
    /// The latest presentation time of sound in the last stretch.
    private var soundEnd: Double?
    /// Parts after a forward jump that are not judged yet, in order. Every packet follows, but the sound has said nothing since: a muxer may write several
    /// pictures after a pause before the sound of the pause.
    private var waiting: [Stretch] = []
    /// What the sound after such a jump says: true when it goes on where it was, false when it jumped as well, nil when none has come.
    private var soundGoesOn: Bool?
    /// How far the clock runs on while the sound is waited for. (FFmpeg holds a stream back for 10 seconds.)
    private static let soundWait = 30.0
    /// When the size of a file read through was looked at last (a recording grows).
    private var lookedAt = 0.0
    private var owners = 0
    private var scanning = false
    private var handlers: [@Sendable () -> Void] = []

    // MARK: Sharing

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: (inode: UInt64, modified: Int, size: Int64, map: TimelineMap)] = [:]
    nonisolated(unsafe) private static var recent: [String] = []

    /// The map of this file, shared by every reader of it. Balanced by `release()`.
    static func shared(for url: URL, kind: Kind) -> TimelineMap? {
        var status = stat()
        guard stat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        registryLock.lock(); defer { registryLock.unlock() }
        let path = url.path
        let map: TimelineMap
        let now = (inode: UInt64(status.st_ino), modified: status.st_mtimespec.tv_sec, size: Int64(status.st_size))
        // The same file, or the same file longer (still being written). Anything else is another file.
        if let known = registry[path], known.inode == now.inode, now.size > known.size || (now.size == known.size && now.modified == known.modified) {
            map = known.map
            map.grow(to: now.size)
        } else {
            map = TimelineMap(path: path, kind: kind, size: now.size)
            map.recall(inode: now.inode, modified: now.modified)
        }
        registry[path] = (now.inode, now.modified, now.size, map)
        recent.removeAll { $0 == path }
        recent.append(path)
        while recent.count > 8 { registry[recent.removeFirst()] = nil }
        map.retain()
        return map
    }

    init(path: String, kind: Kind, size: Int64) {
        self.path = path
        self.kind = kind
        self.size = size
    }

    private func grow(to newSize: Int64) {
        lock.lock(); defer { lock.unlock() }
        if newSize > size { size = newSize; finished = false }
    }

    private func retain() { lock.lock(); owners += 1; lock.unlock() }

    /// The last reader letting go stops the background pass (what it found is kept).
    func release() {
        lock.lock()
        owners -= 1
        let last = owners <= 0
        if last { handlers = [] }
        let keeps = last && finished && stretches.count > 1 && !isKept
        lock.unlock()
        if keeps { DispatchQueue.global(qos: .utility).async { [self] in keep() } }
    }

    // MARK: Between launches

    /// What is remembered of a joined file, so that its length and a saved place in it hold as soon as it is opened again, and it is read
    /// through once only. The file is known by its number, size and date; its name is not written down.
    private struct Kept: Codable {
        var inode: UInt64
        var size: Int64
        var modified: Int
        var packetSize: Int
        var parts: [Stretch]
    }
    /// (The files kept under "joinedFiles" up to 1.1.0 and "joinedFiles2" up to 2.0.3 are read once more: some with long pauses were measured wrong.)
    private static let keptKey = "joinedFiles3"
    private static let keptLock = NSLock()
    /// The map as it stands is in the store.
    private var isKept = false

    private static var keptFiles: [Kept] {
        StateIsolation.defaults.data(forKey: keptKey).flatMap { try? JSONDecoder().decode([Kept].self, from: $0) } ?? []
    }

    private func recall(inode: UInt64, modified: Int) {
        guard let known = Self.keptLock.withLock({ Self.keptFiles.last { $0.inode == inode && $0.size == size && $0.modified == modified } }), known.parts.count > 1 else { return }
        stretches = known.parts
        packetSize = known.packetSize
        scanned = size
        finished = true
        readThrough = true
        isKept = true
    }

    private func keep() {
        var status = stat()
        guard stat(path, &status) == 0 else { return }
        lock.lock()
        let kept = Kept(inode: UInt64(status.st_ino), size: size, modified: status.st_mtimespec.tv_sec, packetSize: packetSize, parts: stretches)
        let ready = finished && size == Int64(status.st_size) && kept.parts.count > 1 && kept.parts.count <= 500
        if ready { isKept = true }
        lock.unlock()
        guard ready else { return }
        Self.keptLock.withLock {
            var all = Self.keptFiles.filter { $0.inode != kept.inode }
            all.append(kept)
            while all.count > 200 || all.reduce(0, { $0 + $1.parts.count }) > 2000 { all.removeFirst() }
            if let data = try? JSONEncoder().encode(all) { StateIsolation.defaults.set(data, forKey: Self.keptKey) }
        }
    }

    // MARK: Reading the file

    /// Reads the file through: at once when it is small, otherwise (and when `aside` says so) on a background queue.
    func start(aside: Bool = false) {
        lock.lock()
        let small = !aside && size <= Self.synchronousLimit
        let begin = !finished && !scanning
        if begin, !small { scanning = true }
        lock.unlock()
        guard begin else { return }
        if small { scan(upTo: .max); return }
        DispatchQueue.global(qos: .utility).async { [self] in
            var owed = 0.0
            while true {
                lock.lock()
                let stop = finished || owners <= 0
                if stop { scanning = false }
                lock.unlock()
                if stop { return }
                let began = Date()
                guard advance() else { lock.lock(); scanning = false; lock.unlock(); return }
                // At most about half of the drive's time, in pauses long enough for the timer to keep them.
                owed += Date().timeIntervalSince(began)
                if owed > 0.05 { Thread.sleep(forTimeInterval: min(1, owed)); owed = 0 }
            }
        }
    }

    /// Calls `body` (from a background thread) when the whole file has been read; at once when it already has been.
    func whenFinished(_ body: @escaping @Sendable () -> Void) {
        lock.lock()
        let now = readThrough
        if !now { handlers.append(body) }
        lock.unlock()
        if now { body() }
    }

    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    var all: [Stretch] { lock.lock(); defer { lock.unlock() }; return stretches }
    var isJoined: Bool { lock.lock(); defer { lock.unlock() }; return stretches.count > 1 }

    /// Reads on until `byte` has been seen (or the file ends).
    func scan(upTo byte: Int64, until cancelled: () -> Bool = { false }) {
        while !cancelled() {
            lock.lock(); let enough = finished || scanned >= byte; lock.unlock()
            if enough || !advance() { return }
        }
    }

    private static let chunk = 1 << 20

    /// Tests only: called before every read of the file (a slow drive, or to see who reads).
    nonisolated(unsafe) static var beforeRead: (@Sendable () -> Void)?

    private func read(at offset: Int64, count: Int) -> [UInt8] {
        Self.beforeRead?()
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: count)
        let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        return n > 0 ? Array(bytes.prefix(n)) : []
    }

    /// One chunk further. False when nothing could be read (the drive went away).
    private func advance() -> Bool {
        scanLock.lock(); defer { scanLock.unlock() }
        lock.lock(); let at = scanned, length = size, over = finished; lock.unlock()
        if over { return true }
        let bytes = read(at: at, count: Self.chunk)
        lock.lock()
        var used = 0
        clockReferences(in: bytes, base: at, packetSize: &packetSize, used: &used, counted: { count(pid: $0, $1, marked: $2, at: $3, in: bytes, base: at) }, stamp: { note(pts: $0, sound: $1) }) { clock($0, pid: $1, at: $2) }
        scanned = at + Int64(used)
        isKept = false
        var done: [@Sendable () -> Void] = []
        if at + Int64(bytes.count) >= length { judge(); finished = true; readThrough = true; done = handlers; handlers = [] }
        let moved = used > 0 || finished
        let joined = finished && stretches.count > 1
        lock.unlock()
        if joined, !Self.isBeingWritten(path) { keep() }
        done.forEach { $0() }
        return moved
    }

    /// Changed in the last ten seconds: what is known of it is kept when it is closed.
    private static func isBeingWritten(_ path: String) -> Bool {
        var status = stat()
        return stat(path, &status) == 0 && time(nil) - status.st_mtimespec.tv_sec < 10
    }

    /// Calls `found` with each clock reference (seconds), the packet number it comes under, and the byte its packet starts at; `counted` with every packet
    /// that has contents, its count, whether the file itself marks a break there, and where it is in `b`. `stamp` gets every
    /// presentation time and whether it is sound's. `used` is how much was looked at completely.
    private func clockReferences(in b: [UInt8], base: Int64, packetSize: inout Int, used: inout Int, counted: (Int, UInt8?, Bool, Int) -> Void = { _, _, _, _ in },
                                 stamp: (Double, Bool) -> Void = { _, _ in }, found: (Double, Int, Int64) -> Void) {
        var i = 0
        switch kind {
        case .transport:
            if packetSize == 0 {
                for candidate in [188, 192] where packetSize == 0 {
                    for start in 0..<min(candidate, max(0, b.count - candidate * 4)) where (0..<4).allSatisfy({ b[start + $0 * candidate] == 0x47 }) {
                        packetSize = candidate
                        break
                    }
                }
                if packetSize == 0 { used = b.count; return }
            }
            let step = packetSize
            while i + 188 <= b.count {
                // Between files, or after damage: look for the next place where two packets follow each other.
                guard b[i] == 0x47, i + step >= b.count || b[i + step] == 0x47 || b[i + 3] & 0x30 != 0 else { i += 1; continue }
                let pid = Int(b[i + 1] & 0x1F) << 8 | Int(b[i + 2])
                let extra = b[i + 3] & 0x20 != 0
                if pid != 0x1FFF { counted(pid, b[i + 3] & 0x10 != 0 ? b[i + 3] & 0x0F : nil, extra && b[i + 4] >= 1 && b[i + 5] & 0x80 != 0, i) }
                if extra, b[i + 4] >= 7, b[i + 5] & 0x10 != 0 {
                    let pcr = UInt64(b[i + 6]) << 25 | UInt64(b[i + 7]) << 17 | UInt64(b[i + 8]) << 9 | UInt64(b[i + 9]) << 1 | UInt64(b[i + 10]) >> 7
                    found(Double(pcr) / 90_000, pid, base + Int64(i - (step == 192 ? 4 : 0)))
                }
                // The start of a picture or sound packet: its presentation time.
                if b[i + 1] & 0x40 != 0, b[i + 3] & 0x10 != 0 {
                    let payload = i + 4 + (b[i + 3] & 0x20 != 0 ? 1 + Int(b[i + 4]) : 0)
                    if payload + 14 <= i + 188, b[payload] == 0, b[payload + 1] == 0, b[payload + 2] == 1, let pts = Self.pts(b, at: payload) { stamp(pts, b[payload + 3] < 0xE0) }
                }
                i += step
            }
        case .program:
            while i + 14 <= b.count {
                guard b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 else { i += 1; continue }
                if let pts = Self.pts(b, at: i) { stamp(pts, b[i + 3] < 0xE0); i += 14; continue }
                guard b[i + 3] == 0xBA else { i += 1; continue }
                let (p, q, r, s, t) = (UInt64(b[i + 4]), UInt64(b[i + 5]), UInt64(b[i + 6]), UInt64(b[i + 7]), UInt64(b[i + 8]))
                if p & 0xC0 == 0x40 {          // MPEG-2
                    let scr = (p >> 3 & 7) << 30 | (p & 3) << 28 | q << 20 | (r >> 3) << 15 | (r & 3) << 13 | s << 5 | t >> 3
                    found(Double(scr) / 90_000, 0, base + Int64(i))
                } else if p & 0xF0 == 0x20 {   // MPEG-1
                    let scr = (p >> 1 & 7) << 30 | q << 22 | (r >> 1) << 15 | s << 7 | t >> 1
                    found(Double(scr) / 90_000, 0, base + Int64(i))
                }
                i += 10
            }
        }
        used = min(i, b.count)
    }

    /// The presentation time in the header of a picture or sound packet (MPEG-2 form) at `i`, nil when there is none there.
    private static func pts(_ b: [UInt8], at i: Int) -> Double? {
        let id = b[i + 3]
        guard (0xC0...0xEF).contains(id) || id == 0xBD, b[i + 6] & 0xC0 == 0x80, b[i + 7] & 0x80 != 0 else { return nil }
        let p = i + 9
        let ticks = UInt64(b[p] >> 1 & 7) << 30 | UInt64(b[p + 1]) << 22 | UInt64(b[p + 2] >> 1) << 15 | UInt64(b[p + 3]) << 7 | UInt64(b[p + 4] >> 1)
        return Double(ticks) / 90_000
    }

    private func count(pid: Int, _ number: UInt8?, marked: Bool, at i: Int, in b: [UInt8], base: Int64) {
        if marked { brokeSinceClock = true }
        guard let number else { return }
        let last = counters[pid]
        if last == number {
            // Sent twice (only its clock reference may differ), or a table that is the same every time. Anything else is sixteen packets further on.
            let before = Int(countedAt[pid] - base)
            if before >= 0, b[before + 12..<before + 188] != b[i + 12..<i + 188] { brokeSinceClock = true }
        } else if last != 0xFF, number != (last + 1) & 0x0F {
            brokeSinceClock = true
        }
        counters[pid] = number
        countedAt[pid] = base + Int64(i)
    }

    /// A presentation time belongs to a stretch when it is near the clock there, or follows what the stretch has so far (sound that goes on
    /// while the picture, and the clock with it, stands still).
    private func note(pts: Double, sound: Bool = false) {
        func near(_ clock: Double) -> Bool { (-1.0...10.0).contains(Self.near(pts - clock)) }
        if let r = rival, near(r.lastRaw) { rival?.note(pts: pts); return }
        func within(_ s: Stretch) -> Bool { (-1.0...10.0 + max(0, Self.near(s.lastRaw - s.raw))).contains(Self.near(pts - s.raw)) }
        let jumped = suspect.map(within) ?? false, part = jumped ? nil : waiting.lastIndex(where: within)
        if sound, suspect != nil || !waiting.isEmpty {
            if let end = soundEnd, (-1.0...Self.backwardLimit).contains(Self.near(pts - end)) {
                if soundGoesOn == nil { soundGoesOn = true }
                soundEnd = pts
                // The last picture may stand for minutes: all of its sound belongs to it (also sound that came back after a gap).
                if !jumped, part == nil, let last = waiting.last, Self.near(pts - last.raw) > 0 { waiting[waiting.count - 1].note(pts: pts); return }
            } else if jumped || part != nil {
                soundGoesOn = false
                if part != nil { soundEnd = pts }
            }
        }
        if jumped { suspect?.note(pts: pts); return }
        if let part { waiting[part].note(pts: pts); return }
        guard let current = stretches.last else { return }
        let follows = current.endPTS.map { (-1.0...Self.backwardLimit).contains(Self.near(pts - $0)) } ?? false
        guard near(current.lastRaw) || follows else { return }
        stretches[stretches.count - 1].note(pts: pts)
        if sound { soundEnd = pts }
    }

    /// The next clock reference in file order. One clock is followed. Another that is seen beside it belongs to another channel of the recording and says
    /// nothing; one that comes only after it has stopped for good is a part joined on, from the first of its references.
    private func clock(_ raw: Double, pid: Int, at byte: Int64) {
        if clockPID < 0 { clockPID = pid }
        if pid == clockPID {
            clockByte = byte
            beside.formUnion(others)
            others = []
            let dropped = rival
            rival = nil
            note(raw, at: byte)
            if let first = dropped?.firstPTS { note(pts: first) }
            if let end = dropped?.endPTS { note(pts: end - Self.frame) }
            return
        }
        guard !beside.contains(pid) else { return }
        others.insert(pid)
        if var r = rival {
            if r.clocks == [pid], (0...Self.forwardLimit).contains(Self.near(raw - r.lastRaw)) { r.lastRaw = raw; r.lastByte = byte; rival = r }
        } else {
            rival = Stretch(byte: byte, raw: raw, lastRaw: raw, lastByte: byte, start: 0, clocks: [pid])
        }
        guard byte - clockByte > 4 << 20, var next = rival else { return }
        judge()
        guard let current = stretches.last else { return }
        clockPID = next.clocks[0]
        clockByte = byte
        rival = nil
        suspect = nil
        others = []
        brokeSinceClock = false
        soundEnd = nil
        let step = Self.near(next.raw - current.lastRaw)
        if step >= -Self.backwardLimit, step <= Self.forwardLimit {
            // The same clock under another number.
            stretches[stretches.count - 1].clocks.append(clockPID)
            goOn(to: next)
        } else {
            next.start = current.start + current.length
            stretches.append(next)
        }
    }

    /// The last stretch runs on to where `later` has come.
    private func goOn(to later: Stretch) {
        let k = stretches.count - 1
        stretches[k].lastRaw = later.lastRaw
        stretches[k].lastByte = later.lastByte
        if let end = later.endPTS { stretches[k].note(pts: end - Self.frame) }
    }

    /// The next reference of the followed clock. A jump counts once the reference after it agrees: a single damaged value is ignored.
    private func note(_ raw: Double, at byte: Int64) {
        guard let current = stretches.last else {
            stretches = [Stretch(byte: 0, raw: raw, lastRaw: raw, lastByte: byte, start: 0, clocks: [clockPID])]
            return
        }
        let step = Self.near(raw - (waiting.last ?? current).lastRaw)
        let runsOn = step >= -Self.backwardLimit && step <= Self.forwardLimit
        if runsOn {
            suspect = nil
            if let first = waiting.first {
                if step > 0 { waiting[waiting.count - 1].lastRaw = raw; waiting[waiting.count - 1].lastByte = byte }
                let heard = soundGoesOn != nil || brokeSinceClock
                if heard ? soundGoesOn == false || brokeSinceClock || Self.near(raw - first.raw) >= 1 : Self.near(raw - first.raw) >= Self.soundWait { judge() }
                return
            }
            soundGoesOn = nil
            brokeSinceClock = false
            if step > 0 { stretches[stretches.count - 1].lastRaw = raw; stretches[stretches.count - 1].lastByte = byte }
            return
        }
        guard var s = suspect, (0...Self.forwardLimit).contains(Self.near(raw - s.lastRaw)) else {
            suspect = Stretch(byte: byte, raw: raw, lastRaw: raw, lastByte: byte, start: 0, clocks: [clockPID])
            if waiting.isEmpty { soundGoesOn = nil }
            return
        }
        suspect = nil
        s.lastRaw = raw
        s.lastByte = byte
        if let first = waiting.first {
            // One pause after another, and still no sound.
            if step > 0, soundGoesOn == nil, !brokeSinceClock, Self.near(raw - first.raw) < Self.soundWait { waiting.append(s); return }
            // The break may be the one of this jump: the parts before it are judged by what was heard, this one by the packets.
            let broke = brokeSinceClock
            brokeSinceClock = false
            judge()
            brokeSinceClock = broke
        }
        judge(s, at: raw)
    }

    /// A part whose clock has jumped, seen twice.
    private func judge(_ s: Stretch, at raw: Double) {
        guard let current = stretches.last else { return }
        // A pause of the picture (slides, a camera that waits): the clock is written with the pictures only, so it steps forward by the length of the pause.
        // The sound that ran on up to there says so. Sound that was there up to the jump and has nothing for the time between says that a piece is missing. Without
        // sound the packets decide, which are counted without a break in a pause. After a cut the count of one stream goes on by chance once in sixteen times,
        // so every stream that comes within a second is heard first.
        let soundRanOn = ranOn(to: s)
        let isForward = Self.near(s.raw - current.lastRaw) > 0
        let soundStopped = soundGoesOn != true && (soundEnd.map { (-1.0...Self.backwardLimit).contains(Self.near($0 - current.lastRaw)) } ?? false)
        let countRanOn = kind == .transport && !soundStopped && !brokeSinceClock
        if isForward, !soundRanOn, countRanOn, Self.near(raw - s.raw) < 1 { suspect = s; return }
        // Pictures alone since the jump, and nothing is broken: the sound that comes next decides.
        if isForward, !soundRanOn, kind == .transport, soundStopped, !brokeSinceClock, soundGoesOn == nil { waiting = [s]; return }
        let paused = isForward && (soundRanOn || countRanOn)
        brokeSinceClock = false
        soundGoesOn = nil
        if paused { goOn(to: s) } else { join(s) }
    }

    private func ranOn(to s: Stretch) -> Bool { stretches.last?.endPTS.map { (-Self.backwardLimit...10).contains(Self.near($0 - s.raw)) } ?? false }

    /// The parts that waited for the sound: it went on (pauses), it jumped as well, or it has not come (a piece is missing at the first jump).
    private func judge() {
        guard let first = waiting.first else { return }
        let paused = ranOn(to: first) || (soundGoesOn == true && !brokeSinceClock), parts = waiting
        waiting = []
        // (A break may belong to the clock that has jumped once, behind these parts: the end of what is there so far can fall between its two references.)
        if suspect == nil { brokeSinceClock = false }
        soundGoesOn = nil
        if paused { goOn(to: first) } else { join(first) }
        parts.dropFirst().forEach { goOn(to: $0) }
    }

    private func join(_ part: Stretch) {
        guard let current = stretches.last else { return }
        var next = part
        next.start = current.start + current.length
        stretches.append(next)
        soundEnd = nil
    }

    // MARK: Using the map

    /// How many parts are known, and whether the file has been read as far as `byte`.
    func known(at byte: Int64) -> (parts: Int, covered: Bool) { lock.lock(); defer { lock.unlock() }; return (stretches.count, scanned > byte) }

    /// A file still being written has more to read than when it was opened: its size is looked at every two seconds, and at once where a reader has come to
    /// the end of what is known. What is new is read by the reader itself when it is a little, and on the side when it is much. Never on the main thread.
    private func follow(to byte: Int64) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let looks = finished && (byte >= scanned || now - lookedAt > 2)
        if looks { lookedAt = now }
        lock.unlock()
        if looks {
            var status = stat()
            if stat(path, &status) == 0 { grow(to: Int64(status.st_size)) }
        }
        lock.lock()
        let grown = readThrough && !finished
        let behind = byte + Int64(Self.chunk) - scanned
        lock.unlock()
        guard grown else { return }
        if behind > 0, behind <= 4 * Int64(Self.chunk), !Thread.isMainThread { scan(upTo: byte + Int64(Self.chunk)) } else { start(aside: true) }
    }

    /// The stretch a packet at `byte` with timestamp `seconds` belongs to, and its index. A packet right at a join can sit a few bytes
    /// before the first clock reference of its part: the timestamp then decides.
    func stretch(forByte byte: Int64, seconds: Double) -> (index: Int, stretch: Stretch)? {
        follow(to: byte)
        lock.lock(); defer { lock.unlock() }
        guard stretches.count > 1 else { return nil }
        let k = stretches.lastIndex { $0.byte <= byte } ?? 0
        func fits(_ i: Int) -> Bool {
            let d = Self.near(seconds - stretches[i].raw)
            let sound = stretches[i].endPTS.map { Self.near($0 - stretches[i].raw) } ?? 0
            return d >= -Self.backwardLimit && d <= max(stretches[i].clockLength, sound) + Self.backwardLimit
        }
        if fits(k) { return (k, stretches[k]) }
        for other in [k + 1, k - 1] where stretches.indices.contains(other) && fits(other) { return (other, stretches[other]) }
        return (k, stretches[k])
    }

    /// Where to start reading to be a little before the clock value `raw` inside stretch `index`.
    func byte(before raw: Double, in index: Int) -> Int64 {
        lock.lock()
        guard stretches.indices.contains(index) else { lock.unlock(); return 0 }
        let s = stretches[index]
        var high = stretches.indices.contains(index + 1) ? stretches[index + 1].byte : s.lastByte
        var step = packetSize
        lock.unlock()
        let target = Self.near(raw - s.raw)
        var low = s.byte
        if target <= 0 { return low }
        while high - low > 32 << 10 {
            let middle = (low + high) / 2
            // Back onto a packet boundary.
            let aligned = kind == .transport && step > 0 ? s.byte + (middle - s.byte) / Int64(step) * Int64(step) : middle
            var first: Double?
            // A picture of a 4K recording can be longer than the first of these, with no clock reference in it.
            for count in [256 << 10, 2 << 20] where first == nil {
                var used = 0
                clockReferences(in: read(at: aligned, count: count), base: aligned, packetSize: &step, used: &used) { value, pid, _ in if first == nil, s.clocks.contains(pid) { first = value } }
            }
            // No clock any more: the part ends in sound only.
            if let value = first, Self.near(value - s.raw) < target { low = aligned } else { high = aligned }
        }
        return low
    }
}

/// Keeps a live stream's timestamps running forward: when they jump (an ad splice, an encoder that restarted), everything after is moved so
/// that it follows on. Until the first jump nothing is changed.
struct TimelineContinuity {
    private var shift: Int64 = 0
    private var previousShift: Int64 = 0
    private var last: Int64?
    private(set) var jumps = 0
    /// What was taken off the last packet's clock. (A late one of the part before a jump still goes by the old clock.)
    private(set) var usedSeconds = 0.0
    /// The last step forward: a camera with a picture every two seconds steps that far each time.
    private var step: Int64 = 0

    /// Moves `packet` onto the running timeline. `leads` is true for picture and sound; sparse streams (subtitles, data) only follow.
    /// `afterWait`: the source had been silent. What was never sent meanwhile is closed up: the clock stood for the silence, and does not stand for it again.
    mutating func apply(_ packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational, leads: Bool, afterWait: Bool = false) {
        let basis = packet.pointee.dts != REEL_AV_NOPTS_VALUE ? packet.pointee.dts : packet.pointee.pts
        guard basis != REEL_AV_NOPTS_VALUE, timeBase.num > 0, timeBase.den > 0 else { return }
        let microBase = AVRational(num: 1, den: 1_000_000)
        let micro = av_rescale_q(basis, timeBase, microBase)
        var used = shift
        func fits(_ out: Int64, _ last: Int64) -> Bool {
            out >= last - Int64(TimelineMap.backwardLimit * 1_000_000) && out <= last + Int64(TimelineMap.forwardLimit * 1_000_000)
        }
        if let end = last {
            let gap = micro - shift - end
            // (Only once the rhythm is known: the first step of a slow camera is no silence.)
            let notSent = afterWait && leads && step > 0 && gap > max(1_000_000, 3 * step)
            if leads, gap > 0 { step = gap }
            if !notSent, fits(micro - shift, end) {
                if leads { last = max(end, micro - shift) }
            } else if !notSent, previousShift != shift, fits(micro - previousShift, end) {
                used = previousShift      // a late packet of the part before the jump, or all that follows a single wrong time
                if leads { last = max(end, micro - previousShift) }
            } else if leads {
                previousShift = shift
                shift = micro - (end + 20_000)
                used = shift
                last = end + 20_000
                jumps += 1
            }
        } else if leads {
            last = micro - shift
        }
        usedSeconds = Double(used) / 1_000_000
        guard used != 0 else { return }
        let ticks = av_rescale_q(used, microBase, timeBase)
        if packet.pointee.pts != REEL_AV_NOPTS_VALUE { packet.pointee.pts = packet.pointee.pts &- ticks }
        if packet.pointee.dts != REEL_AV_NOPTS_VALUE { packet.pointee.dts = packet.pointee.dts &- ticks }
    }
}

// MARK: - The demuxer's side

extension Demuxer {
    private var clockKind: TimelineMap.Kind? {
        guard let name = context.pointee.iformat?.pointee.name else { return nil }
        switch String(cString: name) {
        case "mpegts": return .transport
        case "mpeg": return .program
        default: return nil
        }
    }

    /// Puts the file (or the live stream) on one forward-running timeline. Called by the player's readers; converting and recording keep the
    /// source's own timestamps.
    /// `readingThrough`: a reader that works off the main thread and must have the player's times from its first packet on waits for the whole file.
    func joinTimeline(readingThrough: Bool = false) {
        guard disc == nil, sectorSource == nil, shift == nil else { return }
        if url.isFileURL {
            guard timeline == nil, let kind = clockKind, let map = TimelineMap.shared(for: url, kind: kind) else { return }
            timeline = map
            map.start()
            if readingThrough { map.scan(upTo: .max) { [interrupt] in interrupt.isCancelled } }
            usesTimeline = map.wasReadThrough
        // Not for a reader that wants the whole file: a connection that starts over would be laid after the first try and pass for more file.
        } else if !readingThrough, let network, network.isLive || context.pointee.duration <= 0, let name = context.pointee.iformat?.pointee.name, ["mpegts", "mpeg", "hls", "flv"].contains(String(cString: name)) {
            continuity = TimelineContinuity()
        }
    }

    /// The length of a file whose clock jumps (nil for every other file: the container's own figure holds).
    var joinedDuration: Double? {
        guard let timeline, timeline.wasReadThrough, timeline.isJoined, let last = timeline.all.last else { return nil }
        return last.start + last.length
    }

    /// A file whose jump became known while it played with its own timestamps: where the place `seconds` of that lies on the joined timeline.
    func joinedTime(of seconds: Double) -> Double? {
        guard let timeline, !usesTimeline, let length = joinedDuration, let first = timeline.all.first else { return nil }
        let raw = seconds + startOffsetSeconds
        // The clock shown only ran forward since the run began, so the place is in the first part from there on that has this time. The reader is further on,
        // and where the clocks of the parts are alike (each began at 0) the part it has come to has the same time again.
        let all = timeline.all
        func part(at byte: Int64) -> Int { all.lastIndex { $0.byte <= byte } ?? 0 }
        let last = part(at: lastPacketByte), run = (runStart < 0 ? last : min(part(at: runStart), last))...last
        for slack in [0.1, TimelineMap.backwardLimit] {
            for index in run {
                let into = TimelineMap.near(raw - all[index].first)
                guard into >= -slack, into <= all[index].length + slack else { continue }
                return index == 0 ? seconds : timelineBase(first) + all[index].start + into - startOffsetSeconds
            }
        }
        // The clock stood where the file has nothing (a gap of its own timestamps): the number shown is kept.
        return min(seconds, max(0, length - 1))
    }

    /// Calls back once when a file still being read through has been.
    func whenTimelineKnown(_ body: @escaping @Sendable () -> Void) { timeline?.whenFinished(body) }

    /// The first part's first timestamp, on the scale libavformat labels the file with.
    private func timelineBase(_ first: TimelineMap.Stretch) -> Double {
        let start = context.pointee.start_time != REEL_AV_NOPTS_VALUE ? Double(context.pointee.start_time) / Double(AV_TIME_BASE) : 0
        return first.first + TimelineMap.wrap * ((start - first.first) / TimelineMap.wrap).rounded()
    }

    /// Moves a packet of a later part onto the joined timeline.
    func moveOntoTimeline(_ packet: Packet) {
        if continuity != nil {
            let type = codecParameters(packet.streamIndex).pointee.codec_type
            continuity?.apply(packet.pointer, timeBase: timeBase(packet.streamIndex), leads: type == AVMEDIA_TYPE_VIDEO || type == AVMEDIA_TYPE_AUDIO)
            return
        }
        guard let timeline else { return }
        let p = packet.pointer
        if p.pointee.pos >= 0 {
            lastPacketByte = p.pointee.pos
            streamBytes[packet.streamIndex] = lastPacketByte
            if runStart < 0 { runStart = lastPacketByte }
        }
        guard usesTimeline else { return }
        let tb = timeBase(packet.streamIndex)
        let stamp = p.pointee.pts != REEL_AV_NOPTS_VALUE ? p.pointee.pts : p.pointee.dts
        guard stamp != REEL_AV_NOPTS_VALUE, tb.num > 0, tb.den > 0 else { return }
        let seconds = Double(stamp) * Double(tb.num) / Double(tb.den)
        // The last sound of a part comes out when its track goes on in the next one, without a place of its own: it belongs where its track was, not where
        // the other tracks are by now. (Where the clocks of both parts overlap, its time cannot tell.)
        let byte = p.pointee.pos >= 0 ? lastPacketByte : streamBytes[packet.streamIndex] ?? lastPacketByte
        let found = timeline.stretch(forByte: byte, seconds: seconds)
        if runParts == nil { let known = timeline.known(at: lastPacketByte); runParts = known.covered ? .max : known.parts }
        guard let found else { return }
        // The first part keeps its own labels.
        let index = min(found.index, (runParts ?? .max) - 1), all = timeline.all
        guard index > 0, all.indices.contains(index), let first = all.first else { return }
        let part = all[index]
        let joined = timelineBase(first) + part.start + TimelineMap.near(seconds - part.first)
        let ticks = FFmpeg.clampedInt64(((joined - seconds) * Double(tb.den) / Double(tb.num)).rounded())
        if p.pointee.pts != REEL_AV_NOPTS_VALUE { p.pointee.pts = p.pointee.pts &+ ticks }
        if p.pointee.dts != REEL_AV_NOPTS_VALUE { p.pointee.dts = p.pointee.dts &+ ticks }
    }

    /// Seeks a file whose clock jumps: by byte, inside the part that holds the time. False when the file has no jump (the ordinary seek
    /// applies). `seconds` is on the joined timeline, offset applied.
    func seekOnTimeline(to seconds: Double) throws -> Bool {
        guard let timeline, usesTimeline else { return false }
        let parts = timeline.all
        guard parts.count > 1 else { return false }
        let base = timelineBase(parts[0])
        let target = seconds + startOffsetSeconds
        let index = parts.lastIndex { base + $0.start <= target + 0.001 } ?? 0
        let part = parts[index]
        // The clock reference that goes with the wanted timestamp (timestamps run ahead of the clock references).
        let raw = part.first + (target - base - part.start) - max(0, TimelineMap.near(part.first - part.raw))
        let video = (0..<streamCount).first {
            stream($0).pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO && activeStreams.contains($0)
                && stream($0).pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0
        }
        guard let video else { try seek(toByte: timeline.byte(before: raw - 0.2, in: index)); return true }
        for back in [0.5, 1.5, 4, 10, 30] {
            let byte = timeline.byte(before: raw - back, in: index)
            try seek(toByte: byte)
            var found = false
            var looked = 0
            while looked < 4000, case .packet(let packet) = readPacket() {
                looked += 1
                guard packet.streamIndex == video, packet.isKeyframe else { continue }
                let tb = timeBase(video)
                let time = FFmpeg.seconds(packet.pts != REEL_AV_NOPTS_VALUE ? packet.pts : packet.dts, tb)
                found = time.map { $0 <= target + 0.001 } ?? false
                break
            }
            if found { try seek(toByte: byte); holdPicturesUntilKey(video); return true }
            if byte <= part.byte { break }
        }
        // No picture to start from before the time inside this part: from the part's first byte.
        try seek(toByte: part.byte)
        holdPicturesUntilKey(video)
        return true
    }

    private func seek(toByte byte: Int64) throws {
        lastPacketByte = byte
        runParts = nil
        try FFmpeg.check(avformat_seek_file(context, -1, Int64.min, byte, byte, AVSEEK_FLAG_BYTE), "Seek failed")
    }
}
