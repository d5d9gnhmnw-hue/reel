import Foundation

/// The server's markers for intro and credits become chapters with those names, so Reel's skip pill, the timeline's tint and automatic skip work as they are.
enum PlexMarks {
    /// `offset`: where this file begins in the whole film (a film in several files).
    static func chapters(fromFile: [ChapterInfo], server: [PlexChapter], markers: [PlexMarker], offset: Double, duration: Double) -> [ChapterInfo] {
        guard duration > 0 else { return fromFile }
        func clip(_ start: Double, _ end: Double) -> (Double, Double)? {
            let from = max(0, start - offset), to = min(duration, end - offset)
            return to - from >= 1 ? (from, to) : nil
        }
        let base = fromFile.isEmpty ? server.compactMap { c in clip(c.start, c.end).map { ChapterInfo(start: $0.0, end: $0.1, title: c.title) } } : fromFile
        // (A commercial is nothing Reel skips.)
        let marked = markers.compactMap { m -> (Double, Double, String)? in
            guard m.kind != .commercial, let range = clip(m.start, m.end) else { return nil }
            return (range.0, range.1, m.kind == .intro ? "Intro" : "Credits")
        }
        guard !marked.isEmpty else { return base }
        var cuts = [0.0, duration] + base.map(\.start) + marked.flatMap { [$0.0, $0.1] }
        cuts = cuts.filter { $0 >= 0 && $0 <= duration }.sorted()
        // Cuts closer than half a second are one.
        var edges: [Double] = []
        for cut in cuts where edges.last.map({ cut - $0 >= 0.5 }) ?? true { edges.append(cut) }
        if let last = edges.last, last < duration { edges[edges.count - 1] = duration }
        return zip(edges, edges.dropFirst()).map { from, to in
            let middle = (from + to) / 2
            let title = marked.first { $0.0 <= middle && middle < $0.1 }?.2 ?? base.last { $0.start <= middle }?.title
            return ChapterInfo(start: from, end: to, title: title)
        }
    }
}
