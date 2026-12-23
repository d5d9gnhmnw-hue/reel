import Foundation
import os

/// An AVI keeps a table of its pictures and sounds (the idx1 chunk) at the end. When that table is damaged, libavformat trusts
/// it and reads the wrong bytes: pictures freeze, sound disappears. VLC's answer is "repair the index". Reel's is the same
/// idea without writing anything: check the table against the chunks it points at, and if it is wrong, open the file as if it
/// ended where the table starts. libavformat then plays it like any AVI that has no index (it walks the chunks in order).
enum AVIIndexCheck {
    struct Verdict: Equatable {
        /// Where the index starts, when it is damaged and should be cut off; nil when the file is fine or is no AVI.
        var cutAt: Int64?
        var checked = 0
        var mismatched = 0
    }

    /// Entries compared, spread over the whole table.
    static let sampleCount = 1024
    /// How many reads of the file the checks have made so far (tests).
    nonisolated(unsafe) static var readCount = 0

    /// Verdicts by path, kept while the file's size and date are unchanged: every open of an AVI asks (playing, hover pictures,
    /// the playlist and the Library), and on a disk or share the check is slow.
    private static let kept = OSAllocatedUnfairLock<[String: (size: Int64, date: timespec, verdict: Verdict)]>(initialState: [:])

    static func check(_ url: URL, interrupt: IOInterruptToken? = nil) -> Verdict {
        var status = stat()
        guard url.isFileURL, stat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return Verdict() }
        let size = Int64(status.st_size), date = status.st_mtimespec, path = url.path
        if let known = kept.withLock({ $0[path] }), known.size == size, known.date.tv_sec == date.tv_sec, known.date.tv_nsec == date.tv_nsec { return known.verdict }
        let verdict = examine(url, interrupt: interrupt)
        if interrupt?.isCancelled != true {
            kept.withLock { if $0.count > 2000 { $0.removeAll() }; $0[path] = (size, date, verdict) }
        }
        return verdict
    }

    private static func examine(_ url: URL, interrupt: IOInterruptToken?) -> Verdict {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Verdict() }
        defer { try? handle.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            readCount += 1
            guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: count), data.count == count else { return nil }
            return data
        }
        guard let head = read(0, 12), head.prefix(4) == Data("RIFF".utf8), head.suffix(4) == Data("AVI ".utf8) else { return Verdict() }
        let size = (try? handle.seekToEnd()) ?? 0
        var position: UInt64 = 12
        var moviType: UInt64?       // where the 'movi' fourcc sits
        var index: (start: UInt64, length: UInt64)?
        var chunks = 0      // a file has a handful at this level; one full of rubbish must not be walked eight bytes at a time
        while position + 8 <= size, index == nil, chunks < 4096 {
            guard let header = read(position, 8), header.prefix(4) != Data(count: 4) else { break }
            chunks += 1
            let id = String(decoding: header.prefix(4), as: UTF8.self)
            let length = UInt64(le32(header, 4))
            if id == "LIST" {
                guard let type = read(position + 8, 4) else { break }
                if String(decoding: type, as: UTF8.self) == "movi" { moviType = position + 8 }
                // Descend into every list except the (big) movi list, which is skipped whole.
                if String(decoding: type, as: UTF8.self) == "movi" { position += 8 + length + (length & 1) } else { position += 12 }
            } else if id == "idx1" {
                index = (position + 8, min(length, size - position - 8))
            } else {
                position += 8 + length + (length & 1)
            }
        }
        guard let index, let moviType, index.length >= 16 else { return Verdict() }
        let entries = Int(index.length / 16)
        var verdict = Verdict()
        let step = max(1, entries / sampleCount)
        var i = 0
        // Offsets are relative to the 'movi' fourcc in almost every file and absolute in a few; the table is trusted when one of the
        // two readings holds for nearly every sampled entry (98 %; a short damaged stretch is enough to freeze the picture).
        var relative = 0, absolute = 0, total = 0
        // The table is read in one piece, then the chunks it points at from the front of the file to the back: no trip to the end and
        // back for every entry. (A table too big to hold is read entry by entry.)
        let table = entries <= 2_000_000 ? read(index.start, entries * 16) : nil
        while i < entries {
            if interrupt?.isCancelled == true { return Verdict() }
            guard let entry = table.map({ Data($0[($0.startIndex + i * 16)..<($0.startIndex + i * 16 + 16)]) }) ?? read(index.start + UInt64(i) * 16, 16) else { break }
            let id = entry.prefix(4)
            let offset = UInt64(le32(entry, 8)), length = le32(entry, 12)
            func matches(at base: UInt64) -> Bool {
                // The entry of a "rec " group points at the LIST that holds it.
                if id == Data("rec ".utf8) { return read(base + offset, 12).map { $0.prefix(4) == Data("LIST".utf8) && $0.suffix(4) == id } ?? false }
                guard let chunk = read(base + offset, 8) else { return false }
                return chunk.prefix(4) == id && le32(chunk, 4) == length
            }
            total += 1
            // One of the two readings holds for a file; the other is only tried when it does not.
            if matches(at: moviType) { relative += 1 } else if matches(at: 0) { absolute += 1 }
            i += step
        }
        verdict.checked = total
        let best = max(relative, absolute)
        verdict.mismatched = total - best
        if total >= 4, Double(best) < Double(total) * 0.98 { verdict.cutAt = Int64(index.start - 8) }
        return verdict
    }

    private static func le32(_ data: Data, _ at: Int) -> UInt32 {
        let base = data.startIndex + at
        return UInt32(data[base]) | UInt32(data[base + 1]) << 8 | UInt32(data[base + 2]) << 16 | UInt32(data[base + 3]) << 24
    }
}
