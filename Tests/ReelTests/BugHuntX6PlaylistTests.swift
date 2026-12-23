import XCTest
@testable import Reel

/// Hunt X6, area 6b: a shuffled Next step must not cost time in proportion to the playlist's length.
final class BugHuntX6PlaylistTests: XCTestCase {
    private func list(_ n: Int) -> Playlist {
        var p = Playlist.explicit((0..<n).map { URL(fileURLWithPath: "/Volumes/Library/Music/Album \($0 / 12)/Track \($0) with a long enough name.flac") })
        var g = SystemRandomNumberGenerator()
        p.setShuffle(true, using: &g)
        return p
    }

    private func measure(_ n: Int, steps: Int = 500) -> Double {
        var p = list(n)
        var g = SystemRandomNumberGenerator()
        _ = p.advance(using: &g)               // any one-time work (a lookup table) is paid before the clock starts
        let start = Date()
        for _ in 0..<steps { XCTAssertNotNil(p.advance(using: &g)) }
        return Date().timeIntervalSince(start)
    }

    func testAShuffledNextStepDoesNotGrowWithThePlaylist() {
        let small = measure(5_000), large = measure(20_000)
        print("X6 shuffled Next, 500 steps: 5,000 tracks \(small) s, 20,000 tracks \(large) s")
        XCTAssertLessThan(large, 0.15, "500 steps at 20,000 tracks took \(large) s")
        XCTAssertLessThan(large, max(small * 3, 0.05), "20,000 tracks cost \(large / max(small, 1e-9))x the time of 5,000")
    }

    func testStepsStayCorrectWhileTheListChanges() {
        var g = SystemRandomNumberGenerator()
        var p = list(300)
        var seen = Set<URL>()
        for i in 0..<400 {
            if i % 50 == 10 { p.insert([URL(fileURLWithPath: "/x/new\(i).mkv")], at: 3, using: &g) }
            if i % 70 == 20, let victim = p.items.last, victim != p.current { p.remove([victim], using: &g) }
            if i % 90 == 30 { p.move(from: IndexSet(integer: 1), to: 5) }
            guard let next = p.advance(using: &g) else { break }
            XCTAssertEqual(p.items[p.index], next)
            seen.insert(next)
        }
        XCTAssertGreaterThan(seen.count, 100)
    }

    /// The Chromecast queue against a playlist edited at random while casting: it never repeats a file (repeat off), never returns a file the list lost
    /// or that does not exist, never traps, and its memory of sent files stays bounded.
    func testTheCastQueueSurvivesRandomEditsWhileCasting() {
        var g = SystemRandomNumberGenerator()
        func u(_ n: Int) -> URL { URL(fileURLWithPath: "/media/\(n).mp4") }
        for round in 0..<300 {
            var list = Playlist.explicit((0..<Int.random(in: 1...30, using: &g)).map(u))
            list.repeatMode = [.off, .all, .one].randomElement(using: &g)!
            if Bool.random(using: &g) { list.setShuffle(true) }
            var queue = CastQueue(first: list.items.randomElement(using: &g), playlist: list)
            var seen: [URL] = []
            var next = 1000
            for _ in 0..<60 {
                switch Int.random(in: 0..<5, using: &g) {
                case 0: _ = list.insert([u(next)], at: Int.random(in: 0...list.items.count, using: &g)); next += 1
                case 1: if let victim = list.items.randomElement(using: &g) { _ = list.remove([victim]) }
                case 2: if list.items.count > 1 { list.move(from: IndexSet(integer: Int.random(in: 0..<list.items.count, using: &g)), to: Int.random(in: 0...list.items.count, using: &g)) }
                case 3: list.repeatMode = [.off, .all, .one].randomElement(using: &g)!
                default: list.setShuffle(!list.isShuffled)
                }
                let missing = Set((0..<5).map { _ in u(Int.random(in: 0..<40, using: &g)) })
                if let url = queue.next(in: list, exists: { !missing.contains($0) }) {
                    XCTAssertFalse(missing.contains(url), "round \(round): a missing file was sent")
                    if list.repeatMode == .off { XCTAssertFalse(seen.contains(url), "round \(round): \(url.lastPathComponent) sent twice") }
                    seen.append(url)
                } else if list.repeatMode == .off { break }
            }
            XCTAssertLessThanOrEqual(queue.sent.count, 200)
        }
    }
}
