import Foundation

/// The playlist sort as it was before round X9 (keys worked out twice, the comparison called twice per pair), kept only so
/// `--scale-bench` can print the old and the new time side by side on the same machine in the same run.
enum LegacySortBench {
    nonisolated static func sorted(_ items: [URL], by sort: PlaylistSort, title: (URL) -> String) -> [URL] {
        let indexed = Array(items.enumerated())
        func stable<K>(_ key: (URL) -> K?, _ less: (K, K) -> Bool) -> [URL] {
            let withKey = indexed.compactMap { pair in key(pair.element).map { (pair.offset, pair.element, $0) } }
            let without = indexed.filter { key($0.element) == nil }.map(\.element)
            let ordered = withKey.sorted { a, b in less(a.2, b.2) ? true : (less(b.2, a.2) ? false : a.0 < b.0) }
            return ordered.map(\.1) + without
        }
        if sort == .name { return stable({ title($0) }, { $0.localizedStandardCompare($1) == .orderedAscending }) }
        return stable({ url -> (Int, Int, String)? in
            let name = title(url)
            guard let k = PlaylistSort.episodeKey(name) ?? PlaylistSort.episodeKey(url.deletingLastPathComponent().lastPathComponent + " " + name) else { return nil }
            return (k.season, k.episode, name)
        }, { a, b in
            if a.0 != b.0 { return a.0 < b.0 }
            if a.1 != b.1 { return a.1 < b.1 }
            return a.2.localizedStandardCompare(b.2) == .orderedAscending
        })
    }
}
