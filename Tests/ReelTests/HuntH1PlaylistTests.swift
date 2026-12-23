import XCTest
@testable import Reel

/// Hunt H1: Natural Episode Order read "ep" inside ordinary words ("Step 1", "Sleep 2", "Deep 3") as an episode number, so unrelated titles
/// were sorted among the episodes instead of going to the end in their old order.
final class HuntH1PlaylistTests: XCTestCase {
    func testWordsEndingInEpAreNotEpisodeNumbers() {
        for name in ["Step 1", "Sleep 2", "Deep 3", "Keep 4", "Jeep 2019", "Step Up 2"] {
            XCTAssertNil(PlaylistSort.episodeKey(name), name)
        }
    }

    func testRealEpisodeWordingStillCounts() {
        XCTAssertEqual(PlaylistSort.episodeKey("Show Ep 12")?.episode, 12)
        XCTAssertEqual(PlaylistSort.episodeKey("Show ep12")?.episode, 12)
        XCTAssertEqual(PlaylistSort.episodeKey("Show Episode 7")?.episode, 7)
        XCTAssertEqual(PlaylistSort.episodeKey("Show.E05.mkv")?.episode, 5)
        XCTAssertEqual(PlaylistSort.episodeKey("Show S01Ep03")?.episode, 3)
        XCTAssertEqual(PlaylistSort.episodeKey("Ep.4")?.episode, 4)
    }

    /// Names and the episode number each must give (nil: none). Every number here that 1.0.1 read correctly must still be read.
    func testTheTableOfNames() {
        let table: [(String, Int?)] = [
            ("NarutoEpisode12", 12), ("OnePieceEp100", 100), ("MyShowEp3", 3), ("DBZEp12", 12), ("narutoep12", 12), ("bleachepisode7", 7),
            ("Naruto Episode 12", 12), ("Naruto.Episode.12", 12), ("Naruto_Ep_12", 12), ("naruto-ep-12", 12), ("ep 4", 4), ("Ep4", 4), ("E05", 5),
            ("Show S01E02", 2), ("Show 1x02", 2), ("Season 1 Episode 2", 2),
            ("Série épisode 3", nil), ("Pokémon Episode 9", 9), ("Amélie Ep 2", 2), ("ナルトep12", 12), ("진격Ep3", 3), ("Серия Ep 8", 8),
            ("Step 1", nil), ("Sleep 2", nil), ("Deep 3", nil), ("Recipe 4", nil), ("Keep.4", nil), ("Jeep 2019", nil), ("Crêpe 5", nil), ("Cre\u{302}p 5", nil),
        ]
        for (name, number) in table { XCTAssertEqual(PlaylistSort.episodeKey(name)?.episode, number, name) }
    }

    func testJoinedNamesSortByNumber() {
        let urls = ["NarutoEpisode10.mkv", "NarutoEpisode2.mkv", "NarutoEpisode1.mkv"].map { URL(fileURLWithPath: "/m/" + $0) }
        var generator = SystemRandomNumberGenerator()
        let sorted = PlaylistSort.sorted(urls, by: .episode, facts: PlaylistSort.Facts(), using: &generator).map(\.lastPathComponent)
        XCTAssertEqual(sorted, ["NarutoEpisode1.mkv", "NarutoEpisode2.mkv", "NarutoEpisode10.mkv"])
    }

    func testEpisodeSortKeepsUnrelatedTitlesAtTheEnd() {
        let urls = ["Step 1.mkv", "Show S01E02.mkv", "Show S01E01.mkv", "Sleep 2.mkv"].map { URL(fileURLWithPath: "/m/" + $0) }
        var generator = SystemRandomNumberGenerator()
        let sorted = PlaylistSort.sorted(urls, by: .episode, facts: PlaylistSort.Facts(), using: &generator).map(\.lastPathComponent)
        XCTAssertEqual(sorted, ["Show S01E01.mkv", "Show S01E02.mkv", "Step 1.mkv", "Sleep 2.mkv"])
    }
}
