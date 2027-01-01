import Foundation

/// The edit list of one track of an MP4 or MOV: which stretch of the track's own time is shown at which time of the film. A part cut out of a film without
/// converting it says there where it begins. FFmpeg moves whole lines of a text track to satisfy the list, seconds too early when the cut fell between two of
/// them; so the lines are read with the list left aside and placed by this.
struct MovieEdits: Equatable {
    struct Part: Equatable {
        /// Seconds of the film.
        var at: Double
        var length: Double
        /// Seconds of the track shown there; nil for a stretch without any.
        var from: Double?
    }
    var parts: [Part]

    /// The track is shown at its own times, so FFmpeg has them right.
    var isPlain: Bool { parts.isEmpty || (parts.count == 1 && parts[0].from == 0) }

    /// Where a line from `start` to `end` of the track's time lies in the film: nowhere, once, or once for each part that shows some of it. What goes on
    /// over a cut is one line.
    func places(start: Double, end: Double) -> [(start: Double, end: Double)] {
        var places: [(start: Double, end: Double)] = []
        for part in parts {
            guard let from = part.from else { continue }
            let first = max(start, from), last = min(end, from + part.length)
            guard last > first || (first == start && end <= start && start < from + part.length) else { continue }
            let place = (start: part.at + first - from, end: part.at + last - from)
            if let before = places.last, abs(before.end - place.start) < 0.002 { places[places.count - 1].end = place.end } else { places.append(place) }
        }
        return places
    }

    /// The first of them.
    func placed(start: Double, end: Double) -> (start: Double, end: Double)? { places(start: start, end: end).first }

    /// The edits of the track with the number `trackID`; nil when the file is not a movie file of this kind or does not say.
    static func read(_ url: URL, trackID: Int) -> MovieEdits? {
        guard url.isFileURL, !Demuxer.isUnreadableSpecialFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), let moov = box("moov", from: 0, to: size, in: handle), moov.upperBound - moov.lowerBound < 64 << 20,
              (try? handle.seek(toOffset: moov.lowerBound)) != nil, let data = try? handle.read(upToCount: Int(moov.upperBound - moov.lowerBound)) else { return nil }
        return read(movie: [UInt8](data), trackID: trackID)
    }

    /// The contents of the first box of this kind between the two places of the file.
    private static func box(_ kind: String, from: UInt64, to: UInt64, in handle: FileHandle) -> Range<UInt64>? {
        var at = from, looked = 0
        while at + 8 <= to, looked < 10_000 {
            looked += 1
            guard (try? handle.seek(toOffset: at)) != nil, let head = try? handle.read(upToCount: 16), head.count >= 8 else { return nil }
            let bytes = [UInt8](head)
            var length = number(bytes, 0, 4), header: UInt64 = 8
            if length == 1, bytes.count >= 16 { length = number(bytes, 8, 8); header = 16 }
            if length == 0 { length = to - at }
            guard length >= header, length <= to - at else { return nil }
            if Array(bytes[4..<8]) == Array(kind.utf8) { return (at + header)..<(at + length) }
            at += length
        }
        return nil
    }

    private static func number(_ bytes: [UInt8], _ at: Int, _ count: Int) -> UInt64 {
        guard at >= 0, at + count <= bytes.count else { return 0 }
        return bytes[at..<at + count].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// The boxes directly inside `range`, with their contents.
    private static func children(_ bytes: [UInt8], _ range: Range<Int>) -> [(kind: String, body: Range<Int>)] {
        var out: [(String, Range<Int>)] = [], at = range.lowerBound
        while at + 8 <= range.upperBound {
            var length = Int(clamping: number(bytes, at, 4)), header = 8
            if length == 1 { length = Int(clamping: number(bytes, at + 8, 8)); header = 16 }
            if length == 0 { length = range.upperBound - at }
            guard length >= header, length <= range.upperBound - at else { break }
            out.append((String(decoding: bytes[at + 4..<at + 8], as: UTF8.self), at + header..<at + length))
            at += length
        }
        return out
    }

    static func read(movie bytes: [UInt8], trackID: Int) -> MovieEdits? {
        let top = children(bytes, 0..<bytes.count)
        /// The number that follows the two dates of a header (the time scale of mvhd and mdhd, the track's number of tkhd).
        func afterDates(_ body: Range<Int>) -> UInt64 { number(bytes, body.lowerBound + (number(bytes, body.lowerBound, 1) == 1 ? 20 : 12), 4) }
        guard let header = top.first(where: { $0.kind == "mvhd" }) else { return nil }
        let movieScale = Double(afterDates(header.body))
        for track in top where track.kind == "trak" {
            let inside = children(bytes, track.body)
            guard let own = inside.first(where: { $0.kind == "tkhd" }), afterDates(own.body) == UInt64(clamping: trackID) else { continue }
            guard let media = inside.first(where: { $0.kind == "mdia" }), let mdhd = children(bytes, media.body).first(where: { $0.kind == "mdhd" }) else { return nil }
            let mediaScale = Double(afterDates(mdhd.body))
            guard movieScale > 0, mediaScale > 0 else { return nil }
            guard let edts = inside.first(where: { $0.kind == "edts" }), let list = children(bytes, edts.body).first(where: { $0.kind == "elst" }) else { return MovieEdits(parts: []) }
            let start = list.body.lowerBound, wide = number(bytes, start, 1) == 1, width = wide ? 8 : 4, entry = width * 2 + 4
            let count = Int(number(bytes, start + 4, 4))
            guard count > 0, count <= 1000, start + 8 + count * entry <= list.body.upperBound else { return nil }
            var parts: [Part] = [], at = 0.0
            for index in 0..<count {
                let offset = start + 8 + index * entry
                let duration = Double(number(bytes, offset, width)) / movieScale
                let time = number(bytes, offset + width, width)
                let isEmpty = time == (wide ? UInt64.max : UInt64(UInt32.max))
                // (A rate other than 1 is not something these lines can follow.)
                guard isEmpty || number(bytes, offset + width * 2, 4) == 0x10000 else { return nil }
                // (No length, in a film in fragments: to the end.)
                parts.append(Part(at: at, length: duration > 0 ? duration : .infinity, from: isEmpty ? nil : Double(time) / mediaScale))
                at += duration
            }
            return MovieEdits(parts: parts)
        }
        return nil
    }
}
