import Foundation

/// Chapter lists come from containers written by many tools: out of order, overlapping, past the end, untitled,
/// duplicated. Everything the player and the menus show goes through `normalized` first, so they can rely on a list
/// that is sorted, strictly increasing and inside the file.
enum ChapterList {
    /// Most chapters kept. Real discs and fan-edited files stay well below this; a runaway list is cut, not trusted.
    static let limit = 2_000
    /// Next chapter from the last one does nothing; Previous goes to the start of the current chapter after this long.
    static let restartThreshold: Double = 3

    /// Sorted by start, one chapter per start time, nothing at or past the end of the file, each chapter ending where
    /// the next begins (the last at the duration, when it is known). Blank titles become nil ("Chapter N" is made when shown).
    static func normalized(_ raw: [ChapterInfo], duration: Double) -> [ChapterInfo] {
        let known = duration.isFinite && duration > 0
        var items = raw.compactMap { chapter -> ChapterInfo? in
            guard chapter.start.isFinite else { return nil }
            let start = max(0, chapter.start)
            if known, start >= duration - 0.05 { return nil }
            let title = chapter.title?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            return ChapterInfo(start: start, end: chapter.end.isFinite ? chapter.end : start, title: (title?.isEmpty ?? true) ? nil : title)
        }
        // Stable sort: chapters with the same start keep file order, and the first one with a title wins.
        items = items.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        var result: [ChapterInfo] = []
        for item in items {
            if let last = result.last, abs(last.start - item.start) < 0.05 {
                if last.title == nil, item.title != nil { result[result.count - 1].title = item.title }
                continue
            }
            result.append(item)
        }
        if result.count > limit { result = Array(result.prefix(limit)) }
        for i in result.indices {
            let next = i + 1 < result.count ? result[i + 1].start : (known ? duration : max(result[i].end, result[i].start))
            result[i].end = max(result[i].start, next)
        }
        return result
    }

    /// Index of the chapter playing at `time`: the last one that has started. Nil before the first chapter.
    static func index(at time: Double, in chapters: [ChapterInfo]) -> Int? {
        guard !chapters.isEmpty, time.isFinite else { return nil }
        var low = 0, high = chapters.count - 1, found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if chapters[mid].start <= time + 0.01 { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        return found
    }

    /// Where Next Chapter goes, or nil at the last chapter.
    static func nextTarget(at time: Double, in chapters: [ChapterInfo]) -> Int? {
        let next = (index(at: time, in: chapters) ?? -1) + 1
        return chapters.indices.contains(next) ? next : nil
    }

    /// Where Previous Chapter goes: the start of the current chapter once it has played for more than three seconds,
    /// otherwise the chapter before (or the start of the first one). Nil when there are no chapters.
    static func previousTarget(at time: Double, in chapters: [ChapterInfo]) -> Int? {
        guard !chapters.isEmpty else { return nil }
        guard let current = index(at: time, in: chapters) else { return 0 }
        if time - chapters[current].start > restartThreshold { return current }
        return max(0, current - 1)
    }

    /// "Chapter 4 of 12, The Heist" (the number alone when the chapter has no title of its own).
    static func spoken(index: Int, in chapters: [ChapterInfo]) -> String {
        guard chapters.indices.contains(index) else { return "" }
        let head = "Chapter \(index + 1) of \(chapters.count)"
        guard let title = chapters[index].title else { return head }
        return "\(head), \(title)"
    }
}
