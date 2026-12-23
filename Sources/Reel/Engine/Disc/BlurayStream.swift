import CDisc
import Foundation

/// A Blu-ray playlist read through libbluray: the byte stream is the BDAV transport stream of the playlist's clips,
/// joined without gaps (seamless branching is libbluray's job); FFmpeg's MPEG-TS demuxer reads the 192-byte packets.
/// Blu-ray menus (HDMV and BD-J programs) are not played: the player offers the playlists as titles.
final class BlurayStream: DiscStream {
    let source: DiscSource
    let kind = DiscKind.bluray
    private(set) var layout: DiscLayout
    let titles: [DiscTitle]
    /// Playlist number of the title being read.
    let playlist: Int
    private var bd: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let stateLock = NSLock()
    private var closed = false
    private var produced: Int64 = 0
    private var offsets: [(position: Int64, offset: Double)] = [(0, 0)]
    private var clipTimes: [(start: UInt64, inTime: UInt64)] = []
    private var unitsRead = 0, readErrors = 0, consecutiveErrors = 0
    private var currentClip = 0
    private var currentAngle = 1
    private let unit = 6144
    private let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 6144 * 2)
    private var pending = [UInt8]()
    private var pendingOffset = 0
    /// Streams as the disc's tables describe them (language, forced, dynamic range), matched to FFmpeg's streams by PID.
    var streamSpecs: [DiscStreamSpec] { layout.streams }

    private static let loggerInstalled: Void = {
        bd_set_debug_handler { line in
            if let line { DiscLog.shared.add("libbluray: " + String(cString: line)) }
        }
        bd_set_debug_mask(0)
    }()

    init(source: DiscSource, playlist requested: Int?) throws {
        _ = Self.loggerInstalled
        self.source = source
        guard let handle = bd_open(source.root.path, nil) else {
            throw DiscError.damaged(DiscLog.shared.lastError ?? "libbluray could not open it")
        }
        // Protected discs: refuse before anything is read. Reel carries no AACS or BD+ code and never looks for any.
        if let info = bd_get_disc_info(handle) {
            if info.pointee.aacs_detected != 0 || info.pointee.bdplus_detected != 0 {
                bd_close(handle)
                throw DiscError.copyProtected
            }
        }
        let all = Self.listTitles(handle)
        guard !all.isEmpty else { bd_close(handle); throw DiscError.noPlayableTitle }
        titles = all
        let chosen = requested.flatMap { want in all.first(where: { $0.id == want }) } ?? all.first(where: \.isMain) ?? all[0]
        playlist = chosen.playlist ?? 0
        guard let details = Self.describe(handle, playlist: playlist) else { bd_close(handle); throw DiscError.noPlayableTitle }
        guard bd_select_playlist(handle, UInt32(playlist)) != 0 else {
            bd_close(handle)
            throw DiscError.damaged(DiscLog.shared.lastError ?? "playlist \(playlist) does not start")
        }
        bd = handle
        var name = source.name
        if let meta = bd_get_meta(handle), let disc = meta.pointee.di_name {
            let text = String(cString: disc).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { name = text }
        }
        var title = chosen
        title.duration = details.duration
        layout = DiscLayout(kind: .bluray, discName: name, title: title, streams: details.streams, chapters: details.chapters)
        clipTimes = details.clipTimes
        if let first = clipTimes.first { offsets = [(0, Double(Int64(first.start) - Int64(first.inTime)) / 90_000)] }
    }

    deinit { scratch.deallocate(); if let bd { bd_close(bd) } }

    func close() {
        lock.lock(); defer { lock.unlock() }
        stateLock.lock(); closed = true; stateLock.unlock()
        if let handle = bd { bd = nil; bd_close(handle) }
    }

    private var isClosed: Bool { stateLock.lock(); defer { stateLock.unlock() }; return closed }

    // MARK: - Titles

    /// Every playlist with a plausible length, the feature marked. libbluray's own pick is the starting point;
    /// playlists that repeat a clip or are mostly made of repeats (the fake-playlist trick) are never the main title.
    static func listTitles(_ bd: OpaquePointer) -> [DiscTitle] {
        let count = Int(bd_get_titles(bd, UInt8(TITLES_ALL), 0))
        guard count > 0 else { return [] }
        var result: [DiscTitle] = []
        for index in 0..<min(count, 500) {
            guard let info = bd_get_title_info(bd, UInt32(index), 0) else { continue }
            defer { bd_free_title_info(info) }
            let t = info.pointee
            var title = DiscTitle(id: result.count + 1, playlist: Int(t.playlist), duration: Double(t.duration) / 90_000,
                                  chapterCount: Int(t.chapter_count), angleCount: max(1, Int(t.angle_count)))
            var seen = Set<String>()
            var repeats = 0
            for c in 0..<Int(min(t.clip_count, 2000)) {
                let clip = t.clips[c]
                let id = withUnsafeBytes(of: clip.clip_id) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
                if !seen.insert(id).inserted { repeats += 1 }
            }
            if repeats > 0 { title.caution = "repeats a clip" }
            else if title.duration < 60 { title.caution = "very short" }
            else if t.clip_count == 0 { title.caution = "damaged" }
            result.append(title)
        }
        // Main: the longest playlist without a caution (ties: more chapters, then the lower playlist number).
        // "Very short" is only a soft caution: a short disc (a trailer reel) still has a main title, but a repeat never does.
        let clean = result.filter { $0.caution == nil }
        let pool = clean.isEmpty ? result.filter { $0.caution == "very short" } : clean
        let best = (pool.isEmpty ? result : pool).max(by: { a, b in
            if a.duration != b.duration { return a.duration < b.duration }
            if a.chapterCount != b.chapterCount { return a.chapterCount < b.chapterCount }
            return (a.playlist ?? 0) > (b.playlist ?? 0)
        })
        if let best, let at = result.firstIndex(where: { $0.id == best.id }) { result[at].isMain = true }
        return result
    }

    private struct Details {
        var duration: Double
        var streams: [DiscStreamSpec]
        var chapters: [DiscChapterSpec]
        var clipTimes: [(start: UInt64, inTime: UInt64)]
    }

    private static func describe(_ bd: OpaquePointer, playlist: Int) -> Details? {
        guard let info = bd_get_playlist_info(bd, UInt32(playlist), 0) else { return nil }
        defer { bd_free_title_info(info) }
        let t = info.pointee
        guard t.clip_count > 0 else { return nil }
        var chapters: [DiscChapterSpec] = []
        for i in 0..<Int(min(t.chapter_count, 999)) {
            let c = t.chapters[i]
            chapters.append(DiscChapterSpec(start: Double(c.start) / 90_000, end: Double(c.start + c.duration) / 90_000, title: nil))
        }
        var clipTimes: [(UInt64, UInt64)] = []
        for i in 0..<Int(min(t.clip_count, 2000)) { clipTimes.append((t.clips[i].start_time, t.clips[i].in_time)) }
        var streams: [DiscStreamSpec] = []
        let clip = t.clips[0]
        func spec(_ s: BLURAY_STREAM_INFO, kind: DiscStreamSpec.Kind, codec: String) -> DiscStreamSpec {
            var d = DiscStreamSpec(kind: kind, codec: codec, streamID: Int(s.pid))
            let lang = withUnsafeBytes(of: s.lang) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            if lang.count >= 2, lang != "und", lang != "   " { d.language = lang }
            return d
        }
        for i in 0..<Int(clip.video_stream_count) {
            let s = clip.video_streams[i]
            let codec: String
            switch Int(s.coding_type) {
            case Int(BLURAY_STREAM_TYPE_VIDEO_H264.rawValue): codec = "h264"
            case Int(BLURAY_STREAM_TYPE_VIDEO_HEVC.rawValue): codec = "hevc"
            case Int(BLURAY_STREAM_TYPE_VIDEO_VC1.rawValue): codec = "vc1"
            case Int(BLURAY_STREAM_TYPE_VIDEO_MPEG2.rawValue): codec = "mpeg2video"
            case Int(BLURAY_STREAM_TYPE_VIDEO_MPEG1.rawValue): codec = "mpeg1video"
            default: codec = "h264"
            }
            var d = spec(s, kind: .video, codec: codec)
            let sizes: [Int: (Int, Int)] = [1: (720, 480), 2: (720, 576), 3: (720, 480), 4: (1920, 1080), 5: (1280, 720), 6: (1920, 1080), 7: (720, 576), 8: (3840, 2160)]
            if let size = sizes[Int(s.format)] { d.width = size.0; d.height = size.1 }
            let rates: [Int: Double] = [1: 23.976, 2: 24, 3: 25, 4: 29.97, 6: 50, 7: 59.94]
            d.frameRate = rates[Int(s.rate)] ?? 0
            d.aspectWide = s.aspect == 3
            d.dynamicRange = s.dynamic_range_type == 1 ? "hdr10" : (s.dynamic_range_type == 2 ? "dolbyvision" : nil)
            d.isDefault = streams.filter({ $0.kind == .video }).isEmpty
            streams.append(d)
        }
        for i in 0..<Int(clip.audio_stream_count) {
            let s = clip.audio_streams[i]
            let codec: String
            switch Int(s.coding_type) {
            case Int(BLURAY_STREAM_TYPE_AUDIO_LPCM.rawValue): codec = "pcm_bluray"
            case Int(BLURAY_STREAM_TYPE_AUDIO_AC3.rawValue): codec = "ac3"
            case Int(BLURAY_STREAM_TYPE_AUDIO_DTS.rawValue), Int(BLURAY_STREAM_TYPE_AUDIO_DTSHD.rawValue), Int(BLURAY_STREAM_TYPE_AUDIO_DTSHD_MASTER.rawValue): codec = "dts"
            case Int(BLURAY_STREAM_TYPE_AUDIO_TRUHD.rawValue): codec = "truehd"
            case Int(BLURAY_STREAM_TYPE_AUDIO_AC3PLUS.rawValue): codec = "eac3"
            case Int(BLURAY_STREAM_TYPE_AUDIO_MPEG1.rawValue), Int(BLURAY_STREAM_TYPE_AUDIO_MPEG2.rawValue): codec = "mp2"
            default: codec = "ac3"
            }
            var d = spec(s, kind: .audio, codec: codec)
            d.channels = [1: 1, 3: 2, 6: 6, 12: 6][Int(s.format)] ?? 2
            d.isDefault = streams.filter({ $0.kind == .audio }).isEmpty
            streams.append(d)
        }
        for i in 0..<Int(clip.pg_stream_count) {
            streams.append(spec(clip.pg_streams[i], kind: .subtitle, codec: "hdmv_pgs_subtitle"))
        }
        return Details(duration: Double(t.duration) / 90_000, streams: streams, chapters: chapters, clipTimes: clipTimes)
    }

    // MARK: - Reading

    func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int, interrupt: IOInterruptToken) -> Int {
        var written = 0
        while written < capacity {
            if pendingOffset < pending.count {
                let n = min(capacity - written, pending.count - pendingOffset)
                pending.withUnsafeBufferPointer { src in (buffer + written).update(from: src.baseAddress! + pendingOffset, count: n) }
                pendingOffset += n
                written += n
                stateLock.lock(); produced += Int64(n); stateLock.unlock()
                continue
            }
            if written > 0 { break }
            if interrupt.isCancelled || isClosed { return DiscStreamResult.interrupted }
            lock.lock()
            guard let handle = bd else { lock.unlock(); return 0 }
            let n = Int(bd_read(handle, scratch, Int32(unit)))
            let eventsBefore = drainEvents(handle)
            lock.unlock()
            _ = eventsBefore
            if n > 0 {
                consecutiveErrors = 0
                unitsRead += 1
                pending = Array(UnsafeBufferPointer(start: scratch, count: n))
                pendingOffset = 0
            } else if n == 0 {
                return 0
            } else {
                readErrors += 1
                consecutiveErrors += 1
                if consecutiveErrors > 16 || readErrors > 400 { return -5 }
                // libbluray moves on to the next aligned unit by itself after a failed one.
            }
        }
        return written
    }

    /// Reads libbluray's event queue: a new play item changes the timeline offset from the next byte on.
    @discardableResult
    private func drainEvents(_ handle: OpaquePointer) -> Int {
        var count = 0
        var event = BD_EVENT()
        while bd_get_event(handle, &event) != 0, event.event != UInt32(BD_EVENT_NONE.rawValue) {
            count += 1
            switch event.event {
            case UInt32(BD_EVENT_PLAYITEM.rawValue):
                let item = Int(event.param)
                currentClip = item
                if item < clipTimes.count {
                    let c = clipTimes[item]
                    let offset = (Double(c.start) - Double(c.inTime)) / 90_000
                    stateLock.lock()
                    offsets.append((produced, offset))
                    if offsets.count > 4096 { offsets.removeFirst(offsets.count - 4096) }
                    stateLock.unlock()
                }
            case UInt32(BD_EVENT_ANGLE.rawValue):
                currentAngle = Int(event.param)
            default:
                break
            }
        }
        return count
    }

    func seek(toSeconds seconds: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let handle = bd else { return false }
        pending.removeAll(); pendingOffset = 0
        let target = UInt64(max(0, seconds) * 90_000)
        let moved = bd_seek_time(handle, target)
        drainEvents(handle)
        return moved >= 0
    }

    func restart() -> Bool { seek(toSeconds: 0) }

    func timelineOffset(atBytePosition position: Int64) -> Double {
        stateLock.lock(); defer { stateLock.unlock() }
        var low = 0, high = offsets.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets[mid].position <= position { low = mid } else { high = mid - 1 }
        }
        return offsets[low].offset
    }

    func chapterStartSeconds(_ index: Int) -> Double? {
        guard layout.chapters.indices.contains(index) else { return nil }
        return layout.chapters[index].start
    }

    func angleCount() -> Int { layout.title.angleCount }
    func angles() -> (current: Int, total: Int) { (currentAngle, max(1, layout.title.angleCount)) }

    @discardableResult
    func setAngle(_ angle: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let handle = bd else { return false }
        return bd_select_angle(handle, UInt32(max(1, angle) - 1)) != 0
    }

    func statistics() -> [String] {
        var lines = ["Blu-ray (libbluray) · playlist \(String(format: "%05d", playlist)) · \(unitsRead) units read · clip \(currentClip + 1) of \(clipTimes.count)"]
        if readErrors > 0 { lines.append("read errors skipped: \(readErrors)") }
        lines.append("Disc menus are not available for Blu-ray; choose a title")
        return lines
    }
}
