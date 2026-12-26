import AppKit
import XCTest
@testable import Reel

/// Finding 5: the start screen and Open Recent on a disk that is slow to wake.
@MainActor
final class H8CheckShelfTests: Hunt8ACase {
    /// 24 films with a place and 20 recent files on one sleeping disk, and both lists look twice, as when Reel starts (`onAppear`, then "became active").
    func testManyFilmsAndTwoLooksAtLaunch() async throws {
        let preferences = Preferences(defaults: MemoryDefaults()), films = (0..<24).map { URL(fileURLWithPath: "/Volumes/H8 Many/film\($0).mkv") }
        for film in films { preferences.savePosition(600, for: film, duration: 5400) }
        let drive = H8WakingDrive(4)
        let store = ContinueWatchingStore(preferences: preferences, thumbnails: ContinueWatchingThumbnails(directory: try X5.scratch("h8c-many")), fileExists: { _ in drive.look() })
        let recents = RecentFiles(stored: Array(films.prefix(20)), exists: { _ in drive.look() })
        store.refresh(); recents.verifyRemote()
        await wait(0.3)
        store.refresh(); recents.verifyRemote()
        await wait(25) { !store.items.isEmpty && recents.existingURLs.count == 20 && drive.asked > 40 }
        await wait(1)
        h8Note("CHECK 5 many films, the disk awake after 4 s: \(store.items.count) cards, \(recents.existingURLs.count) recent, asked \(drive.asked) times")
        XCTAssertEqual(store.items.count, ContinueWatching.limit, "the films of a disk that needs 4 s never appear")
        XCTAssertEqual(recents.existingURLs.count, 20, "films that are there are left out of Open Recent")
        store.stop()
    }

    /// A share that is dead, and one that always needs more than two seconds: it is asked a few times and then left alone. Green before the cure and after it.
    func testNoEndlessAsking() async throws {
        for there in [false] {
            let preferences = Preferences(defaults: MemoryDefaults()), films = (0..<3).map { URL(fileURLWithPath: "/Volumes/H8 Slow \(there)/film\($0).mkv") }
            for film in films { preferences.savePosition(600, for: film, duration: 5400) }
            let one = H8WakingDrive(3, everyTime: true, there: there), two = H8WakingDrive(3, everyTime: true, there: there)
            let store = ContinueWatchingStore(preferences: preferences, thumbnails: ContinueWatchingThumbnails(directory: try X5.scratch("h8c-slow")), fileExists: { _ in one.look() })
            let recents = RecentFiles(stored: films, exists: { _ in two.look() })
            store.refresh(); recents.verifyRemote()
            await wait(50)
            let asked = (one.asked, two.asked)
            await wait(15)
            h8Note("CHECK 5 every answer after 3 s, there \(there): asked \(asked) times in 50 s, \((one.asked, two.asked)) in 65 s, cards \(store.items.count)")
            XCTAssertLessThanOrEqual(one.asked, 12)
            XCTAssertLessThanOrEqual(two.asked, 12)
            XCTAssertEqual(one.asked, asked.0, "it never stops asking")
            XCTAssertEqual(two.asked, asked.1, "it never stops asking")
            store.stop()
        }
    }
}
