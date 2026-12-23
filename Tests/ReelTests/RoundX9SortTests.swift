import XCTest
@testable import Reel

/// Round X9: sorting a long playlist works out each name's key once and then compares keys only.
final class RoundX9SortTests: XCTestCase {
    private func episodeNames(_ count: Int) -> [URL] {
        (0..<count).map { n in
            URL(fileURLWithPath: "/L/Show \(n % 7)/Show S\(String(format: "%02d", n % 12 + 1))E\(String(format: "%04d", (n * 7919) % count)) part \(n).mkv")
        }
    }

    /// Counts how often each file's title is asked for. A sort that parses inside its comparison would ask many times per file.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [URL: Int] = [:]
        func bump(_ url: URL) { lock.lock(); counts[url, default: 0] += 1; lock.unlock() }
        var most: Int { lock.lock(); defer { lock.unlock() }; return counts.values.max() ?? 0 }
        var files: Int { lock.lock(); defer { lock.unlock() }; return counts.count }
    }

    func testEveryNameIsReadAndParsedOnceWhateverTheSort() {
        var g = SystemRandomNumberGenerator()
        // A third of the names have no episode number (they go last), so the "without a key" path is covered too.
        let items = episodeNames(600) + (0..<300).map { URL(fileURLWithPath: "/L/Extras/Bonus \($0).mkv") }
        for sort in [PlaylistSort.name, .episode] {
            let counter = Counter()
            var facts = PlaylistSort.Facts()
            facts.title = { counter.bump($0); return $0.deletingPathExtension().lastPathComponent }
            _ = PlaylistSort.sorted(items.shuffled(), by: sort, facts: facts, using: &g)
            XCTAssertEqual(counter.most, 1, "\(sort.rawValue): a name was looked up more than once")
            XCTAssertEqual(counter.files, items.count)
        }
    }

    /// If the comparison parsed names again it would see the later, different answer and order wrongly.
    func testTheComparisonUsesTheKeysNotTheNames() {
        var g = SystemRandomNumberGenerator()
        let items = episodeNames(200).shuffled()
        let honest = PlaylistSort.sorted(items, by: .episode, facts: .init(), using: &g)
        var calls = 0
        var facts = PlaylistSort.Facts()
        facts.title = { url in calls += 1; return calls <= items.count ? PlaylistText.title(for: url) : "ZZZ" }
        let cached = PlaylistSort.sorted(items, by: .episode, facts: facts, using: &g)
        XCTAssertEqual(cached, honest)
        XCTAssertEqual(calls, items.count, "the title was asked for again after the keys were built")
    }

    func testEpisodeOrderIsSeasonThenEpisodeThenNameAndTiesKeepTheirPlace() {
        var g = SystemRandomNumberGenerator()
        let items = ["Show S02E01 b", "Show S01E10", "Show S01E02", "Show S02E01 a", "Show S02E01 a", "Plain"].map { URL(fileURLWithPath: "/L/\($0).mkv") }
        var facts = PlaylistSort.Facts()
        facts.title = { $0.deletingPathExtension().lastPathComponent }
        let names = PlaylistSort.sorted(items, by: .episode, facts: facts, using: &g).map { $0.deletingPathExtension().lastPathComponent }
        XCTAssertEqual(names, ["Show S01E02", "Show S01E10", "Show S02E01 a", "Show S02E01 a", "Show S02E01 b", "Plain"])
    }

    /// The number the owner asked for is 300 ms at 20,000 names (release build, measured by `--scale-bench`, about 100 ms); a debug build under
    /// load gets a wide margin here, and the old per-name cost (seconds) still fails it.
    func testTwentyThousandNamesSortQuickly() {
        var g = SystemRandomNumberGenerator()
        let items = episodeNames(20_000).shuffled()
        var facts = PlaylistSort.Facts()
        facts.title = { $0.deletingPathExtension().lastPathComponent }
        for sort in [PlaylistSort.episode, .name] {
            let start = CFAbsoluteTimeGetCurrent()
            let sorted = PlaylistSort.sorted(items, by: sort, facts: facts, using: &g)
            let seconds = CFAbsoluteTimeGetCurrent() - start
            XCTAssertEqual(sorted.count, items.count)
            XCTAssertLessThan(seconds, 3.0, "\(sort.rawValue) took \(seconds) s")
        }
    }
}
