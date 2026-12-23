import XCTest
@testable import Reel

/// Lane O6: Sort by Date Added asks the drive about every file of the list; the window never waits for that.
@MainActor
final class HuntO6SortTests: HuntO6Case {
    /// A model that plays the first of three songs, listed against the order of their dates, and that order.
    private func playing() async throws -> (model: PlayerModel, byDate: [URL]) {
        drive.wake()
        var songs: [URL] = []
        for name in ["c.flac", "a.flac", "b.flac"] { songs.append(try drive.put("tone.flac", as: name)); await wait(0.05) }
        var facts = PlaylistSort.Facts(), random = SystemRandomNumberGenerator()
        facts.dateAdded = { try? $0.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate }
        let byDate = PlaylistSort.sorted(songs, by: .dateAdded, facts: facts, using: &random)
        XCTAssertTrue(byDate == songs || byDate == songs.reversed(), "the songs came at different times")
        let model = model(), listed = Array(byDate.reversed())
        model.open(listed[0], playlist: .explicit(listed), autoplay: true)
        await assertPlays(model, listed[0])
        return (model, byDate)
    }

    func testSortByDateAddedDoesNotHoldTheWindow() async throws {
        let (model, byDate) = try await playing(); defer { model.shutdown() }
        drive.fallAsleep()
        XCTAssertLessThan(held { model.sortPlaylist(.dateAdded) }, quick, "the window hung")
        let stop = await longestStop(for: 0.5)
        XCTAssertLessThan(stop, 0.3, "the window hung")
        XCTAssertEqual(drive.askedOnMain, 0)
        XCTAssertEqual(model.playlist.items, byDate.reversed(), "not sorted yet")
        drive.wake()
        await wait(5) { model.playlist.items == byDate }
        XCTAssertEqual(model.playlist.items, byDate)
        XCTAssertEqual(model.playlist.current, byDate.last, "the playing song stays the current one")
        XCTAssertTrue(model.canUndoSort)
    }

    func testADriveThatNeverAnswersLeavesTheOrderAndSaysSo() async throws {
        let (model, byDate) = try await playing(); defer { model.shutdown() }
        DriveQuestions.limit = 0.5
        drive.fallAsleep()
        XCTAssertLessThan(held { model.sortPlaylist(.dateAdded) }, quick, "the window hung")
        await wait(5) { model.hud?.text == ResilienceWording.noAnswer }
        XCTAssertEqual(model.hud?.text, ResilienceWording.noAnswer)
        drive.wake()
        await wait(0.5)
        XCTAssertEqual(model.playlist.items, byDate.reversed(), "a late answer does not turn the list around any more")
    }

    func testALaterSortWinsOverOneThatStillWaits() async throws {
        let (model, byDate) = try await playing(); defer { model.shutdown() }
        model.sortPlaylist(.name)
        let byName = model.playlist.items
        XCTAssertNotEqual(byName, byDate)
        drive.fallAsleep()
        model.sortPlaylist(.dateAdded)
        model.sortPlaylist(.name)   // the order it has already: the list alone does not tell that something was asked for since
        drive.wake()
        await wait(1) { model.playlist.items != byName }
        XCTAssertEqual(model.playlist.items, byName)
    }
}
