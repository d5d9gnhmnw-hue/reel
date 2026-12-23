import Foundation

/// How the playlist panel orders and filters its rows. Pure functions: the model supplies the facts (titles, durations, dates).
enum PlaylistSort: String, CaseIterable, Identifiable {
    case name = "Name"
    case episode = "Natural Episode Order"
    case duration = "Duration"
    case dateAdded = "Date Added"
    case shuffle = "Shuffle Order"
    var id: String { rawValue }

    /// What a sort needs to know about a file.
    struct Facts {
        var title: (URL) -> String = { PlaylistRow.title(for: $0) }
        var duration: (URL) -> Double? = { _ in nil }
        var dateAdded: (URL) -> Date? = { _ in nil }
    }

    /// Season and episode numbers from a name: S01E02, 1x02, "Season 1 Episode 2", "Episode 12", "E12". Nil when there are none.
    private nonisolated static let episodeExpressions: [NSRegularExpression] = [
        #"[Ss](\d{1,3})[ ._-]*[Ee](\d{1,4})"#, #"\b(\d{1,2})[xX](\d{2,3})\b"#, #"[Ss]eason[ ._-]*(\d{1,3})[ ._-]*[Ee]pisode[ ._-]*(\d{1,4})"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    private nonisolated static let bareEpisode = try! NSRegularExpression(pattern: #"(?:[Ee]pisode|Ep|(?<!\p{Latin})ep|ep(?=\d)|\bE)[ ._-]*(\d{1,4})\b"#)

    nonisolated static func episodeKey(_ name: String) -> (season: Int, episode: Int)? {
        // The expressions are compiled once (compiling four of them for each of 20,000 names took 9 seconds).
        let whole = NSRange(name.startIndex..., in: name)
        for expression in episodeExpressions {
            if let m = expression.firstMatch(in: name, range: whole), let r1 = Range(m.range(at: 1), in: name), let r2 = Range(m.range(at: 2), in: name),
               let season = Int(name[r1]), let episode = Int(name[r2]) { return (season, episode) }
        }
        // "ep" after a letter is the end of a word ("Step 1"), unless the number is joined on ("showep12"). Composed form, so an accent is a letter.
        let composed = name.precomposedStringWithCanonicalMapping
        if let m = bareEpisode.firstMatch(in: composed, range: NSRange(composed.startIndex..., in: composed)), let r = Range(m.range(at: 1), in: composed), let n = Int(composed[r]) { return (0, n) }
        return nil
    }

    /// The sorted list. Stable: equal keys keep their order. Files without a key (no duration yet, no episode number) go last, in their old order.
    static func sorted(_ items: [URL], by sort: PlaylistSort, facts: Facts, using generator: inout some RandomNumberGenerator) -> [URL] {
        // Each row's key is worked out ONCE (names parsed, dates read) into a parallel array; the sort then compares keys only, never parsing.
        func stable<K>(_ key: (URL) -> K?, _ order: (K, K) -> ComparisonResult) -> [URL] {
            let keys: [K?] = items.map(key)
            var withKey: [Int] = [], without: [URL] = []
            withKey.reserveCapacity(items.count)
            for (n, k) in keys.enumerated() { if k == nil { without.append(items[n]) } else { withKey.append(n) } }
            withKey.sort { a, b in
                let r = order(keys[a]!, keys[b]!)
                return r == .orderedSame ? a < b : r == .orderedAscending
            }
            return withKey.map { items[$0] } + without
        }
        func numeric<K: Comparable>(_ key: (URL) -> K?) -> [URL] {
            stable(key) { $0 < $1 ? .orderedAscending : ($1 < $0 ? .orderedDescending : .orderedSame) }
        }
        switch sort {
        case .name:
            return stable({ facts.title($0) }, { $0.localizedStandardCompare($1) })
        case .episode:
            return stable({ url -> EpisodeSortKey? in
                let name = facts.title(url)
                guard let k = episodeKey(name) ?? episodeKey(url.deletingLastPathComponent().lastPathComponent + " " + name) else { return nil }
                return EpisodeSortKey(season: k.season, episode: k.episode, name: name)
            }, { a, b in
                if a.season != b.season { return a.season < b.season ? .orderedAscending : .orderedDescending }
                if a.episode != b.episode { return a.episode < b.episode ? .orderedAscending : .orderedDescending }
                return a.name.localizedStandardCompare(b.name)
            })
        case .duration:
            return numeric { facts.duration($0) }
        case .dateAdded:
            return numeric { facts.dateAdded($0) }
        case .shuffle:
            return items.shuffled(using: &generator)
        }
    }

    // MARK: Filter

    /// Rows whose title or place contains every word of `query`, ignoring case, accents and width. A blank query keeps everything.
    /// `isCancelled` is asked every few hundred rows; a cancelled search returns what it had found (the typist already moved on).
    nonisolated static func filter(_ items: [URL], query: String, title: (URL) -> String = { PlaylistText.title(for: $0) }, isCancelled: () -> Bool = { false }) -> [URL] {
        matchingIndices(items, query: query, title: title, isCancelled: isCancelled).map { items[$0] }
    }

    /// The places (in `items`) of the rows that match.
    nonisolated static func matchingIndices(_ items: [URL], query: String, title: (URL) -> String = { PlaylistText.title(for: $0) }, isCancelled: () -> Bool = { false }) -> [Int] {
        let words = query.split(whereSeparator: \.isWhitespace).map { Transcript.fold(String($0)) }.filter { !$0.isEmpty }
        guard !words.isEmpty else { return Array(items.indices) }
        var found: [Int] = []
        for (n, url) in items.enumerated() {
            if n % 256 == 0, isCancelled() { return found }
            let haystack = Transcript.fold(title(url) + " " + PlaylistText.place(of: url))
            if words.allSatisfy({ haystack.contains($0) }) { found.append(n) }
        }
        return found
    }
}

private struct EpisodeSortKey { var season: Int; var episode: Int; var name: String }
