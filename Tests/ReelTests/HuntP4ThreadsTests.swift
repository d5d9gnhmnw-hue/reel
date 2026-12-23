import XCTest
@testable import Reel

/// A drive that stopped answering holds a few threads, not one for every film and every return to Reel.
final class HuntP4ThreadsTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        let lock = NSLock()
        var running = 0, most = 0, made = 0
        let open = DispatchGroup()
        init() { open.enter() }
        /// A call that hangs until `answer()` (at most 20 s).
        func hang() {
            lock.lock(); running += 1; made += 1; most = max(most, running); lock.unlock()
            _ = open.wait(timeout: .now() + 20)
            lock.lock(); running -= 1; lock.unlock()
        }
        func answer() { open.leave() }
        var counts: (most: Int, made: Int, running: Int) { lock.lock(); defer { lock.unlock() }; return (most, made, running) }
    }

    private func refreshTenTimes(under folder: String, limit: Int) {
        let calls = Calls()
        let urls = (0..<40).map { URL(fileURLWithPath: "\(folder)/\($0).mkv") }
        for _ in 0..<10 {
            let answer = BoundedFileCheck.check(urls, timeout: 0.05) { _ in calls.hang(); return true }
            XCTAssertEqual(answer.answered, [])
        }
        XCTAssertGreaterThan(calls.counts.most, 0)
        XCTAssertLessThanOrEqual(calls.counts.most, limit)
        calls.answer()
        let end = Date().addingTimeInterval(10)
        while calls.counts.running > 0, Date() < end { usleep(10_000) }
        usleep(200_000)
        XCTAssertLessThanOrEqual(calls.counts.made, limit, "calls nobody waits for any more were still made")
    }

    func testASilentDriveHoldsAtMostSixteenCalls() {
        refreshTenTimes(under: "/Volumes/P4Silent-\(UUID().uuidString)", limit: 16)
    }

    /// A share that needs a quarter of a second for each file (one over a VPN) is not a silent one: all of its films are found, as many at a time as when
    /// Reel starts (24 cards asked about twice, 20 recent files).
    func testASlowShareKeepsItsFilms() {
        let urls = (0..<72).map { URL(fileURLWithPath: "/Volumes/P4Slow/\($0).mkv") }
        let answer = BoundedFileCheck.check(urls, timeout: 4) { _ in Thread.sleep(forTimeInterval: 0.25); return true }
        XCTAssertEqual(answer.existing.count, 72)
    }

    func testTheOwnDiskHoldsAtMostTwentyFour() {
        refreshTenTimes(under: "/private/tmp/p4-own-\(UUID().uuidString)", limit: 24)
    }

    func testTwoChecksOfTheSameHealthyPathBothSayItIsThere() {
        let url = URL(fileURLWithPath: "/Volumes/P4Healthy/\(UUID().uuidString).mkv")
        let both = DispatchGroup()
        let lock = NSLock()
        nonisolated(unsafe) var found = 0
        for _ in 0..<2 {
            DispatchQueue.global().async(group: both) {
                let answer = BoundedFileCheck.check(Array(repeating: url, count: 1), timeout: 5) { _ in usleep(100_000); return true }
                if answer.existing[url] != nil { lock.lock(); found += 1; lock.unlock() }
            }
        }
        XCTAssertEqual(both.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(found, 2)
    }
}
